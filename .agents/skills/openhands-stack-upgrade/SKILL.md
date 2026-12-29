---
name: openhands-stack-upgrade
description: This skill should be used when the user asks to "upgrade OpenHands", "bump the openhands/agent-server images", "rebuild the hardened openhands stack", "move the classic :3002 / :3000 app to a new version", "publish a new hardened openhands or agent-server image", "upgrade to latest openhands versions", or "make new conversations use the latest image". It is the repeatable procedure for upgrading, hardening, scanning, publishing, and wiring the CLASSIC OpenHands app (`openhands`) together with its separately-spawned sandbox (`agent-server`), keeping them version-matched so conversations start. For the all-in-one Agent Canvas app, use the `agent-canvas-upgrade` skill instead.
---

# OpenHands Stack Upgrade (classic app + agent-server sandbox)

Repeatable procedure for upgrading the **two-image classic stack** this repo
publishes under `docker.io/sgireddy/`:

- **`openhands`** — the classic app / UI / orchestration container (the thing
  running on `:3000` via `oh.sh` and `:3002` via `oh-claude.sh`). Hardened by
  `overlays/Dockerfile.openhands`.
- **`agent-server`** — the **sandbox** the app spawns, one per conversation.
  Hardened by `overlays/Dockerfile.agent-server`. The app resolves it from
  `AGENT_SERVER_IMAGE_REPOSITORY` + `AGENT_SERVER_IMAGE_TAG`.

These are DIFFERENT images with DIFFERENT lifecycles, and the single most
important rule in this skill is that they must stay **version-matched**.

> For the all-in-one **Agent Canvas** app (`agent-canvas`, one ingress on
> `:8000`, bundled agent-server), do NOT use this skill — use
> `agent-canvas-upgrade`. This skill is only the classic two-image stack.

## ⚠️ The #1 rule: match the sandbox to the app's BUNDLED agent-server

The app image ships a pinned `openhands-agent-server`. The sandbox image's
version MUST be **<= that bundled version (ideally ==)**. A **newer**
agent-server returns a `ConversationInfo` JSON with fields the app's older
pydantic model rejects (`extra_forbidden`), so **every conversation dies at
start** (`live_status_app_conversation_service.py:_start_app_conversation ->
ConversationInfo.model_validate`). Symptom: HTTP 200 on create, then
"Error starting conversation" + a pydantic ValidationError.

Check the app's bundled version BEFORE choosing a sandbox tag:

```bash
ssh mac 'export PATH=/usr/local/bin:/opt/homebrew/bin:$PATH && \
  docker exec <app-container> /app/.venv/bin/python -c \
  "import importlib.metadata as m; print(m.version(\"openhands-agent-server\"))"'
```

Example seen in this repo: app `custom_base-slim-0c-1.10.0` bundles
agent-server **1.33.0**, so the sandbox must be `custom_base-*-1.33.0`, NOT a
newer 1.58/1.69. The dated-version suffix on the published tag
(`custom_base-slim-0c-1.33.0`) exists precisely to keep this match explicit.

## ⚠️ The #2 rule: `AGENT_SERVER_IMAGE_REPOSITORY` must NOT carry `docker.io/`

Set it to `sgireddy/agent-server`, NEVER `docker.io/sgireddy/agent-server`.
The app's preset sandbox-spec id is `"<repo>:<tag>"`, but when it reads a
created sandbox back it stores `sandbox_spec_id = container.image.tags[0]`, and
Docker's `image.tags` STRIPS the `docker.io/` prefix. With the prefix in the
env the preset id never equals the stored id, the `assert sandbox_spec is not
None` fails, and every conversation aborts after the sandbox launches
(orphaned sandboxes pile up). The app image var (pulled directly) may keep the
prefix; only the agent-server REPOSITORY env is prefix-sensitive.

## Operating context (repo-specific, same as the rest of the repo)

- **Docker runs only on the Mac host**, driven over SSH as `ssh mac`. The agent
  has no local Docker. Prepend every remote command with
  `export PATH=/usr/local/bin:/opt/homebrew/bin:$PATH`; for registry push/pull
  add `export DOCKER_CONFIG=$HOME/.docker-ssh` and use the `ohpush` buildx
  builder for multi-arch.
- **Policy `POLICY_MAX_CRITICAL=0`.** Philosophy: scan first, then fix only what
  is flagged. Accepted non-fixable exceptions are documented per image (see
  below) — they do not count against the gate when it filters fixed-only.
