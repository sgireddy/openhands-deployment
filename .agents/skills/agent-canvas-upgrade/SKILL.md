---
name: agent-canvas-upgrade
description: This skill should be used when the user asks to "upgrade agent-canvas", "bump the Agent Canvas version", "harden the new canvas release", "test the next canvas version" (e.g. 1.54.x), "rebuild agent-canvas", or "publish a new hardened canvas image". It provides the repeatable workflow for bumping ghcr.io/openhands/agent-canvas to a new upstream version, hardening it, scanning to the Critical floor, publishing multi-arch, and updating the launch wiring in this repo.
---

# Agent Canvas Upgrade

Repeatable procedure for upgrading, hardening, scanning, and publishing a new
`agent-canvas` release in this deployment repo. Canvas is the all-in-one
OpenHands app (frontend + automation + a bundled agent-server behind one
ingress on `:8000`). Its image is `FROM ghcr.io/openhands/agent-server`, so the
overlay `overlays/Dockerfile.agent-canvas` mirrors the agent-server hardening.

The current known-good target is the **1.54.0** release (bundled agent-server
1.69.0), published as `sgireddy/agent-canvas:custom_base-browser-1.54.0` at
**1 CRITICAL** (the accepted unfixable `libxml2 CVE-2026-6653` browser floor).

**Watch the Critical FLOOR per base — it drifts with upstream.** Each newer
Debian base can introduce fresh unfixable CVEs that the previous version lacked.
On 1.54.0 (Debian 13.8) the stock image has 4 Criticals: libxml2 (unfixable
browser floor) + three `linux-libc-dev` kernel-header CVEs. Of those,
CVE-2026-139281 is FIXABLE (the overlay's apt live-mirror upgrade bumps
linux-libc-dev to 6.12.121-1 and clears it), but CVE-2026-143060 /
CVE-2026-145924 have no Debian fix. Since `linux-libc-dev` is kernel HEADERS
only (not runtime-exploitable in a container), the choice is: accept them
(3 Critical, keep the C toolchain) or set `STRIP_BUILD_TOOLCHAIN=1` to purge the
toolchain and reach 1 Critical. The published 1.54.0 took **Option B** — the
canvas build now defaults to `BUILD_ARGS_AGENT_CANVAS=STRIP_BUILD_TOOLCHAIN=1`
(wired through `scripts/build.*` + `scripts/lib.*`). Trade-off: no in-sandbox
compilation of native code; prebuilt wheels and existing binaries still work.

## When to use

