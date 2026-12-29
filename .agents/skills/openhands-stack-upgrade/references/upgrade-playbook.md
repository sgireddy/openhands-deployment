# OpenHands Stack Upgrade — Full Command Playbook

All Docker work runs on the Mac via `ssh mac`. Every remote command should
prepend PATH and (for registry ops) the SSH docker config:

```
SSH_ENV='export PATH=/usr/local/bin:/opt/homebrew/bin:$PATH && export DOCKER_CONFIG=$HOME/.docker-ssh'
```

Set working variables per block, e.g. `ASVER=1.33.0` (agent-server / match
target) and `BR=skill/openhands-stack-upgrade`.

## Phase 0 — Identify what is running now (and the match target)

```bash
# Which app container + image is live, and what agent-server it bundles:
ssh mac "$SSH_ENV && docker ps --format '{{.Names}} | {{.Image}}' | grep -E 'openhands|openhands-claude'"
ssh mac "$SSH_ENV && docker exec <app-container> /app/.venv/bin/python -c \
  'import importlib.metadata as m; print(\"bundled agent-server:\", m.version(\"openhands-agent-server\"))'"
```

The bundled version is your **match target** for the sandbox tag (Rule #1).

## Phase 1 — Discover target bases

```bash
# Auto-discover + (with confirmation) bump the agent-server base in .env:
ssh mac "$SSH_ENV && cd ~/projects/openhands-deployment && ./scripts/update.sh"

# Resolve each base's multi-arch manifest digest (record for BASE_IMAGE pins):
ssh mac "$SSH_ENV && docker buildx imagetools inspect ghcr.io/openhands/agent-server:${ASVER}-python \
  --format '{{json .Manifest.Digest}}'"
```

Record `AS_BASE_DIGEST=sha256:...` (agent-server) and, if bumping the app base,
`OH_BASE_DIGEST=sha256:...`.

## Phase 2 — Baseline scan (stock bases, by digest)

```bash
ssh mac "$SSH_ENV && trivy clean --all >/dev/null 2>&1; \
  trivy image --skip-version-check --quiet --scanners vuln \
    --severity CRITICAL --pkg-types os,library \
    ghcr.io/openhands/agent-server:${ASVER}-python@${AS_BASE_DIGEST}"
```

Catalogue each CRITICAL: fixed version in apt (`trixie-security`) / pip, or
unfixable (accepted floor). Note Python Criticals for `PIP_UPGRADES_*`; verify
each pin against OSV and the PyPI-yanked list.

## Phase 3 — Bump the pins

Edit `.env` (from `.env.example`) on the branch. Minimum:

```
AGENT_SERVER_BASE_TAG=${ASVER}-python
# OPENHANDS_BASE_TAG=<tag>          # operator-managed; bump only if intended
PIP_UPGRADES_OPENHANDS="pip==… certifi==… anyio==… litellm==… …"
PIP_UPGRADES_AGENT_SERVER="pip==… certifi==… anyio==… litellm==…"
```

And the `ARG BASE_IMAGE=...@sha256:<digest>` line in each of
`overlays/Dockerfile.openhands` and `overlays/Dockerfile.agent-server`.

```bash
git --no-pager diff --stat
```

## Phase 4 — Build + local scan (arm64, --load)

Sync the branch to the Mac repo:

```bash
ssh mac "$SSH_ENV && cd ~/projects/openhands-deployment && \
  git fetch origin -q && git checkout ${BR} -q && git pull --ff-only origin ${BR}"
```

Build each overlay arm64 and load locally (agent-server shown; repeat for
openhands with its overlay + out tag):

```bash
ssh mac "$SSH_ENV && cd ~/projects/openhands-deployment && \
  docker buildx build --builder ohpush --platform linux/arm64 \
    -f overlays/Dockerfile.agent-server \
    --build-arg BASE_IMAGE=ghcr.io/openhands/agent-server:${ASVER}-python@${AS_BASE_DIGEST} \
    -t agent-server:custom_base-slim-0c-${ASVER} \
    --load ."
```

Scan the loaded image:

```bash
ssh mac "$SSH_ENV && trivy clean --all >/dev/null 2>&1; \
  trivy image --skip-version-check --quiet --scanners vuln \
    --severity CRITICAL --pkg-types os,library agent-server:custom_base-slim-0c-${ASVER}"
```

Expected: Critical at the documented floor (0 for `-slim-0c`; 1 libxml2 for
`-browser`; `linux-libc-dev` accepted unless `STRIP_BUILD_TOOLCHAIN=1`). Verify
the eMudhra + uv posture in-image:

```bash
ssh mac "$SSH_ENV && docker run --rm agent-server:custom_base-slim-0c-${ASVER} sh -lc '
  echo emSign-in-OS-store:; grep -ci emSign /etc/ssl/certs/ca-certificates.crt || true;
  python3 -c \"import certifi; print(\\\"emSign-in-certifi:\\\", open(certifi.where()).read().count(\\\"emSign\\\"))\";
  echo UV_NATIVE_TLS=\$UV_NATIVE_TLS; uv --version'"
```

If a Critical remains, see `troubleshooting.md` (snapshot-apt frozen fixes,
emSign family, uv binary in two paths on older bases).

## Phase 5 — Publish multi-arch

Tag with BOTH a rolling tag and a version-suffixed tag that encodes the matched
agent-server version:

```bash
ssh mac "$SSH_ENV && cd ~/projects/openhands-deployment && \
  docker buildx build --builder ohpush --platform linux/amd64,linux/arm64 \
    -f overlays/Dockerfile.agent-server \
    --build-arg BASE_IMAGE=ghcr.io/openhands/agent-server:${ASVER}-python@${AS_BASE_DIGEST} \
    -t docker.io/sgireddy/agent-server:custom_base-slim-0c \
    -t docker.io/sgireddy/agent-server:custom_base-slim-0c-${ASVER} \
    --provenance=false --push ."
```

amd64 builds under QEMU emulation (slow); background it with output redirected
to a log if it risks the shell timeout, then poll the log. Repeat the push for
the `openhands` app overlay with its own tags.

## Phase 6 — Registry re-scan BY DIGEST (both arches)

```bash
ssh mac "$SSH_ENV && docker buildx imagetools inspect \
  docker.io/sgireddy/agent-server:custom_base-slim-0c-${ASVER} \
  --format '{{range .Manifest.Manifests}}{{.Platform.OS}}/{{.Platform.Architecture}} {{.Digest}}{{println}}{{end}}' \
  | grep -E 'amd64|arm64'"

ssh mac "$SSH_ENV && trivy clean --all >/dev/null 2>&1; \
  for d in <amd64-digest> <arm64-digest>; do \
    echo \"=== \$d ===\"; \
    trivy image --skip-version-check --quiet --scanners vuln \
      --severity CRITICAL --pkg-types os,library \
      docker.io/sgireddy/agent-server@\$d; done"
```

Require the documented floor on BOTH arches. If a result looks stale, confirm
ground truth with `dpkg-query -W` inside the image before believing Trivy.

## Phase 7 — Wire the launcher (version-match + no docker.io/ prefix)

In the runtime launcher (e.g. `~/projects/oh_docker/oh-claude.sh`):

```bash
IMAGE="docker.io/sgireddy/openhands:<app-tag>@sha256:<published-app-digest>"   # app: digest-pinned
AGENT_SERVER_IMAGE_REPOSITORY="sgireddy/agent-server"                          # NO docker.io/ prefix
AGENT_SERVER_IMAGE_TAG="custom_base-slim-0c-${ASVER}"                          # == app's bundled version
```

Mirror the out-image tags/digests into `.env.example`, `compose/*.yml`, and
`examples/run-openhands.{sh,ps1}`. Keep sh/ps1 parity for any `scripts/*.sh`
change.

## Phase 8 — Restart so NEW conversations use the new sandbox

```bash
ssh mac "$SSH_ENV && cd ~/projects/oh_docker && ./oh-claude.sh"   # or ./oh.sh / the port arg the stack uses
```

This pulls both images, removes the app container, and recreates it. Bind-mounted
`.openhands`/state carry forward (alembic migrates in place). Do NOT delete those
volumes.

## Phase 9 — Verify a real conversation starts (the version-skew gate)

```bash
# After the restart, create a throwaway conversation in the UI (or API) and
# confirm it reaches "running", NOT "Error starting conversation".
# Then confirm the sandbox container runs the intended tag/digest:
ssh mac "$SSH_ENV && docker ps --filter name=oh-agent-server --format '{{.Names}} | {{.Image}} | {{.Status}}'"
ssh mac "$SSH_ENV && CID=\$(docker ps -q --filter name=oh-agent-server | head -1) && \
  docker inspect \$CID --format 'config-image: {{.Config.Image}}' && \
  docker inspect \$(docker inspect \$CID --format '{{.Image}}') --format '{{json .RepoDigests}}'"
```

If conversations fail to start, go straight to `troubleshooting.md`
(version-skew ValidationError and the `docker.io/` prefix assert are the two
usual causes).

## Phase 10 — Append the dated record to AGENTS.md + docs

Append a dated block to `AGENTS.md`: new version(s), bundled agent-server,
manifest + per-arch digests, and the registry scan result (floor reached).
Update README/compose version strings. Keep sh/ps1 parity.

## Phase 11 — Secrets scan, commit, push

```bash
# From repo root. No hardcoded secrets/PII; only public image digests expected.
git grep -nIiE "(api[_-]?key|secret|password|token|bearer|private[_-]?key|BEGIN (RSA|OPENSSH|EC) PRIVATE|AKIA[0-9A-Z]{16}|ghp_|sk-[a-zA-Z0-9]{20})" -- . \
  | grep -viE "LOCAL_BACKEND_API_KEY|OH_SECRET_KEY|LLM_API_KEY|example|placeholder|rand -hex|token_hex|GITHUB_TOKEN|redact"
# No real home paths / usernames reintroduced:
git grep -nIiE "/Users/[a-z0-9._-]+" -- . | grep -viE "/Users/you"
# Runtime artifacts stay ignored:
git check-ignore .env reports
```

All clean → `git commit` on the branch (add `Co-authored-by: openhands
<openhands@all-hands.dev>`) and `git push origin ${BR}`. Open a PR only if asked.