- **sh/ps1 parity**: every change to a `scripts/*.sh` needs the equivalent in
  the matching `*.ps1`.
- **Branch/PR etiquette**: work on a descriptive branch off `main`; do NOT open
  a PR or push to `main` unless explicitly asked.
- **Scan by DIGEST, not tag** — Trivy caches stale results by tag. Always
  `trivy clean --all` then scan the per-arch `@sha256:` digest.
- **`--provenance=false`** is mandatory on multi-arch `--push`, or Scout follows
  the base SBOM and misreports CVEs you purged.
- **Digest-pin bases** (`@sha256:`) for reproducible, tamper-evident builds.

## Accepted non-fixable CVE floors (per image)

- **agent-server**: `linux-libc-dev` kernel-header CVEs (e.g. CVE-2026-93221) —
  headers only, not runtime-exploitable in a container. KEPT by default because
  purging cascades to the C toolchain the sandbox may need to build wheels.
  Opt into `STRIP_BUILD_TOOLCHAIN=1` for literal Critical=0 when runtime
  compilation is not needed. The `-browser` variant additionally accepts
  `libxml2 CVE-2026-6653` (a Chromium dependency).
- **openhands**: OpenSSH `CVE-2026-60002` (client-side UAF, no Debian fix).
  `STRIP_OPENSSH=1` purges all four openssh packages (no cascade to git/libssl)
  for 0 Critical; the app uses git-over-HTTPS so ssh is unused.

## High-level workflow

Run the phases in order. The exact copy-pasteable commands live in
`references/upgrade-playbook.md`; read it before executing. Diagnose unexpected
results with `references/troubleshooting.md`.

1. **Discover targets.** Find the newest upstream bases. `scripts/update.sh`
   queries the SDK's latest GitHub release and derives the agent-server tag
   (`vX.Y.Z -> X.Y.Z-python`), verifying it on GHCR. The `openhands` base is
   operator-managed (not auto-discovered). Resolve each base's multi-arch
   manifest digest and record it for the `BASE_IMAGE` pins.

