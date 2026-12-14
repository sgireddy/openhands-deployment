# Agent Canvas Upgrade — Full Command Playbook

All Docker work runs on the Mac via `ssh mac`. Every remote command should
prepend the PATH and (for registry ops) the SSH docker config:

```
SSH_ENV='export PATH=/usr/local/bin:/opt/homebrew/bin:$PATH && export DOCKER_CONFIG=$HOME/.docker-ssh'
```

Set a working version variable in each block, e.g. `VER=1.54.0`.

## Phase 1 — Discover the target release

```bash
# Confirm the tag exists + resolve the multi-arch manifest digest.
ssh mac "$SSH_ENV && docker buildx imagetools inspect ghcr.io/openhands/agent-canvas:${VER} \
  --format '{{json .Manifest.Digest}}'"

# Per-arch digests of the base (optional, informational):
ssh mac "$SSH_ENV && docker buildx imagetools inspect ghcr.io/openhands/agent-canvas:${VER} \
  --format '{{range .Manifest.Manifests}}{{.Platform.OS}}/{{.Platform.Architecture}} {{.Digest}}{{println}}{{end}}'"

# Bundled agent-server/SDK version (pull arm64 locally first if needed):
ssh mac "$SSH_ENV && docker run --rm --platform linux/arm64 ghcr.io/openhands/agent-canvas:${VER} \
  python3 -c 'import importlib.metadata as m; print(\"agent-server\", m.version(\"openhands-agent-server\"))'"
```

Record `BASE_DIGEST=sha256:...` for the `BASE_IMAGE` pin.

## Phase 2 — Baseline scan (stock image, by digest)

```bash
ssh mac "$SSH_ENV && trivy clean --all >/dev/null 2>&1; \
  trivy image --skip-version-check --quiet --scanners vuln \
    --severity CRITICAL --pkg-types os,library \
    ghcr.io/openhands/agent-canvas:${VER}@${BASE_DIGEST}"
```

Catalogue each CRITICAL: is a fixed version available in apt (`trixie-security`)
or pip? Chromium CVEs are normally fixable by the overlay's live-mirror apt
upgrade; `libxml2 CVE-2026-6653` is the unfixable browser floor. If NEW Python
Criticals appear (base regressed), note the fixed versions for
`PIP_UPGRADES_AGENT_CANVAS` and verify each against OSV + the PyPI-yanked list.

## Phase 3 — Bump the pins

From the repo root (local, not Mac):

```bash
.agents/skills/agent-canvas-upgrade/scripts/bump_canvas_version.sh "${VER}" "${BASE_DIGEST}"
git --no-pager diff --stat
```

Then review `PIP_UPGRADES_AGENT_CANVAS` in `.env.example` against the Phase 2
findings. Keep it empty only if the base is Python-clean.

## Phase 4 — Build + local scan (arm64, --load)

Sync the branch to the Mac repo first:

```bash
ssh mac "$SSH_ENV && cd ~/projects/openhands-deployment && \
  git fetch origin -q && git checkout <branch> -q && git pull --ff-only origin <branch>"
```

Build arm64 and load locally:

```bash
ssh mac "$SSH_ENV && cd ~/projects/openhands-deployment && \
  docker buildx build --builder ohpush --platform linux/arm64 \
    -f overlays/Dockerfile.agent-canvas \
    --build-arg BASE_IMAGE=ghcr.io/openhands/agent-canvas:${VER}@${BASE_DIGEST} \
    -t agent-canvas:custom_base-browser-${VER} \
    --load ."
```

Scan the loaded image:

```bash
ssh mac "$SSH_ENV && trivy clean --all >/dev/null 2>&1; \
  trivy image --skip-version-check --quiet --scanners vuln \
    --severity CRITICAL --pkg-types os,library agent-canvas:custom_base-browser-${VER}"
```

Expected: 1 CRITICAL = `libxml2 CVE-2026-6653` (accepted). If more remain,
inspect the overlay step that should have cleared them (chromium = apt upgrade;
emSign = the certifi/OS-store steps; npm = the bundled-npm step). Confirm the
cleanup in-image:

```bash
ssh mac "$SSH_ENV && docker run --rm agent-canvas:custom_base-browser-${VER} sh -lc '
  echo emSign-in-OS-store:; grep -ci emSign /etc/ssl/certs/ca-certificates.crt || true;
  python3 -c \"import certifi,subprocess; print(\\\"emSign-in-certifi:\\\", open(certifi.where()).read().count(\\\"emSign\\\"))\";
  uv --version; chromium --version 2>/dev/null | head -1'"
```

For a literal Critical=0 image (no in-sandbox browser), add
`--build-arg STRIP_BROWSER_TOOLS=1` — but the published default keeps Chromium.

