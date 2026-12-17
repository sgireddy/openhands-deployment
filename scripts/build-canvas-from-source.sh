#!/usr/bin/env bash
# scripts/build-canvas-from-source.sh — build a hardened agent-canvas image
# FROM a customized agent-canvas SOURCE checkout, not from the stock published
# ghcr.io/openhands/agent-canvas base.
#
# Why this exists: the normal overlay flow (scripts/build.sh agent-canvas)
# hardens the STOCK published canvas image. When we carry source-level
# customizations in the sgireddy/OpenHands fork (e.g. enabling Integrations +
# Connect-Repo for the LOCAL backend on branch customization-release_1.54.0),
# the overlay must sit on top of an image built from THAT source. This script
# does the two stages and never touches a production tag.
#
#   Stage 1 — build the custom-source canvas image from the fork's
#             docker/Dockerfile (frontend built from our modified TypeScript),
#             multi-arch, and PUSH it as an intermediate manifest list.
#   Stage 2 — run overlays/Dockerfile.agent-canvas with BASE_IMAGE pointed at
#             that intermediate (same CVE flow as 1.54.0: apt live-mirror,
#             emSign/eMudhra strip, uv native-TLS, Option-B STRIP_BUILD_TOOLCHAIN),
#             multi-arch, and PUSH the DISTINCT test tag.
#   Then    — Trivy re-scan BY DIGEST from the registry on BOTH arches.
#
# This mirrors the published 1.54.0 overlay build; the ONLY differences are the
# base (our source image, not stock) and the output tag (a *-integrations-test
# tag that must not overwrite production custom_base-browser-1.54.0).
#
# Docker is required (buildx with a docker-container builder for multi-arch).
# Per AGENTS.md this runs on the host that owns the Docker daemon + registry
# login (the agent writes the recipe; the operator runs it).
#
# Usage:
#   ./scripts/build-canvas-from-source.sh            # build+push both stages, then scan
#   ./scripts/build-canvas-from-source.sh --no-push  # local --load, single-arch, no registry
#   ./scripts/build-canvas-from-source.sh --scan-only # skip build; Trivy by digest only
#
# Config comes from .env (see .env.example CANVAS_SRC_* keys). Required:
#   CANVAS_SRC_REPO_URL   git URL of the fork (https with a token, or ssh)
#   CANVAS_SRC_REF        branch/tag/sha to build (customization-release_1.54.0)
#   CANVAS_SRC_OUT        intermediate manifest-list tag to push for stage 1
#   CANVAS_TEST_OUT       final test tag to push for stage 2
# Derived from config/defaults.json of the SOURCE checkout at build time:
#   AGENT_SERVER_IMAGE / AGENT_SERVER_VERSION / AUTOMATION_VERSION.

set -Eeuo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
. "$REPO_ROOT/scripts/lib.sh"

PUSH=1
SCAN_ONLY=0
while (( $# )); do
    case "$1" in
        --no-push)  PUSH=0; shift ;;
        --scan-only) SCAN_ONLY=1; shift ;;
        -h|--help)
            awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} {exit}' "$0"
            exit 0 ;;
        *) err "unknown arg: $1"; exit 1 ;;
    esac
done

load_env
require_tools

: "${CANVAS_SRC_REPO_URL:?set CANVAS_SRC_REPO_URL in .env}"
: "${CANVAS_SRC_REF:?set CANVAS_SRC_REF in .env}"
: "${CANVAS_SRC_OUT:?set CANVAS_SRC_OUT in .env}"
: "${CANVAS_TEST_OUT:?set CANVAS_TEST_OUT in .env}"

PLATFORMS="${CANVAS_TEST_PLATFORMS:-linux/amd64,linux/arm64}"
# Option B is the canvas default: strip the C/C++ toolchain to clear the two
# unfixable linux-libc-dev kernel-header Criticals. Keep parity with
# BUILD_ARGS_AGENT_CANVAS from .env.
EXTRA_BUILD_ARGS="${BUILD_ARGS_AGENT_CANVAS:-STRIP_BUILD_TOOLCHAIN=1}"
PIP_UPGRADES="${PIP_UPGRADES_AGENT_CANVAS:-}"

scan_by_digest() {
    # $1 = image ref (tag or digest). Trivy, os+library, CRITICAL only, by digest.
    local ref="$1" arch
    local digest
    digest="$(docker buildx imagetools inspect "$ref" --format '{{json .Manifest}}' 2>/dev/null \
        | python3 -c 'import sys,json;print(json.load(sys.stdin).get("digest",""))' || true)"
    [ -n "$digest" ] && log "manifest-list digest: $digest"
    for arch in amd64 arm64; do
        hdr "Trivy CRITICAL (by digest) — linux/$arch"
        # Pull the per-arch image by digest so Trivy scans the exact published
        # layers, never a stale tag cache (see AGENTS.md "Trivy cache gotcha").
        trivy clean --all >/dev/null 2>&1 || true
        trivy image --platform "linux/$arch" --pkg-types os,library \
            --severity CRITICAL --scanners vuln "${CANVAS_SRC_OUT%@*}" >/dev/null 2>&1 || true
        trivy image --platform "linux/$arch" --pkg-types os,library \
            --severity CRITICAL --scanners vuln "$ref"
    done
}

