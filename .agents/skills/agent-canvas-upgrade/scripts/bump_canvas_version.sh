#!/usr/bin/env bash
# Rewrite the agent-canvas version pins across all pin sites in this repo.
#
# Usage:
#   bump_canvas_version.sh <new-version> [<base-digest>]
#       Bump the version string everywhere and (optionally) set the
#       Dockerfile BASE_IMAGE base digest. Run BEFORE building.
#
#   bump_canvas_version.sh <new-version> --published-digest <sha256:...>
#       Finalize examples/oh-canvas.sh to the published multi-arch digest.
#       Run AFTER the multi-arch push + registry re-scan.
#
# Idempotent: re-running with the same args is safe. Must run from the repo
# root (where .env.example and overlays/ live).
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: bump_canvas_version.sh <new-version> [<base-digest> | --published-digest <sha256:...>]"
NEW_VER="$1"; shift

BASE_DIGEST=""
PUBLISHED_DIGEST=""
while [ $# -gt 0 ]; do
  case "$1" in
    --published-digest) PUBLISHED_DIGEST="${2:-}"; shift 2 ;;
    sha256:*|*@sha256:*) BASE_DIGEST="$1"; shift ;;
    *) die "unknown argument: $1" ;;
  esac
done

# Sanity: must be at repo root with the expected files.
for f in .env.example overlays/Dockerfile.agent-canvas examples/oh-canvas.sh compose/docker-canvas.yml; do
  [ -f "$f" ] || die "missing $f — run from the repo root"
done

echo ">>> Bumping agent-canvas pins to version ${NEW_VER}"

# Match a semver-ish token (digits.digits.digits with optional suffix).
VSEMVER='[0-9][0-9A-Za-z.]*'

# 1. .env.example : AGENT_CANVAS_BASE_TAG
sed -i.bak -E "s#^(AGENT_CANVAS_BASE_TAG=)${VSEMVER}#\1${NEW_VER}#" .env.example

# 2. .env.example : CANVAS_IMAGE rolling tag
sed -i.bak -E "s#^(CANVAS_IMAGE=sgireddy/agent-canvas:custom_base-browser-)${VSEMVER}#\1${NEW_VER}#" .env.example

# 3. compose/docker-canvas.yml : image default + any doc mentions of the tag
sed -i.bak -E "s#(sgireddy/agent-canvas:custom_base-browser-)${VSEMVER}#\1${NEW_VER}#g" compose/docker-canvas.yml

# 4. overlays/Dockerfile.agent-canvas : plain :<ver> mentions in comments + ARG,
#    and the BASE_IMAGE digest if provided.
if [ -n "$BASE_DIGEST" ]; then
  # Normalize to a bare sha256:... (strip any image@ prefix).
  BARE_DIGEST="${BASE_DIGEST##*@}"
  sed -i.bak -E "s#(ARG BASE_IMAGE=ghcr.io/openhands/agent-canvas:)${VSEMVER}(@sha256:[0-9a-f]+)?#\1${NEW_VER}@${BARE_DIGEST}#" overlays/Dockerfile.agent-canvas
fi
# Update human-readable :<ver> references in the overlay comments/ARG line that
# are NOT already followed by @sha256 (keep the digest form authoritative).
sed -i.bak -E "s#(ghcr.io/openhands/agent-canvas:)${VSEMVER}([^@0-9A-Za-z.]|$)#\1${NEW_VER}\2#g" overlays/Dockerfile.agent-canvas

# 5. examples/oh-canvas.sh : rolling tag always; digest only when finalizing.
if [ -n "$PUBLISHED_DIGEST" ]; then
  BARE_PUB="${PUBLISHED_DIGEST##*@}"
  sed -i.bak -E "s#(IMAGE=\"docker.io/sgireddy/agent-canvas:custom_base-browser-)${VSEMVER}(@sha256:[0-9a-f]+)?(\")#\1${NEW_VER}@${BARE_PUB}\3#" examples/oh-canvas.sh
  echo ">>> Finalized oh-canvas.sh to published digest ${BARE_PUB}"
else
  # Bump only the version token; leave the (now-stale) digest for the finalize pass.
  sed -i.bak -E "s#(IMAGE=\"docker.io/sgireddy/agent-canvas:custom_base-browser-)${VSEMVER}(@sha256:[0-9a-f]+)?(\")#\1${NEW_VER}\2\3#" examples/oh-canvas.sh
  echo ">>> NOTE: examples/oh-canvas.sh still holds the OLD published digest."
  echo "    After the multi-arch push + re-scan, run:"
  echo "      $0 ${NEW_VER} --published-digest <manifest-list-sha256>"
fi

# Clean up sed backups.
find . -maxdepth 2 -name '*.bak' -newer "$0" -delete 2>/dev/null || true
rm -f .env.example.bak overlays/Dockerfile.agent-canvas.bak examples/oh-canvas.sh.bak compose/docker-canvas.yml.bak 2>/dev/null || true

echo ">>> Done. Review the diff:"
echo "    git --no-pager diff -- .env.example overlays/Dockerfile.agent-canvas examples/oh-canvas.sh compose/docker-canvas.yml"
echo ">>> Remember: verify PIP_UPGRADES_AGENT_CANVAS against the baseline scan,"
echo "    and keep scripts/*.ps1 in parity if any shell script changed."