## Phase 5 — Publish multi-arch

```bash
ssh mac "$SSH_ENV && cd ~/projects/openhands-deployment && DATE=\$(date -u +%Y-%m-%d) && \
  docker buildx build --builder ohpush --platform linux/amd64,linux/arm64 \
    -f overlays/Dockerfile.agent-canvas \
    --build-arg BASE_IMAGE=ghcr.io/openhands/agent-canvas:${VER}@${BASE_DIGEST} \
    -t docker.io/sgireddy/agent-canvas:custom_base-browser-${VER} \
    -t docker.io/sgireddy/agent-canvas:custom_base-browser-${VER}-\${DATE} \
    --provenance=false --push ."
```

amd64 builds under QEMU emulation and is slow; run it backgrounded with output
redirected to a log if it risks the shell timeout, then poll the log.

## Phase 6 — Registry re-scan BY DIGEST (both arches)

```bash
ssh mac "$SSH_ENV && docker buildx imagetools inspect \
  docker.io/sgireddy/agent-canvas:custom_base-browser-${VER} \
  --format '{{range .Manifest.Manifests}}{{.Platform.OS}}/{{.Platform.Architecture}} {{.Digest}}{{println}}{{end}}' \
  | grep -E 'amd64|arm64'"
```

Record the manifest-list digest and each per-arch digest. Then:

```bash
ssh mac "$SSH_ENV && trivy clean --all >/dev/null 2>&1; \
  for d in <amd64-digest> <arm64-digest>; do \
    echo \"=== \$d ===\"; \
    trivy image --skip-version-check --quiet --scanners vuln \
      --severity CRITICAL --pkg-types os,library \
      docker.io/sgireddy/agent-canvas@\$d; done"
```

Require 1 CRITICAL (libxml2) on both.

## Phase 7 — Finalize wiring + docs

Pin `oh-canvas.sh` to the published digest:

```bash
.agents/skills/agent-canvas-upgrade/scripts/bump_canvas_version.sh "${VER}" \
  --published-digest <manifest-list-digest>
```

Append a dated block to `AGENTS.md` (mirror the 2026-11-25 1.45.0 section):
new version, bundled agent-server, manifest + per-arch digests, and the
registry scan result. Update README version strings. Keep sh/ps1 parity if any
`scripts/*.sh` changed.

## Phase 8 — Smoke-test the running app (spare port)

```bash
ssh mac "$SSH_ENV && cd ~/projects/oh_docker && ./oh-canvas.sh 3005"
sleep 20
ssh mac "$SSH_ENV && KEY=\$(cat ~/projects/oh_docker/canvas-data/.backend_api_key) && \
  echo -n '/canvas: '; curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3005/canvas; \
  echo -n 'authed API: '; curl -s -o /dev/null -w '%{http_code}\n' -H \"Authorization: Bearer \$KEY\" 'http://127.0.0.1:3005/api/conversations?ids='; \
  docker exec agent-canvas python3 -c 'import importlib.metadata as m; print(m.version(\"openhands-agent-server\"))'"
```

`/canvas` = 200 and an authenticated API code (200/422 = reached, not 401) means
healthy. Tear down, keeping `canvas-data/` and the classic stacks:

```bash
ssh mac "$SSH_ENV && pkill -f 'docker logs -f agent-canvas'; docker rm -f agent-canvas; \
  docker ps --format '{{.Names}} {{.Ports}}' | grep -E 'openhands|agent-canvas-test'"
```

Never remove the classic `openhands`/`openhands-claude` containers or ports.

## Phase 9 — Secrets scan, commit, push

```bash
# From repo root. No hardcoded secrets/PII; only public image digests expected.
git grep -nIiE "(api[_-]?key|secret|password|token|bearer|private[_-]?key|BEGIN (RSA|OPENSSH|EC) PRIVATE|AKIA[0-9A-Z]{16}|ghp_|sk-[a-zA-Z0-9]{20})" -- . \
  | grep -viE "LOCAL_BACKEND_API_KEY|OH_SECRET_KEY|LLM_API_KEY|example|placeholder|rand -hex|token_hex|GITHUB_TOKEN|redact"
# Confirm no real home paths / usernames reintroduced (the /Users/<name> form
# catches any macOS home path; add your own bare username to the alternation
# locally if you want to catch it outside a path — do NOT commit it here):
git grep -nIiE "/Users/[a-z0-9._-]+" -- . | grep -viE "/Users/you"
# Confirm launcher runtime stays ignored:
git check-ignore canvas-data examples/canvas-data .backend_api_key agent-canvas.log
```

All clean → `git commit` on the branch (add `Co-authored-by: openhands
<openhands@all-hands.dev>`) and `git push origin <branch>`. Open a PR only if the
user asks.