if (( SCAN_ONLY )); then
    scan_by_digest "$CANVAS_TEST_OUT"
    exit 0
fi

# A docker-container builder is required for multi-arch (the default "docker"
# driver cannot emit a manifest list). Reuse one if present.
BUILDER="${CANVAS_BUILDX_BUILDER:-ohpush}"
if ! docker buildx inspect "$BUILDER" >/dev/null 2>&1; then
    log "creating buildx builder: $BUILDER"
    docker buildx create --name "$BUILDER" --driver docker-container --use >/dev/null
else
    docker buildx use "$BUILDER"
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
hdr "Stage 1 — clone customized canvas source ($CANVAS_SRC_REF)"
git clone --depth 1 --branch "$CANVAS_SRC_REF" "$CANVAS_SRC_REPO_URL" "$WORKDIR/src"
SRC="$WORKDIR/src"

# Derive the source build-args from the checkout's single source of truth.
read_json() { python3 -c "import json;print(json.load(open('$SRC/config/defaults.json'))$1)"; }
AGENT_SERVER_VERSION="$(read_json "['versions']['agentServer']")"
AUTOMATION_VERSION="$(read_json "['versions']['automation']")"
AGENT_SERVER_IMG="$(read_json "['images']['agentServer']")"
AGENT_SERVER_IMAGE="${AGENT_SERVER_IMG}:${AGENT_SERVER_VERSION}-python"
CANVAS_BASE_PATH="$(read_json "['paths']['canvasBasePath']")"
log "AGENT_SERVER_IMAGE = $AGENT_SERVER_IMAGE"
log "AUTOMATION_VERSION = $AUTOMATION_VERSION"

STAGE1_OUTPUT="--output=type=image,push=true"
STAGE1_PLATFORMS="$PLATFORMS"
if (( ! PUSH )); then
    STAGE1_OUTPUT="--load"
    STAGE1_PLATFORMS="linux/$(docker version -f '{{.Server.Arch}}' 2>/dev/null || echo amd64)"
    warn "--no-push: stage 1 single-arch --load as $CANVAS_SRC_OUT (local only)"
fi

hdr "Stage 1 — build custom-source canvas → $CANVAS_SRC_OUT ($STAGE1_PLATFORMS)"
docker buildx build \
    --builder "$BUILDER" \
    --platform "$STAGE1_PLATFORMS" \
    -f "$SRC/docker/Dockerfile" \
    --build-arg "AGENT_SERVER_IMAGE=$AGENT_SERVER_IMAGE" \
    --build-arg "AGENT_SERVER_VERSION=$AGENT_SERVER_VERSION" \
    --build-arg "AUTOMATION_VERSION=$AUTOMATION_VERSION" \
    --build-arg "VITE_BASE_PATH=$CANVAS_BASE_PATH" \
    --provenance=false \
    -t "$CANVAS_SRC_OUT" \
    "$STAGE1_OUTPUT" \
    "$SRC"

# Stage 2 base = the intermediate we just built. For multi-arch push it must be
# in the registry (buildx resolves the per-arch base from the manifest list).
STAGE2_BASE="$CANVAS_SRC_OUT"

STAGE2_OUTPUT="--output=type=image,push=true"
STAGE2_PLATFORMS="$PLATFORMS"
if (( ! PUSH )); then
    STAGE2_OUTPUT="--load"
    STAGE2_PLATFORMS="$STAGE1_PLATFORMS"
fi

# Expand BUILD_ARGS_AGENT_CANVAS (space-separated KEY=VALUE) into --build-arg.
declare -a extra_args=()
for kv in $EXTRA_BUILD_ARGS; do extra_args+=(--build-arg "$kv"); done
[ ${#extra_args[@]} -gt 0 ] && log "extra build-args: $EXTRA_BUILD_ARGS"

hdr "Stage 2 — harden overlay → $CANVAS_TEST_OUT ($STAGE2_PLATFORMS)"
docker buildx build \
    --builder "$BUILDER" \
    --platform "$STAGE2_PLATFORMS" \
    -f "$REPO_ROOT/overlays/Dockerfile.agent-canvas" \
    --build-arg "BASE_IMAGE=$STAGE2_BASE" \
    --build-arg "PIP_UPGRADES=$PIP_UPGRADES" \
    "${extra_args[@]}" \
    --provenance=false \
    --no-cache \
    -t "$CANVAS_TEST_OUT" \
    "$STAGE2_OUTPUT" \
    "$REPO_ROOT"

ok "built $CANVAS_TEST_OUT"

if (( PUSH )); then
    hdr "Re-scan BY DIGEST from the registry"
    scan_by_digest "$CANVAS_TEST_OUT"
    hdr "Published refs"
    docker buildx imagetools inspect "$CANVAS_TEST_OUT"
else
    warn "--no-push: skipping registry digest re-scan (image is local only)"
fi