Trigger on any request to move Canvas to a new upstream tag (e.g. "test with
agent-canvas 1.54.x"), re-harden, re-scan, or re-publish.

## Operating context (critical, repo-specific)

- **Docker runs only on the Mac host**, driven over SSH as `ssh mac`. The agent
  has no local Docker. For registry pushes/pulls use
  `DOCKER_CONFIG=$HOME/.docker-ssh` and the `ohpush` buildx builder
  (multi-arch). Prepend `export PATH=/usr/local/bin:/opt/homebrew/bin:$PATH`.
- **Policy**: `POLICY_MAX_CRITICAL=0`. Philosophy: "scan first, then fix only
  what is flagged." The browser-capable image's accepted floor is the single
  unfixable `libxml2` CVE; everything else must be 0.
- **sh/ps1 parity**: every change to a `scripts/*.sh` needs the equivalent in
  the matching `*.ps1`.
- **Branch/PR etiquette**: work on a descriptive branch off `main`; do not open
  a PR or push to `main` unless asked. Pushes use the PAT already in the origin
  URL. Never commit secrets (see `.gitignore` canvas entries).
- **Scan by digest, not tag** — Trivy caches stale results by tag. Always
  `trivy clean --all` then scan the per-arch `@sha256:` digest.
- **`--provenance=false`** is mandatory on multi-arch `--push` or Scout follows
  the base SBOM and misreports purged CVEs.

## High-level workflow

Run the phases in order. The detailed, copy-pasteable commands for every phase
live in `references/upgrade-playbook.md` — read it before executing.

1. **Discover the target release.** Confirm the new tag exists on GHCR, resolve
   its multi-arch manifest digest, and read its bundled agent-server/SDK version
   (`docker run --rm <img> python3 -c 'import importlib.metadata as m;
   print(m.version("openhands-agent-server"))'`). Record the digest.

2. **Baseline scan (stock image).** `trivy clean --all` then scan the stock
   image by digest for CRITICAL (os,library). Catalogue each Critical as
   fixable (apt/pip has a fix) vs unfixable. This drives what the overlay must
   address. Expect the chromium CVEs to be fixable and `libxml2` to be the
   unfixable floor.

3. **Bump the pins.** Use `scripts/bump_canvas_version.sh` (see Scripts below)
   to rewrite the version + base digest across the four pin sites, or edit them
   by hand. Verify `PIP_UPGRADES_AGENT_CANVAS` — leave empty only if the new
   base already ships OSV-clean Python deps (confirm via the baseline scan);
   otherwise add the needed pins, cross-checked against OSV and the yanked-PyPI
   list (never pin a malicious release such as litellm 1.107.0).

4. **Build + local scan (arm64 first, `--load`).** Build with the `ohpush`
   builder for `linux/arm64`, `--load`, then `trivy clean --all` and scan the
   loaded image. Iterate the overlay until CRITICAL is at the floor (1 =
   libxml2 only, or 0 with `STRIP_BROWSER_TOOLS=1`). Confirm emSign is absent
   from the OS store AND certifi, and uv is on native TLS.

5. **Publish multi-arch.** `docker buildx build --builder ohpush --platform
   linux/amd64,linux/arm64 ... --provenance=false --push` with two tags: the
   rolling `custom_base-browser-<ver>` and a dated rollback
   `custom_base-browser-<ver>-<UTC-date>`.

6. **Registry re-scan BY DIGEST (both arches).** Resolve per-arch digests from
   the pushed manifest list, `trivy clean --all`, scan each. Require 1 CRITICAL
   (accepted libxml2) on both arches.

7. **Update launch wiring + docs.** Point `examples/oh-canvas.sh`,
   `compose/docker-canvas.yml` default, and `.env.example` at the new published
   digest/tag. Append a dated section to `AGENTS.md` with the new digests and
   scan result; update the README version strings.

8. **Verify the running app (optional but recommended).** Launch on a spare
   localhost port (never collide with the running `:3000`/`:3002` stacks),
   confirm `/canvas` returns 200, an authenticated API call is reached, and the
   bundled agent-server version matches. Tear the test container down; keep the
   classic stacks untouched.

9. **Secrets scan, commit, push.** Grep tracked files for secrets/PII (see the
   playbook's scan block), confirm the launcher's `canvas-data/` artifacts are
   gitignored, then commit on the branch and push. Open a PR only if asked.

## Pin sites (what a version bump must touch)

| File | Line content |
|------|--------------|
| `.env.example` | `AGENT_CANVAS_BASE_TAG=<ver>` |
| `.env.example` | `CANVAS_IMAGE=sgireddy/agent-canvas:custom_base-browser-<ver>` |
| `overlays/Dockerfile.agent-canvas` | `ARG BASE_IMAGE=ghcr.io/openhands/agent-canvas:<ver>@sha256:<base-digest>` |
| `examples/oh-canvas.sh` | `IMAGE="docker.io/sgireddy/agent-canvas:custom_base-browser-<ver>@sha256:<published-digest>"` |
| `compose/docker-canvas.yml` | `image: ${CANVAS_IMAGE:-sgireddy/agent-canvas:custom_base-browser-<ver>}` |

The base digest is known before building; the published digest is only known
after the multi-arch push (step 5), so `oh-canvas.sh` is pinned last.

## Scripts

- **`scripts/bump_canvas_version.sh <new-version> [base-digest]`** — rewrites
  the version string across all pin sites and, if a base digest is given,
  updates the `BASE_IMAGE` pin. Prints a summary diff. Run from the repo root.
  Idempotent; re-run safe. After the multi-arch push, re-run with
  `--published-digest <sha256>` to finalize the `oh-canvas.sh` pin.

## Additional resources

- **`references/upgrade-playbook.md`** — the full command sequence for every
  phase above (SSH/Docker invocations, buildx lines, Trivy-by-digest blocks,
  the secrets-scan grep, and the smoke-test curls). Read and follow it.
- **`references/hardening-rationale.md`** — why each hardening step exists
  (emSign/eMudhra CA distrust across OS store + certifi + uv native-TLS, the
  libxml2 floor, `--provenance=false`, scan-by-digest). Consult when a scan
  shows an unexpected Critical or an overlay step fails its self-guard.