2. **Decide the version-match target FIRST.** Determine which agent-server
   version the app will bundle at the new version, and make the sandbox tag
   equal it. If they cannot match (app lags), pin the sandbox DOWN to the app's
   bundled version — do not ship a newer sandbox. (See Rule #1.)

3. **Baseline scan (stock bases, by digest).** `trivy clean --all`, then scan
   each stock base for CRITICAL (os,library). Catalogue fixable vs unfixable.
   Most OS Criticals clear on the overlay's live-mirror apt upgrade; Python
   ones need `PIP_UPGRADES_*` pins.

4. **Bump the pins + PIP_UPGRADES.** Edit `.env` (from `.env.example`):
   `AGENT_SERVER_BASE_TAG`, `OPENHANDS_BASE_TAG`, and the `BASE_IMAGE` digests
   in both overlays. Refresh `PIP_UPGRADES_OPENHANDS` / `PIP_UPGRADES_AGENT_SERVER`
   from the baseline scan, cross-checked against OSV and the PyPI-yanked list
   (NEVER pin a malicious release — e.g. litellm 1.107.0). Keep the litellm pin
   inside the SDK's own constraint window.

5. **Build + local scan (arm64 first, `--load`).** Build each overlay for
   `linux/arm64` with the `ohpush` builder and `--load`, then `trivy clean --all`
   and scan the loaded image. Iterate the overlay until CRITICAL is at the
   documented floor. Confirm emSign is absent from the OS store AND certifi, and
   (agent-server) uv is on native TLS and `>= UV_MIN_VERSION`.

6. **Publish multi-arch.** `docker buildx --builder ohpush --platform
   linux/amd64,linux/arm64 ... --provenance=false --push`, tagging each image
   with the rolling tag AND a version-suffixed tag that encodes the matched
   agent-server version (e.g. `custom_base-slim-0c-1.33.0`).

7. **Registry re-scan BY DIGEST (both arches).** Resolve per-arch digests from
   the pushed manifest list, `trivy clean --all`, scan each. Require Critical at
   the documented floor on both arches. Verify against `dpkg-query -W` if a
   Trivy result looks stale (it caches by tag).

8. **Update launch wiring + docs.** Point the runtime launchers at the new
   images: the classic app is DIGEST-pinned (`IMAGE="docker.io/sgireddy/openhands
   :<tag>@sha256:<published-digest>"`) and the sandbox is set via
   `AGENT_SERVER_IMAGE_REPOSITORY` (no `docker.io/`) + `AGENT_SERVER_IMAGE_TAG`.
   Update `.env.example`, `compose/*.yml`, `examples/run-openhands.*`, and append
   a dated block to `AGENTS.md` (new digests + scan results). Keep sh/ps1 parity.

9. **Restart the running stack so NEW conversations use the new sandbox.**
   Re-running the launcher pulls both images, removes the app container, and
   recreates it. New conversations spawn fresh sandboxes from the new
   `AGENT_SERVER_IMAGE_TAG`. Existing data (conversations/state) is bind-mounted
   and carries forward. See Phase 9 in the playbook and "Restarting" below.

10. **Verify a real conversation starts.** Create a throwaway conversation and
    confirm it reaches "running" (not the version-skew ValidationError), then
    confirm the sandbox container image/digest matches the intended tag.

11. **Secrets scan, commit, push.** Grep tracked files for secrets/PII and real
    home paths, confirm runtime artifacts stay gitignored, commit on the branch,
    push. Open a PR only if asked.

## Pin sites (what an upgrade must touch)

| File | What |
|------|------|
| `.env` / `.env.example` | `AGENT_SERVER_BASE_TAG=<ver>-python` |
| `.env` / `.env.example` | `OPENHANDS_BASE_TAG=<tag>` (operator-managed) |
| `.env` / `.env.example` | `PIP_UPGRADES_OPENHANDS`, `PIP_UPGRADES_AGENT_SERVER` |
| `overlays/Dockerfile.openhands` | `ARG BASE_IMAGE=...@sha256:<base-digest>` |
| `overlays/Dockerfile.agent-server` | `ARG BASE_IMAGE=...@sha256:<base-digest>` |
| runtime launcher (e.g. `oh.sh`, `oh-claude.sh`) | app `IMAGE="...@sha256:<published>"` + `AGENT_SERVER_IMAGE_REPOSITORY` (no `docker.io/`) + `AGENT_SERVER_IMAGE_TAG` |
| `compose/*.yml`, `examples/run-openhands.*` | out-image tags / digests |

The base digest is known before building; the published app digest is only
known after the multi-arch push, so the app launcher is pinned LAST.

## Restarting the running stack (make new conversations use the new image)

The launcher scripts (`~/projects/oh_docker/oh.sh`, `oh-claude.sh`) are
self-contained: they `docker pull` both images, `docker rm -f` the app
container, and `docker run` it fresh. So a restart is just re-running the
launcher — e.g. `cd ~/projects/oh_docker && ./oh-claude.sh` (defaults to the
same port the stack already uses). Caveats:

- The app image is **digest-pinned** and the sandbox is **tag-pinned** in the
  script. Re-running only refreshes what those identifiers point to. To adopt a
  NEW tag/digest you must edit the script's `IMAGE=...@sha256:` and/or
  `AGENT_SERVER_IMAGE_TAG=` lines first, then restart.
- New conversations use the **sandbox** (`AGENT_SERVER_IMAGE_TAG`), not the app
  image — that is the image to bump if you want "new conversations on the latest
  agent-server." Keep it version-matched (Rule #1).
- Data under the bind-mounted `.openhands`/state dirs carries forward; alembic
  migrates the DB in place. Never delete those volumes during a restart.

## Scripts in this repo you will use

- `scripts/update.{sh,ps1}` — discover the newest agent-server base tag from the
  SDK's latest GitHub release and (with confirmation) bump `.env`.
- `scripts/build.{sh,ps1}` — build the overlays (honours `BUILD_ARGS_*`).
- `scripts/verify.{sh,ps1}` — post-build verification.
- `scripts/sign.{sh,ps1}` — image signing (if used).

## Additional resources

- `references/upgrade-playbook.md` — the full command sequence for every phase
  (SSH/Docker invocations, version-match check, buildx lines, Trivy-by-digest,
  the restart + real-conversation verification, and the secrets-scan grep).
- `references/troubleshooting.md` — the known failure modes and their fixes
  (version-skew ValidationError, the `docker.io/` prefix assert, snapshot-apt
  frozen security fixes, emSign/eMudhra family across OS+certifi+uv, Trivy tag
  cache, Scout provenance/false-positives, model-profile drift).
