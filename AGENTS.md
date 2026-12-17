# AGENTS.md — repo-local memory for AI agents

Persistent notes for any agent working on this repo. Keep terse and current.

## Repo purpose

Hardening overlay for three OpenHands images:

- **`openhands`**     — frontend / orchestration container (Node + Python), the
  classic 0.x/1.x app (listen server at :3000/:3002).
- **`agent-server`**  — sandbox / runtime container (Python + browser tools).
- **`agent-canvas`**  — the NEW all-in-one self-host app (frontend + automation
  + a bundled agent-server behind one ingress proxy :8000). The image is literally
  `FROM ghcr.io/openhands/agent-server`, so its overlay mirrors agent-server's.

Each gets a thin overlay Dockerfile that applies apt + Python upgrades on
top of an upstream maintainer-published base, then is scanned by Scout
or Trivy. Output images are tagged `:custom_base*` and pushed to
`docker.io/sgireddy/{openhands,agent-server,agent-canvas}`.

## agent-canvas FROM-SOURCE test build (branch `customize/canvas-integrations-1.54.0`)

Goal: ship a hardened canvas image built from a CUSTOMIZED canvas source (the
`sgireddy/OpenHands` fork, branch `customization-release_1.54.0`, which ungates
**Integrations** + **Connect-Repo** for the LOCAL backend) WITHOUT touching the
published production `custom_base-browser-1.54.0` tag.

Two-stage build, wired in `scripts/build-canvas-from-source.{sh,ps1}` (sh/ps1
parity; config in `.env` `CANVAS_SRC_*` / `CANVAS_TEST_OUT`):

1. **Stage 1** — `docker buildx build -f <fork>/docker/Dockerfile` builds the
   canvas image from the fork's modified TypeScript (frontend compiled from
   source). `AGENT_SERVER_IMAGE` / `AGENT_SERVER_VERSION` / `AUTOMATION_VERSION`
   are read from the checkout's `config/defaults.json` (1.54.0 → agent-server
   **1.71.1**, automation **1.41.1**). Pushed as the throwaway intermediate
   `…-integrations-src`.
2. **Stage 2** — `overlays/Dockerfile.agent-canvas` with `BASE_IMAGE` pointed at
   the stage-1 intermediate. SAME CVE flow as the published 1.54.0 overlay:
   apt live-mirror repoint, emSign/eMudhra family strip (OS store + certifi +
   pip-vendored), uv `UV_NATIVE_TLS`, Option-B `STRIP_BUILD_TOOLCHAIN=1`.
   `POLICY_MAX_CRITICAL=0`. Pushed to the DISTINCT test tag
   **`sgireddy/agent-canvas:custom_base-browser-1.54.0-integrations-test`**.

Both stages `--provenance=false`, multi-arch (amd64+arm64). Re-scan BY DIGEST
from the registry on BOTH arches; accept only the libxml2 browser floor
(CVE-2026-6653). Run the test tag side-by-side with production via
`examples/oh-canvas-integrations-test.sh` (own container, port 8005, reuses the
existing state volume). This is a TEST artifact; it does not replace
`examples/oh-canvas.sh`'s production pin.

Docker is required and runs on the host that owns the daemon + registry login
(agent writes the recipe; operator runs the paste-able block — see "How the
user prefers to operate").

## agent-canvas hardening (updated 2026-11-24: upgraded to 1.54.0, Option B)

> **Repeatable upgrade workflow:** the end-to-end procedure for bumping Canvas
> to a new upstream version (discover → scan → bump pins → build → re-scan by
> digest → publish multi-arch → update wiring) is captured as a repo skill at
> `.agents/skills/agent-canvas-upgrade/`. It auto-loads on upgrade requests
> (e.g. "test agent-canvas 1.54.x") and ships a `bump_canvas_version.sh` helper
> that rewrites all pin sites. Use it rather than re-deriving the steps.

Migration to the Agent Canvas stack ("Option B"). Canvas is an all-in-one image
`ghcr.io/openhands/agent-canvas:1.54.0` (digest
`sha256:c7ef232b8084c18e211969e050ea32c5345312c65291731330b2845bda7054c4`,
multi-arch) that bundles **agent-server/SDK 1.69.0** + the React frontend. Its
Dockerfile final stage is `FROM ${AGENT_SERVER_IMAGE}`, runs as USER
**openhands**, uses **system Python** (`/usr/local/lib/python3.13`, NO
`/usr/local/venv`), a single uv at `/usr/bin/uv` (0.13.7), and EXPOSE 8000 with
`ENTRYPOINT tini -- /opt/agent-canvas/entrypoint.sh`. (1.54.0 is the newest
published semver tag as of 2026-11-24; 1.55.0 did not yet exist.)

### Stock Trivy picture (Debian 13.8) = 4 CRITICAL

`trivy image --severity CRITICAL --pkg-types os,library` on stock 1.54.0 = **4
CRITICAL** (the chromium CVEs that affected 1.45.0 are already patched in this
newer base):
- `libxml2` CVE-2026-6653 — **NO FIX** (a Chromium dep, DoS-only). The accepted
  **floor** for any browser-capable image (same as agent-server's
  `custom_base-browser`).
- `linux-libc-dev` CVE-2026-139281 (netfilter IPv6 firewall bypass, 9.1) —
  **FIXED** in `6.12.121-1`; cleared by the overlay's apt live-mirror upgrade
  (stock ships `6.12.118-1` from the frozen snapshot). This is the exact CVE a
  bare agent-server 1.68.0-python scan also flags; building through the overlay
  fixes it.
- `linux-libc-dev` CVE-2026-143060 + CVE-2026-145924 — **NO FIX** in any Debian
  suite. Kernel HEADERS only (no running kernel in a container → not runtime-
  exploitable). Removable only by purging the C toolchain (see Option B below).

The Python stack is ALREADY fully patched in 1.54.0 (litellm **1.108.30**,
certifi **2026.11.20**) → 0 Python Criticals, so `PIP_UPGRADES_AGENT_CANVAS`
defaults EMPTY.

### Overlay `overlays/Dockerfile.agent-canvas`

Mirrors the agent-server overlay (apt live-mirror upgrade, full emSign/eMudhra
distrust of OS store + certifi family-strip, uv native-TLS + binary floor,
bundled npm/node CVE fixes, optional STRIP_* toggles). Canvas adaptations:
USER root to patch → **USER openhands** restored at end; inherited tini
ENTRYPOINT preserved; no venv branch exercised.

### Option B chosen: STRIP_BUILD_TOOLCHAIN is the canvas build DEFAULT

The two unfixable `linux-libc-dev` kernel-header Criticals cannot be cleared by
apt, so the user chose to purge the C/C++ build toolchain. The canvas overlay's
`ARG STRIP_BUILD_TOOLCHAIN` is now wired ON by default via a new
`BUILD_ARGS_<COMPONENT>` passthrough (space-separated `KEY=VALUE` → extra
`--build-arg` flags) in `scripts/build.{sh,ps1}`, defaulted in
`scripts/lib.{sh,ps1}` and documented in `.env.example`
(`BUILD_ARGS_AGENT_CANVAS=STRIP_BUILD_TOOLCHAIN=1`; the openhands/agent-server
defaults are empty). This purges `linux-libc-dev` + the cascade
(`build-essential gcc g++ libc6-dev libstdc++-14-dev make dpkg-dev` + binutils/
sanitizers) → browser-capable canvas drops **3 CRITICAL → 1** (only the
unfixable libxml2). KEPT: `libstdc++6`/`libgcc-s1` RUNTIME libs and
python/node/uv/chromium/git — so prebuilt wheels and existing binaries still
work; only in-sandbox compilation of native code is lost. Clear
`BUILD_ARGS_AGENT_CANVAS` to keep the toolchain and accept 3 Critical.
`STRIP_BROWSER_TOOLS=1` is still available for a literal Critical=0 image (also
removes chromium + libxml2; the in-sandbox browser tool then hard-fails).

### Verified build + PUBLISHED multi-arch (2026-11-24)

Built via the Apple-Silicon `ohpush` buildx builder with
`STRIP_BUILD_TOOLCHAIN=1`, `--provenance=false`, pushed to
`docker.io/sgireddy/agent-canvas` tag `custom_base-browser-1.54.0`:
- manifest list `sha256:9757893fbf5e5145185e3e0d6a9ea6da2609078ee2ae485139ab0bc6844a2976`
- amd64 `sha256:e479b14da41155d983838745950ecbc2db39a0a5ba41fb6148fd231463b1eb4a`
- arm64 `sha256:fa317a4858a1e5441779da298776615454cc412c99c9ec92185feb7446dc88cf`

Registry Trivy re-scan BY DIGEST confirmed **1 CRITICAL on BOTH arches** (the
accepted libxml2 only). In-image: toolchain gone (`gcc`/`make`/`linux-libc-dev`
absent), `libstdc++6`/`libgcc-s1` kept, agent-server 1.69.0, chromium
156.0.8078.149, **0 emSign** in OS store AND certifi cacert, uv 0.13.7 on
UV_NATIVE_TLS, npm 12.2.1, shell-quote 1.12.0. `examples/oh-canvas.sh` pins this
published manifest-list digest.

Wired as a first-class build component: `AGENT_CANVAS_{BASE,OUT}_{IMAGE,TAG}` +
`PIP_UPGRADES_AGENT_CANVAS` + `BUILD_ARGS_AGENT_CANVAS` in
`.env.example`/`lib.sh`/`lib.ps1`; `build.sh`/`build.ps1` accept `agent-canvas`
and include it in the default set.

### Canvas runtime facts (for the self-host cutover)

- Self-host needs ONLY the canvas image — runtime-api/MARS is Cloud-only.
- Single ingress **:8000**; the plan is to expose it on host **:3000** while the
  classic `:3002` (openhands-claude) stays up for a day. Bind localhost-only.
- LLM via the existing litellm proxy (`http://host.docker.internal:4000`,
  model `litellm_proxy/azure-gpt-5.6-terra`); Canvas's bundled litellm is OK too.
- Persistence volumes: `/home/openhands/.openhands` (settings/secrets/convos/
  automation DB) + `/projects` (user code). Conversation history does NOT carry
  over from the classic stack — acceptable per the migration plan.
- Settings API uses **PATCH** with `agent_settings_diff`; conversation create
  needs `agent_settings` with `secrets_encrypted:true`.

## Upstream version bump (2026-11-24, branch `upgrade/openhands-latest-safe-images`)

Bumped the source pins to the newest upstream + the latest SAFE package
versions (verified clean against OSV + PyPI-yanked on 2026-11-24). NOT yet
built/scanned/published — the Mac build host must run build + registry Trivy
re-scan BY DIGEST before these become a "published" set.

- **agent-server base**: `1.58.1-python` → **`1.64.0-python`** (SDK v1.64.0,
  newest GitHub release). Digest re-pinned in `overlays/Dockerfile.agent-server`
  to `sha256:184a3ba601d38f4267b74c42743dcbcf77d85b4b40b3a6f9e7bff736b9927886`
  (manifest list, multi-arch). `.env.example AGENT_SERVER_BASE_TAG` updated.
- **openhands app base**: operator-built; newest release is **v1.45.0**
  (`.env.example` comment updated). Still `OPENHANDS_BASE_TAG=latest`.
- **litellm window CHANGED**: SDK v1.64.0 pins `litellm>=1.108.3,<1.109`
  (was `>=1.93.0,<1.106` on v1.58.x). The old `1.93.2` pin is now OUT of the
  window and would break install. New pin **`litellm==1.108.16`** (newest
  1.108.x, OSV-clean, not the malicious 1.107.0). The `<1.109` cap matters:
  1.109 changes zero-usage cost accounting (SDK #7014); 1.106+ needs mcp>=2.
- **Python pins refreshed to latest safe** (OSV-clean at these versions; the
  OLD pins now carry freshly-disclosed advisories — see below):
  - `GitPython` 3.1.59 → **3.2.1** (3.1.59 now has GHSA/ PYSEC-2026-3982/3984 family)
  - `PyJWT` 2.14.0 → **2.15.1** (2.14.0 now GHSA-42vr-xj54-vc7v / x33g)
  - `jupyter_server` 2.20.0 → **2.21.1** (2.20.0 now GHSA-c3mw-737p-c7g2)
  - `certifi` 2026.10.19 → **2026.11.20**; `anyio` 4.14.2 → **4.16.0**;
    `lxml` 6.1.0 → **6.1.3**; `pip` 26.2.2 → **26.3**; `pillow` stays **13.0.0**.
  - pip **26.3** vendors certifi **2026.10.23** (≥ the overlay's 2026.10.19
    emSign floor), so the certifi-floor build guard still passes untouched.
- **uv / npm supply-chain pins UNCHANGED** — `UV_UPGRADE_VERSION=0.13.5`
  (0.13.6 uvx is dirty), `UV_NATIVE_TLS=1`, npm 12.2.1 / gemini-cli 0.39.1 /
  proxy-addr 2.0.8 / shell-quote 1.12.0 all still OSV-clean on 2026-11-24.
- **NEW pin — `Authlib==1.9.10`** (openhands only; agent-server ships no
  Authlib). A Trivy scan of the published `openhands:custom_base-slim` on
  2026-11-24 surfaced **Authlib 1.6.9 as CRITICAL** — `CVE-2026-96760`
  (signature-verification bypass via `deserialize_json`) + HIGH
  CVE-2026-114615/114616/116672 (auth bypass). Authlib was NOT in the
  `.env.example` PIP_UPGRADES list (the `-0c` notes mention 1.9.0, but 1.9.0
  is ITSELF still vulnerable — GHSA-8m4g-j4wp-wgcg / PYSEC-2026-4356; the fix
  floor is **1.9.1**). Pinned to 1.9.10 (latest, OSV-clean).

### Deployed "Option A" refresh — PUBLISHED 2026-11-24 (multi-arch)

Goal: ship the current launcher deployment on the safest images WITHOUT a risky
app version jump. The running launchers (`~/projects/oh_docker/oh.sh` +
`oh-claude.sh`) pin app **`slim-0c-1.10.0`** (openhands-ai 1.10.0 / SDK +
agent-server **1.33.0**) and sandbox **`custom_base-browser-1.33.0`**. We
re-hardened BOTH in place (refresh drifted deps) and republished under NEW DATED
tags (keeps old digests for rollback):

| Image | New tag | Manifest digest | Trivy CRIT |
|-------|---------|-----------------|------------|
| app | `sgireddy/openhands:custom_base-slim-0c-1.10.0-2026-11-24` | `sha256:d2095e18e4ce…` | **0** (amd64+arm64) |
| sandbox | `sgireddy/agent-server:custom_base-browser-1.33.0-2026-11-24` | `sha256:ed95530e31e0…` | **1** = libxml2 CVE-2026-6653 (no-fix Chromium dep, accepted browser floor) |

Built on the ohpush buildx builder, `--provenance=false`, registry re-scan BY
DIGEST (both arches). Leaf-dep bumps applied to the app (all were HIGH, NOT
Critical — the base was already Crit=0): Authlib 1.9.0→**1.9.10**, litellm
1.84.1→**1.108.16**, GitPython 3.1.59→**3.2.1**, PyJWT 2.14.0→**2.15.1**, urllib3
2.7.0→**2.8.0**, anyio→4.16.0, certifi→2026.11.20, lxml→6.1.3. `oh.sh` updated to
the new digests/tag; **`oh-claude.sh` intentionally left untouched** (it runs the
live agent session — editing it kills the conversation).

Live-tested on a scratch instance (port 3099, fresh data dir, same OH_SECRET_KEY):
app boots + alembic-migrates, a created conversation spawns the NEW sandbox image,
reaches status WORKING with **no ConversationInfo schema-skew error** (1.33.0
app↔1.33.0 sandbox match holds), `send-message` returns `success:true /
sandbox_status:RUNNING`, Chromium 156.0.8078.108 present, condenser imports OK.
Gotcha: the sandbox posts event webhooks to `host.docker.internal:<INTERNAL
port 3000>`, so a scratch app published on a non-3000 host port collides with the
prod :3000 container and shows harmless webhook 422s — a test-harness artifact,
not an image defect. To fully exercise agent replies, test on host port 3000.

### Two hard lessons from this upgrade

1. **The app canNOT be version-upgraded by the pip overlay.** `openhands-ai` is
   NOT pip-managed in the image — the app SOURCE is baked at `/app/openhands`
   (mypyc-compiled) and SHADOWS any `pip install --upgrade openhands-ai`. Bumping
   the pip package pulls a newer SDK while the baked app code stays old → import
   mismatch (e.g. 1.10.0 app code vs SDK 1.34.0 →
   `ImportError: LLMAgentSettings/AgentSettings`). A real app bump requires
   rebuilding the base from the app source (`make build` → `openhands:latest`,
   the documented `OPENHANDS_BASE_IMAGE` flow), then overlay-hardening — the
   deferred "app base sourcing" step. The `APP_UPGRADE` build-arg (added this
   session) only works for LEAF/plugin bumps, never the app framework itself.
2. **`agent-client-protocol` 1.0.0 (released 2026-11-24) breaks SDK ≤1.34.0.**
   It restructured the package and REMOVED `acp.helpers` (which SDK 1.19–1.34
   import as `from acp.helpers import image_block, text_block`). SDK's constraint
   `agent-client-protocol>=0.10.1` is too loose and resolves to 1.0.0. Correct
   pin for these SDKs = latest 0.x = **`agent-client-protocol==0.12.1`** (0.x API
   with `helpers`/`schema`/`transports`/`client.connection`). Only relevant when
   doing a from-scratch app/SDK install; the in-place 1.10.0 refresh kept the
   base's acp 0.10.1 and was unaffected.

### Overlay fix: emSign guard made idempotent

`Dockerfile.openhands`'s emSign-distrust step failed when re-run on an ALREADY
hardened `-0c` base: it grepped only active `^mozilla/emSign` lines (0 on a
hardened base, where they are already `!mozilla/emSign`) and aborted "filenames
may have changed upstream". Fixed to count BOTH active and `!`-blacklisted
entries; fails closed only when NEITHER form exists. Required for the re-harden
pattern (overlay-on-overlay). Honors the repo's "overlays must be idempotent"
rule.

### Trivy scan evidence (arm64, 2026-11-24, DB-current)

Scanned from the registry (this sandbox is unprivileged — the docker daemon
runs but container EXEC/`unshare` is denied, so overlay `docker build` RUN
steps can NOT run here; only registry image scans work). Final hardened
overlay images must still be BUILT + scanned on the Mac host.

- `ghcr.io/openhands/agent-server:1.64.0-python` (NEW base, UNHARDENED):
  **5 CRITICAL** (4 fixable = chromium deb13u1→u3 pair, cleared by the
  overlay apt upgrade; 1 no-fix = libxml2 CVE-2026-6653, the known-accepted
  Chromium dep), 832 HIGH (486 fixable, overwhelmingly chromium — apt upgrade
  clears, or STRIP_BROWSER_TOOLS removes the whole browser surface).
- `sgireddy/agent-server:custom_base-slim` (PUBLISHED, OLD 1.58.1 base):
  3 CRITICAL (libbrotli1, linux-libc-dev ×2) — all cleared by a rebuild on
  the newer base + snapshot→live apt; its litellm is still the old 1.93.2.
- `sgireddy/openhands:custom_base-slim` (PUBLISHED): **1 CRITICAL = Authlib
  1.6.9** (the gap now fixed above). The many HIGH python pkgs (cryptography,
  urllib3, mcp, pypdf, tornado, mistune, dulwich, …) are app-bundled deps;
  per `POLICY_MAX_CRITICAL=0` (HIGH unbounded) they are accepted/tracked, not
  gating. Rebuilding on the latest app base (v1.45.0) will refresh many.

## Latest published hardened slim set (2026-10-23, multi-arch amd64+arm64)

Built via the Apple-Silicon Mac's `ohpush` docker-container buildx builder
(DOCKER_CONFIG=$HOME/.docker-ssh), `--provenance=false`. Registry Trivy
re-scan BY DIGEST (see cache gotcha below):

| Tag | Manifest list | amd64 | arm64 | CRITICAL/arch |
|-----|---------------|-------|-------|---------------|
| `agent-server:custom_base-slim` (+`-1.58.1`) | `fdef4615e097…` | `8e9dc1327b2d…` | `412bb202e347…` | 1 (linux-libc-dev CVE-2026-93221, no fix, accepted) |
| `agent-server:custom_base-slim-0c` (+`-0c-1.58.1`) | `49d835335ecb…` | `48d702bca355…` | `995ce99bd4aa…` | **0** (snapshot→live apt + toolchain stripped) |
| `agent-server:custom_base-slim-0c-1.33.0` | `3eadbc3f6c8d…` | `74d1c41f7946…` | `14497f8cd0c4…` | **0** (matches app 1.10.0's bundled agent-server; +XFCE/libxml2 strip, uv/uvx 0.13.5) |
| `openhands:custom_base-slim-0c` (+`-0c-1.10.0`) | `d71f18d34c37…` | `86555e746c24…` | `edd8353b5481…` | **0** (snapshot→live apt + OpenSSH purged + py pins) |
| `openhands:custom_base-slim` | `40309da22f83…` | `6833f637c977…` | `b906d37d6bb4…` | **0** |

Both `-0c` images verified **Critical=0 on amd64 AND arm64** and eMudhra-clean
(OS store + certifi top/vendored stripped; agent-server uv on UV_NATIVE_TLS).
openhands `-0c-1.10.0` has OpenSSH purged (unfixable CVE-2026-60002) and pins
anyio 4.14.2 / certifi 2026.10.19 / Authlib 1.9.0 / GitPython 3.1.59 / PyJWT
2.14.0 / pillow 13.0.0 / pip 26.2.2. It is the classic `openhands.server.listen`
server line; its runtime contract matches the existing oh.sh (SANDBOX_USER_ID,
FILE_STORE_PATH=/.openhands) and alembic migrates the existing openhands.db +
v1_conversations in place, so conversation history carries forward.

### ⚠️ Upstream bases pin apt to a FROZEN Debian snapshot (critical gotcha)

Both bases set apt sources to `snapshot.debian.org/archive/debian[-security]/<TS>/`
(e.g. 20261019) with `Check-Valid-Until: no` for reproducibility. Consequence:
`apt-get upgrade` can NEVER pull security fixes published after that timestamp,
so Critical OS CVEs (libbrotli1 CVE-2026-111497→deb13u1, libgnutls→deb13u4,
perl→deb13u1, openssl/libssl→deb13u3, …) show as "fixed-but-available" yet stay
installed no matter how many times you rebuild — even `--no-cache`. Symptom:
Trivy reports e.g. `libbrotli1 1.1.0-2+b7` Critical with Status=fixed while apt
inside the base says "already newest". Fix: both overlays now repoint the
snapshot URIs to the LIVE `deb.debian.org` + `security.debian.org` mirrors
before `apt-get upgrade` (ARG `APT_SNAPSHOT_OVERRIDE=1`, default on; must run as
`USER root` — the agent-server base's default user is non-root). This trades
bit-reproducibility for security currency, which is the Critical=0 goal. Rebuild
0c releases periodically to stay current.

### oh.sh wiring (agent-server image for the sandbox)

The classic server resolves the sandbox image via
`openhands/app_server/sandbox/sandbox_spec_service.py:get_agent_server_image()`:
env `AGENT_SERVER_IMAGE_REPOSITORY` + `AGENT_SERVER_IMAGE_TAG`. When REPOSITORY
is a CUSTOM repo (not the upstream default), the TAG is used VERBATIM — no
version rewrite — so running agent-server 1.58.1 under an app that bundles 1.33.0
is accepted. Verified live: app `-0c-1.10.0` spawns
`sgireddy/agent-server:custom_base-slim-0c-1.58.1` sandbox containers and polls
their HTTP endpoint (handshake OK). `~/projects/oh_docker/oh.sh` and
`oh-claude.sh` pin the app by digest and set these two envs.

#### ⚠️ `AGENT_SERVER_IMAGE_REPOSITORY` must NOT include the `docker.io/` prefix

Use `sgireddy/agent-server`, NOT `docker.io/sgireddy/agent-server`. The preset
sandbox spec id is `get_agent_server_image()` = `"<repo>:<tag>"`, but when the
app reads a created sandbox back it stores
`sandbox_spec_id = container.image.tags[0]` (docker_sandbox_service.py:231), and
Docker's `image.tags` STRIPS the `docker.io/` registry prefix. With the prefix
in the env, the preset id (`docker.io/sgireddy/agent-server:…`) never equals the
stored id (`sgireddy/agent-server:…`), so
`live_status_app_conversation_service._start_app_conversation` hits
`assert sandbox_spec is not None` and every conversation fails to start (the
sandbox container launches, then the start aborts — orphaned sandboxes pile up).
Symptom in logs: `Error starting conversation / AssertionError` at
`live_status_app_conversation_service.py:393`. The app image var (run/pulled
directly) may keep the `docker.io/` prefix; only the agent-server REPOSITORY env
is prefix-sensitive because of the `image.tags[0]` comparison.
NOT yet rebuilt/pushed multi-arch: the *regular* (non-slim) `custom_base`
tags, and the openhands regular base needs a source-built `openhands:latest`
(0.x fork) which isn't present — deferred, pending the 1.x base-sourcing call.

### agent-server's 1 remaining Critical — deliberate accept, with an opt-out

CVE-2026-93221 lives in `linux-libc-dev` (Linux KERNEL HEADERS). No upstream
fix; NOT runtime-exploitable in a container (the container uses the host
kernel; these are compile-time `.h` definitions). Purging it cascades (via
`libc6-dev`) to the whole C/C++ toolchain: build-essential, gcc/g++,
libstdc++-14-dev. The runtime `libstdc++6` lib is KEPT.

Policy call: this is an **agent sandbox** where agents routinely compile native
code / pip-install C-extension packages at runtime, so removing the toolchain
to win a non-exploitable kernel-header CVE is usually a BAD trade. So the
published default KEEPS the toolchain and accepts the 1 CVE. The overlay now
has `ARG STRIP_BUILD_TOOLCHAIN` (default OFF) that purges it for a true
Critical=0 image when you KNOW runtime compilation isn't needed. Proven on
arm64: with the flag, Trivy = 0 Critical, gcc/linux-libc-dev gone, libstdc++6
runtime intact. Use `apt-get purge -y linux-libc-dev && apt-get autoremove
--purge -y` (purging the root lets apt compute the clean 8-pkg cascade; an
explicit+wildcard list trips `pkgProblemResolver` breaks — don't do that).

### Base images are now DIGEST-pinned

Overlay `BASE_IMAGE` defaults are pinned by `@sha256:` (not floating tags) for
reproducible, tamper-evident builds and to avoid the tag-drift class that
caused the stale-scan scare:
- agent-server → `ghcr.io/openhands/agent-server:1.58.1-python@sha256:3ec59797…`
- openhands    → `docker.io/sgireddy/openhands:custom_base@sha256:7b3e9c5d…`
Re-pin when bumping the base.

### Trivy cache gotcha (cost us a scare on this push)

`trivy image <tag>` served a STALE result for
`sgireddy/agent-server:custom_base-slim` — reporting 30 Criticals with the
OLD `1.19.1`-era digest's versions (certifi 2026.2.25, uv 0.11.5, anyio
4.13.0, perl 5.40.1-6, linux-libc-dev 6.12.85). dpkg ground truth inside the
freshly pushed image proved it clean+patched (perl 5.40.1-6+deb13u1, gnutls
+deb13u4, linux-libc-dev 6.12.113, certifi 2026.10.19, uv 0.13.5). Fix:
`trivy clean --all` then **scan BY DIGEST**, not by tag. Always verify a
suspicious Trivy result against `dpkg-query -W` / on-disk versions before
believing it.

## Build / scan / push topology

The repo is developed on **two Macs** but **only the Intel Mac has a
working Docker daemon, Docker Desktop login, and credential keychain**.
All builds, scans, and pushes happen on that host.

The agent typically runs in a Linux container that **does not have**
Docker locally. It drives the Intel Mac via SSH (host alias `mac`):

```
ssh mac '<command>'           # arbitrary command on Intel Mac
DOCKER_CONFIG=$HOME/.docker-ssh   # logged-in Docker config inside SSH sessions
                                  # (the default $HOME/.docker uses macOS keychain
                                  # which is locked from non-GUI sessions)
```

**Two-step setup for `~/.docker-ssh` (one-time):**

1. From an interactive Mac Terminal.app session (so credsStore is reachable):
   ```
   DOCKER_CONFIG=$HOME/.docker-ssh docker login -u sgireddy
   ```
   This populates `~/.docker-ssh/config.json` but with `credsStore:
   "osxkeychain"` — which **doesn't help SSH-driven docker** because
   keychain is still locked from non-GUI sessions.
2. Strip the `credsStore` line and re-login. The CLI will print a
   "stored unencrypted" warning, which is what we want — token now lives
   in the file:
   ```
   python3 -c 'import json; p="$HOME/.docker-ssh/config.json"; d=json.load(open(p)); d.pop("credsStore", None); d.pop("credHelpers", None); json.dump(d, open(p, "w"), indent=2)'
   DOCKER_CONFIG=$HOME/.docker-ssh docker login -u sgireddy
   ```
   After this, `ssh mac 'env DOCKER_CONFIG=$HOME/.docker-ssh docker push …'`
   works without keychain unlock.

Also wire buildx + plugins into `~/.docker-ssh` (else SSH sessions can't
find buildx):
```
mkdir -p ~/.docker-ssh
ln -sfn ~/.docker/cli-plugins ~/.docker-ssh/cli-plugins
ln -sfn ~/.docker/buildx      ~/.docker-ssh/buildx
```

Scout binary inside SSH sessions is keychain-blocked even with
`DOCKER_CONFIG` workaround (Scout requires interactive login). Use
**Trivy** for any scan driven from the agent. The user can run Scout
manually from a Terminal.app GUI session and paste output back.

Trivy install: `brew install trivy` (already installed at
`/opt/homebrew/bin/trivy` on Apple-Silicon Mac, may differ on Intel).

## Key paths

| Where               | Path                                                        |
|---------------------|-------------------------------------------------------------|
| Mac canonical repo  | `~/projects/openhands-deployment` (i.e. `/Users/you/projects/openhands-deployment`) |
| Build context       | same dir                                                    |
| Scan reports        | `~/openhands-deployment/reports/<timestamp>/`               |
| Runtime data        | `~/openhands-deployment/` (outside repo by design)          |
| Build scripts       | `scripts/build.sh` / `build.ps1`                            |
| Verify scripts      | `scripts/verify.sh` / `verify.ps1`                          |
| Update upstream pin | `scripts/update.sh` / `update.ps1`                          |
| Overlays            | `overlays/Dockerfile.{openhands,agent-server}`              |

## Cross-arch policy

User wants **multi-arch (linux/amd64 + linux/arm64)** for both images.
Intel Mac builds natively on amd64 and uses QEMU emulation for arm64
through `docker buildx` (slow but works).

The Apple-Silicon Mac is the opposite: native arm64, emulated amd64.
Either works. The Intel Mac was chosen for this work because amd64
is the dominant deploy target (faster native scan).

## Critical-CVE policy

`POLICY_MAX_CRITICAL=0` in `.env` — build fails if final image has any
Critical-severity CVE that has a fix available. Unfixable Criticals can
be temporarily allowed via `--ignore-unfixed` style filtering, but the
user explicitly does NOT want that filter as default; the goal is
**Critical=0 across the board**, achieved by removing the unused
components that carry the CVEs.

## emSign / eMudhra CA distrust (2026-10)

The emSign root (eMudhra's CA brand) had compromised intermediate CA
keys and is being distrusted everywhere. It shows up in **three**
independent trust stores in our images, and each needs its own fix —
removing one does NOT cover the others:

1. **Debian system trust store** (`ca-certificates`). Debian blacklisted
   `emSign ECC Root CA - G3` in `ca-certificates 20260816+nmu1`
   (bug #1151413, NMU 2026-10-20) but that upload only reached
   `sid`/`forky`. `trixie` (20250419) and `bookworm` (20230311+deb12u1)
   still trust it, so `apt-get upgrade` alone does NOT remove it.
   **IMPORTANT: emSign is a FAMILY of roots, not just G3.** trixie
   `ca-certificates 20250419` ships FOUR emSign roots:
   `emSign_ECC_Root_CA_-_C3`, `emSign_ECC_Root_CA_-_G3`,
   `emSign_Root_CA_-_C1`, `emSign_Root_CA_-_G1`. The first overlay version
   only blacklisted G3 and the build-guard (correctly) FAILED because the
   other three survived in `/etc/ssl/certs`. The overlays now blacklist
   **every** `mozilla/emSign*` line (prefix with `!`, case-insensitive,
   then `update-ca-certificates --fresh`). Default-on; opt out with
   `--build-arg KEEP_EMSIGN_ROOT=1` once stable backports the distrust.
   The overlay step self-verifies and fails the build if NO emSign entry
   is found (upstream rename) or if ANY emSign link survives in
   `/etc/ssl/certs`. (This fail-closed guard is what caught the G3-only
   gap on the 1.58.0-python base — keep it.)
2. **Python `certifi`** (`GHSA-6q48-6c7w-9gw2`) — bundles its own CA
   pem. **Bumping to `certifi 2026.10.19` is necessary but NOT sufficient.**
   That release removes only the ONE compromised root
   (`emSign ECC Root CA - G3`); it STILL ships three other eMudhra roots
   (`emSign Root CA - G1`, `emSign Root CA - C1`,
   `emSign ECC Root CA - C3`). Trivy stops flagging the package (the CVE'd
   root is gone) but the Python TLS path (litellm/requests/httpx/pip) would
   keep trusting eMudhra. The overlays run `overlays/strip-emsign-certifi.py`
   on BOTH the top-level `certifi/cacert.pem` AND pip's vendored
   `pip/_vendor/certifi/cacert.pem` to remove the whole family — matching the
   OS-store distrust. The emSign-residue guard in the overlay step fails the
   build if any eMudhra marker survives. Pin certifi via `PIP_UPGRADES_*`.
   NOTE: pip's **vendored** certifi is a SEPARATE copy Trivy reports by the
   version in `pip/_vendor/certifi/__init__.py` (`__version__`),
   `pip/_vendor/vendor.txt`, and `pip/_vendor/bom.cdx.json`.
   **Simplified approach (2026-10-23):** rather than hand-replacing the vendored
   dir + rewriting those three markers, we rely on a FIXED pip. `pip==26.2.2`
   already vendors certifi 2026.10.19 with all three markers consistent, so
   Trivy is clean with zero file surgery. We just (a) carry `pip==26.2.2` in
   `PIP_UPGRADES_*`, and (b) strip the residual non-G3 emSign family from the
   vendored `cacert.pem` (contents only; version metadata untouched). The
   overlay fails the build if the vendored certifi version is still `< 2026.10.19`
   (tells you to bump pip). The old `fix-pip-sbom-certifi.py` + cp-replace +
   `vendor.txt` sed are **removed**. Agent-server's base pip is already 26.2.2;
   the openhands app base ships pip 26.0.1 (vendored certifi 2026.01.04) so the
   pip bump is REQUIRED there.
3. **`uv`** (`GHSA-hq85-5cpj-mr62`) — vendors a `webpki-root-certs` bundle
   **compiled into the binary** (NOT certifi). Fixed in `uv 0.13.4`, BUT, like
   certifi, that only dropped `emSign ECC Root CA - G3`; uv's bundle still
   embeds the rest of the family (verified via `strings /usr/bin/uv`: `emSign
   ECC Root CA - C3`, `emSign Root CA - C1`, `emSign Root CA - G1`).
   - **Do NOT pin uv via pip.** The base `agent-server` ships `uv` as a
     standalone **musl binary at `/usr/bin/uv`** (0.13.5 on 1.58.1-python),
     which is NOT a pip package. `pip install uv==x` cannot change it; it only
     drops an equal/older pip-packaged uv at `/usr/local/bin/uv` that SHADOWS
     the newer one (PATH puts `/usr/local/bin` first). The old `uv==0.13.4` pin
     was therefore both ineffective and a downgrade — removed from
     `PIP_UPGRADES_AGENT_SERVER`.
   - **Fix = `ENV UV_NATIVE_TLS=1`** in the overlay. uv then verifies against
     the platform trust store (rustls-platform-verifier) instead of its vendored
     bundle, and we already stripped the whole emSign family from that OS store.
     Proven on 1.58.1-python: `UV_NATIVE_TLS=1` + empty cert file/dir →
     `invalid peer certificate: UnknownIssuer`; + cleaned store (0 emSign) →
     success. The overlay guards the build if the OS bundle still has emSign.
   - **Defense-in-depth assertion:** the overlay also fails the build if the
     base's uv is `< ARG UV_MIN_VERSION` (default `0.13.4`) — the uncompromised
     floor from GHSA-hq85-5cpj-mr62 — so a future base regression is caught
     loudly even though native TLS already neutralizes the trust path. Uses
     `sort -V` so `0.13.10 >= 0.13.4` compares correctly. Base is currently uv
     0.13.5 (also the latest on PyPI), so the assertion passes. We do NOT pin uv
     via pip (that can't move the standalone `/usr/bin/uv` binary and would only
     shadow it with an older pip-packaged uv).
   - `openhands` has **no uv binary**, so this only applies to `agent-server`.

### eMudhra/emSign validation matrix (pip / uv / certifi)

| Component | Trusts eMudhra via | Advisory | Affected | Advisory-"safe" | Still family-dirty at "safe"? | How we make it eMudhra-CLEAN |
|-----------|--------------------|----------|----------|-----------------|-------------------------------|------------------------------|
| **certifi** | own `cacert.pem` | GHSA-6q48-6c7w-9gw2 (PYSEC-2026-4320) | `>=2019.03.09, <2026.10.19` | `2026.10.19` | **Yes** — keeps emSign G1/C1/ECC-C3 | pin `2026.10.19` + `strip-emsign-certifi.py` removes the whole family from `cacert.pem` |
| **pip** | its **vendored** certifi (`pip/_vendor/certifi`) + `bom.cdx.json` SBOM | *(no pip-specific CVE; inherits certifi's)* | pip whose vendored certifi `<2026.10.19` (e.g. pip 26.0.1 → 2026.01.04) | **pip 26.2.2** (vendors certifi 2026.10.19, all markers consistent) | **Yes** — same G1/C1/ECC-C3 remain | pin `pip==26.2.2` in `PIP_UPGRADES_*` (fixes the version with no file surgery) + strip the emSign family from the vendored `cacert.pem` |
| **uv** | `webpki-root-certs` **compiled into `/usr/bin/uv`** | GHSA-hq85-5cpj-mr62 (PYSEC-2026-4321) | `<0.13.4` | `0.13.4` | **Yes** — keeps emSign C3/C1/G1 | `ENV UV_NATIVE_TLS=1` → uv uses the cleaned OS trust store, bypassing the vendored bundle |

Bottom line: **the published "safe" versions (certifi 2026.10.19, uv 0.13.4) are
necessary but NOT sufficient** — each still ships the non-G3 emSign roots. Only
the overlay's family-strip (certifi/pip) + native-TLS (uv) + OS-store distrust
make the images genuinely eMudhra-clean. Verified 0 emSign in: OS store, certifi
top-level cacert, pip-vendored cacert; and uv bound to the 0-emSign OS store.

Related TLS-cert bug bundled alongside: `anyio` `CVE-2026-63374` (TLS
certificate spoofing via IDNA) — fixed in `anyio 4.14.2`.

### `linux-libc-dev` kernel-header CVEs (accepted, not runtime-applicable)

Trivy flags two Criticals on the `linux-libc-dev` package in the
agent-server (1.58.0-python base, Debian 13.7):

- `CVE-2026-93221` — **no fix available** in any suite.
- `CVE-2026-98805` — fixed in `6.12.113-1`, but that version is **not in
  the base image's pinned apt snapshot** (`snapshot.debian.org/.../
  20261004T000000Z`); the newest candidate there is `6.12.111-1`, so
  `apt-get upgrade` cannot pull it. (Confirmed via `apt-cache policy`.)

`linux-libc-dev` is **kernel headers only** — there is no running kernel in
the image; containers use the host kernel. These kernel CVEs are therefore
not exploitable through the headers package at runtime. We accept them and
do NOT purge the package by default, because removing it cascades to
`libc6-dev`/the C toolchain (`libc6-dev depends on linux-libc-dev`), which
the sandbox may need to build C-extension wheels at runtime. If a literal
`Critical=0` Trivy number is required, the user can opt into a toolchain
strip, accepting the loss of in-sandbox compilation. Scout/Trivy will keep
listing these until Debian backports `6.12.113-1` into the pinned snapshot.

## Trivy CRITICAL review snapshot (2026-10-22)

Scanned the **published** Hub slim images with fresh Trivy DB. Both have
accumulated Criticals because the artifacts predate these CVEs — a
rebuild + re-push is required. Most OS Criticals clear automatically on
rebuild (fixed versions are in `trixie-security`); the pip ones need the
`PIP_UPGRADES_*` pins now recorded in `.env.example`.

`sgireddy/openhands:custom_base-slim` — 28 Critical:
- OS (fixed on rebuild): `libgnutls30t64` 3.8.9-3+deb13u2→u4 (2),
  `perl*`/`libperl5.40` 5.40.1-6→+deb13u1 (many).
- OS (NO fix, document): `openssh-*`/`ssh` `CVE-2026-60002`.
- Python pins: `certifi`→2026.10.19, `anyio`→4.14.2, `litellm`→1.84.0
  (`CVE-2026-49468`), `pillow`→13.0.0 (4 CVEs), `GitPython`→3.1.59,
  `PyJWT`→2.14.0, `jupyter_server`→2.20.0.

`sgireddy/agent-server:custom_base-slim` — 31 Critical:
- OS (fixed on rebuild): `libglib2.0-0t64`/`-data` →2.84.4-3~deb13u4 (2),
  `libgnutls30t64` →u4 (2), `perl*` →+deb13u1, `linux-libc-dev`
  →6.12.113-1 (the fixed ones).
- OS (NO fix, document): `libxml2` `CVE-2026-6653`; `linux-libc-dev`
  `CVE-2026-93221` (kernel *headers* only — not a running kernel, low
  runtime impact; consider dropping the dev package).
- Node (bundled npm): `@google/gemini-cli` 0.38.0→0.39.1
  (`CVE-2026-12537`, RCE), `proxy-addr` 2.0.7→2.0.8, `tar` →7.5.19
  (`CVE-2026-59873`). **Now fixed in the overlay** (see below).
- Python pins: `certifi`→2026.10.19, `uv`→0.13.4, `anyio`→4.14.2.

Re-scan from the registry after rebuild/push to confirm 0C.

## Rebuild on 1.58.0-python base — local Trivy verification (2026-10-22)

Built `overlays/Dockerfile.agent-server` against
`ghcr.io/openhands/agent-server:1.58.0-python` (Debian **13.7**), linux/arm64,
`--load` for local scan, with `STRIP_BROWSER_TOOLS=1 STRIP_DIND=1` and
`PIP_UPGRADES="certifi==2026.10.19 uv==0.13.4 anyio==4.14.2 litellm==1.93.2"`.

Trivy CRITICAL went 4 → 2 after the overlay fixes. Remaining 2 are both
`linux-libc-dev` kernel-header CVEs (accepted — see the emSign section above).

Fixes that cleared the others (all now in the overlays):
- **shell-quote** — the bundled copy in
  `/openhands/.openvscode-server/node_modules/shell-quote` was 1.8.3
  (`CVE-2026-9277` ACE). 1.8.4 was ALSO vulnerable (`CVE-2026-102422`), so we
  pin **1.12.0** (latest, 0 OSV advisories) and replace every bundled copy via
  `npm pack` (download-only; doesn't disturb the dep tree).
- **certifi / emSign** — version and bundle-contents are separate problems.
  History (what we first built) then the simplified current approach:
  - FIRST approach (now removed): hand-fix all three pip-vendored markers —
    `pip/_vendor/certifi/__init__.py` `__version__`, `pip/_vendor/vendor.txt`,
    and `pip/_vendor/bom.cdx.json` (Trivy reads the SBOM in preference and kept
    reporting the old 2026.6.17) — via a cp-replace + sed + `fix-pip-sbom-certifi.py`.
  - CURRENT approach (2026-10-23): rely on a FIXED pip for the VERSION, then
    only strip the bundle CONTENTS:
    1. top-level `certifi` — pin `2026.10.19` via PIP_UPGRADES + strip the 3
       residual eMudhra roots from its `cacert.pem`.
    2. pip's vendored certifi — pin `pip==26.2.2` (vendors certifi 2026.10.19
       with consistent `__version__`/`vendor.txt`/`bom.cdx.json`, so Trivy is
       clean with no file surgery) + strip the emSign family from its
       `cacert.pem`. Build fails if the vendored certifi is still `< 2026.10.19`.
    `fix-pip-sbom-certifi.py` and the cp-replace/sed are gone.

Verified in the built images: OS trust store has no emSign; `certifi.where()`
and the pip-vendored cacert both have 0 emSign records; installed versions
certifi 2026.10.19, litellm 1.93.2, anyio 4.14.2, shell-quote 1.12.0;
pip 26.2.2 (vendored certifi 2026.10.19); uv 0.13.5 on native TLS.

## openhands slim overlay — local Trivy verification (2026-10-23)

Built `overlays/Dockerfile.openhands` on top of local `openhands:custom_base`
(the documented slim-on-custom_base pattern), linux/arm64, `--load`, with
`STRIP_VSCODE_BUILD_ARTIFACTS=1`, the new `STRIP_OPENSSH=1`, and
`PIP_UPGRADES="certifi==2026.10.19 anyio==4.14.2 litellm==1.93.2 pillow==13.0.0
GitPython==3.1.59 PyJWT==2.14.0 jupyter_server==2.20.0 lxml==6.1.0"`.

Result: **Trivy CRITICAL = 0** (HIGH 153 → 130). Verified in-image: OS trust
store has no emSign; `/app/.venv` certifi cacert 0 emSign, certifi 2026.10.19,
litellm 1.93.2, anyio 4.14.2, pillow 13.0.0, lxml 6.1.0; no openssh packages.

The certifi/emSign overlay steps run as the **openhands** user and correctly
target the `/app/.venv` venv (stripped 3 eMudhra roots from the top-level
cacert, synced the pip-vendored copy). Confirms the mirrored fixes work in the
app image's venv layout.

### OpenSSH `CVE-2026-60002` (client-side, unfixable) — removed via STRIP_OPENSSH

The openhands base ships openssh 1:10.0p1-* (client/server/sftp-server/ssh).
`CVE-2026-60002` is a use-after-free in the `ssh` **client** when a server
swaps its host key during a key re-exchange (pre-OpenSSH 10.4, client-side
only). Debian has **no fix in any suite**, so it shows as 4 Criticals (one per
openssh sub-package). The app runs no sshd and uses git over HTTPS+token (git
only *Recommends* ssh-client, does not depend on it), so OpenSSH is unused.

`overlays/Dockerfile.openhands` now has an opt-in `STRIP_OPENSSH` build-arg that
purges all four openssh packages (verified: no cascade to git/libssl) with a
fail-closed post-purge dpkg check. Default OFF (keeps git+ssh). Enabling it is
what takes the openhands slim to 0 Critical. agent-server does NOT ship openssh,
so no equivalent flag is needed there.

Still TODO: the multi-arch `--push` of both images + registry re-scan. For a
fully current openhands app, note the local base is the **0.x** source fork
(`~/projects/OpenHands`, describe `0.22.0-...`), not the new 1.x SDK app — the
1.x app is distributed differently and is a separate base-sourcing decision.

## Base-image currency + litellm supply-chain (2026-10-22)

Target the newest published bases:

- **agent-server**: `ghcr.io/openhands/agent-server:1.58.0-python` (newest
  release, multi-arch amd64+arm64, Debian 13.4 / Trixie). `.env.example`
  `AGENT_SERVER_BASE_TAG` bumped 1.19.1-python → 1.58.0-python.
  `scripts/update.{sh,ps1}` already derive this tag from the SDK's latest
  GitHub release, so they need no edit.
- **openhands app**: newest OpenHands release is **v1.31.0** (2026-10-22).
  The 1.x app is SDK-based and is NOT published as a single `1.31.0`
  container under `openhands/openhands` or `all-hands-ai/openhands` (those
  are the legacy 0.x line). Build the base locally from the `v1.31.0` tag
  (`make build`) or use your fleet's derived image — the repo's
  `OPENHANDS_BASE_IMAGE=openhands:latest` local-build flow is unchanged.

### litellm — pin `1.93.2`, never `1.107.x`

Both images pull litellm via `openhands-sdk` v1.58.0, which constrains
`litellm>=1.93.0,<1.106` (1.106+ needs `mcp>=2`, breaks on mcp 1.x; see
software-agent-sdk #6088). Evidence from OSV (2026-10-22):

- **`litellm` 1.107.0 is MALICIOUS** — OSV `MAL-2026-2144` (also 1.82.7,
  1.82.8). 1.107.0 is yanked from PyPI (install → 404). **Never pin it.**
- `CVE-2026-84377` (`GHSA-3cv6-jpf6-8222`): authenticated SSRF +
  provider-credential exfiltration. Fixed on the 1.93 branch in **1.93.2**
  (mainline 1.88.6). The SDK lock target 1.93.0 and our old 1.84.0 pin are
  both still vulnerable.
- Secure+compatible window is therefore **[1.93.2, 1.106)**. We pin
  `litellm==1.93.2` (minimal bump off the SDK's own branch, fixes 84377).
  1.105.x is the newest within the cap if a newer one is ever wanted.
- Residual no-fix litellm advisories (`CVE-2026-1277x`/`1279x`) are
  authenticated-proxy issues; OpenHands uses litellm as a client library,
  so they do not apply. Accept/track like the no-fix OS CVEs.

`litellm==1.93.2` is now in both `PIP_UPGRADES_OPENHANDS` and
`PIP_UPGRADES_AGENT_SERVER` (the agent-server bundles the SDK too, so it
ships litellm and needs the same pin).

### Bundled-npm fix (agent-server overlay)

A default-on step updates the npm toolchains and ACP agent CLIs in place
rather than stripping them (the ACP agents are a product feature):

- Update bundled `npm` to `12.2.1` in both `/usr/local` and
  `/opt/acp-node` — it vendors `tar ^7.5.22`, clearing every
  `npm`-internal `tar` copy (`CVE-2026-59873`).
- Update `@google/gemini-cli` to `0.39.1` (`CVE-2026-12537` RCE).
- Refresh `proxy-addr` to `2.0.8` under `claude-agent-acp`
  (best-effort; the `POLICY_MAX_CRITICAL=0` scan gate is the backstop).

Pins are build-args (`NPM_PIN`, `GEMINI_CLI_PIN`, `PROXY_ADDR_PIN`); opt
out with `--build-arg KEEP_BUNDLED_NPM=1`. This step needs network and
could not be exercised in the authoring environment — validate on the
first Mac build; the self-fail/scan-gate catches a wrong path assumption.

### No-fix OS CVEs — decisions

These have no fixed Debian package yet; accept and track, do not strip:

- `openssh-*`/`ssh` `CVE-2026-60002` (openhands) — openssh is used for
  git-over-SSH; keep. Revisit when `trixie-security` ships a fix.
- `libxml2` `CVE-2026-6653` (agent-server) — core library, broadly
  depended on; keep.
- `linux-libc-dev` `CVE-2026-93221` (agent-server) — kernel *headers*,
  not a running kernel; negligible runtime risk. Removable if nothing
  compiles against headers at runtime, but kept by default to avoid
  breaking source builds of pip packages.

Because these are unfixable, they do NOT violate `POLICY_MAX_CRITICAL=0`
when the scan gate is run with fixed-only filtering; keep the default
(no `--ignore-unfixed`) and treat them as a documented exception.

## Known-good patterns

- **Match the agent-server image to the app's BUNDLED version.** The app
  (`openhands` image) ships a pinned `openhands-agent-server` (check with
  `docker exec <app> /app/.venv/bin/python -c 'import importlib.metadata as m;
  print(m.version("openhands-agent-server"))'`). The sandbox agent-server
  image MUST be **<= that version** (ideally ==). A NEWER agent-server returns
  a `ConversationInfo` JSON with fields the app's older pydantic model rejects
  (`extra_forbidden`, e.g. `agent.mcp_config.default.enabled`), so every
  conversation start dies at
  `live_status_app_conversation_service.py:_start_app_conversation` ->
  `ConversationInfo.model_validate`. Symptom: HTTP 200 on create, then
  "Error starting conversation" with a pydantic ValidationError. app 1.10.0
  bundles agent-server **1.33.0** -> build `custom_base-slim-0c-1.33.0`.
- **Older agent-server bases (1.33.x) are dirtier than 1.58.x** and need two
  extra fixes the 1.58.1 build never exercised:
  1. **uv lives in TWO places** (`/usr/local/bin` AND `/usr/bin`) and is uv
     **0.11.x** (base). The old binary-swap only touched `command -v uv` (one
     path) and left a stale `uv-*.dist-info` METADATA -> Trivy flagged uv
     `GHSA-hq85-5cpj-mr62` (emSign) + vendored `zip` `CVE-2026-115905`. The
     overlay now enumerates the whole FS, replaces every `uv` below
     `UV_MIN_VERSION`, removes stale `uv-*.dist-info`, and purges `/root/.cache/uv`.
  2. **`uvx` is a thin shim** that reports the *uv* binary's `--version`. After
     uv is upgraded, `uvx --version` prints the NEW version, so a version-gated
     check skips the stale uvx shim — whose OWN embedded crates still vendor the
     vulnerable `zip`. Fix: replace `uvx` by **content** (`cmp -s` vs the pinned
     tarball), never by `--version`.
- **Pin uv to 0.13.5, NOT 0.13.6.** The official **0.13.6 `uvx`** binary is
  flagged for vendored `zip` 8.1.0 (CVE-2026-115905); **0.13.5**'s uvx is clean
  (it is the version proven 0C in the 1.58.1 slim image). Both are
  >= UV_MIN_VERSION so the emSign fix still holds. (`UV_UPGRADE_VERSION=0.13.5`.)
- **`STRIP_BROWSER_TOOLS` now also purges the XFCE/GTK desktop stack.** On the
  1.33.x base the desktop environment (`xfce4*`, `thunar`, `libgtk-3-*`,
  `shared-mime-info`, `libxklavier16`, ... ~29 pkgs) is installed TOP-LEVEL, so
  the chromium/VNC `--auto-remove` does not drag it out. It carries **libxml2**,
  whose **CVE-2026-6653 has no apt fix** -> the only remediation is removing the
  unused component. The overlay does an unconditional `apt-get purge` of the
  desktop set + `libxml2` (purge is a harmless no-op for already-absent known
  packages), then `autoremove --purge`, then asserts libxml2 is gone. 1.58.1 has
  no libxml2 at all (newer base), which is why it was 0C without this step.
- **Known-clean agent-server 1.33.0:** `custom_base-slim-0c-1.33.0`, verified
  Trivy CRITICAL=0 (arm64 native), emSign=0 in OS store + certifi, libxml2
  removed, uv/uvx 0.13.5, `UV_NATIVE_TLS=1`.

- **Strip unused embedded stacks** rather than chasing upstream-no-fix
  CVEs. Pattern: add `ARG STRIP_X=""` to overlay; when set, run
  `apt-get purge --auto-remove` for the unused package set.
- **Use `apt-get autoremove --purge`** after a purge so transitive
  deps come out too (this is how Mesa/X11/freedesktop libs got cleared
  in the agent-server slim variant — they were transitive of `x11-utils`).
- **Browser tool needs Chromium.** The agent's browser tool drives the
  system `/usr/bin/chromium` (base sets `PUPPETEER_EXECUTABLE_PATH`; no
  `ms-playwright` cache). `STRIP_BROWSER_TOOLS=1` deletes that binary, so
  new conversations hard-fail at startup: *"Chromium is required for
  browser operations but is not installed."* If browsing is needed, build
  with `STRIP_VNC_DESKTOP=1` instead (keeps Chromium; removes only the
  unused TigerVNC/noVNC/XFCE desktop). This clears the tigervnc
  (CVE-2026-34352) and node-undici (CVE-2026-1525) Criticals but leaves
  **libxml2 CVE-2026-6653** (unfixable DoS) because libxml2 is a Chromium
  dependency — that one Critical is the floor for any browser-capable
  image. Tag: `custom_base-browser-1.33.0`. Verified: chromium launches
  headless, VNC/XFCE gone, Trivy = 1C (libxml2 only).
- **`/usr/local/bin/node`** (bundled by openvscode-server, v22) is
  independent of Debian's `/usr/bin/node` (v20). Removing the system
  Node 20 does NOT break the embedded VS Code.
- **PIP_UPGRADES build-arg** already exists in both overlays for
  Python pinning. Use it for litellm / lxml / cryptography / urllib3
  type upgrades — much simpler than rebuilding Python wheels.
- **npm packages baked into `node_modules`** are harder. Either accept
  them, use npm `overrides` in a package.json patch, or remove the
  bundled tool that pulled them in.
- **`docker buildx --push` MUST include `--provenance=false`** when the
  goal is "Scout sees 0 Critical". BuildKit's default in-toto SLSA
  provenance attestation lists the BASE_IMAGE as a `resolvedDependency`
  (`pkg:docker/<base-ref>?platform=...`). Scout follows that pointer
  and indexes the **base image's** SBOM as if those packages were still
  present — so Critical CVEs you cleanly purged with apt-get get
  reported anyway. Trivy is unaffected (it scans actual layers).
  Symptom: Trivy 0C, Scout 1C+, Scout's report says
  `provenance: <git ref> <last commit SHA before push>`. Disable the
  attestation with `--provenance=false`. (We could alternatively try
  attaching a fresh image SBOM via `--attest type=sbom` but that
  requires an extra scanner pass and isn't tested in this repo.)

## Tags currently on Docker Hub

| Tag                                              | Manifest list digest        | Purpose                                              |
|--------------------------------------------------|-----------------------------|------------------------------------------------------|
| `sgireddy/openhands:custom_base`                 | `7b3e9c5d5523…`             | regular hardened                                     |
| `sgireddy/openhands:custom_base-slim`            | `d3202281ddc4…`             | strip vscode build sandbox + bump litellm/lxml       |
| `sgireddy/agent-server:custom_base`              | `8e88e6506cca…`             | regular hardened                                     |
| `sgireddy/agent-server:custom_base-1.19.1`       | `8e88e6506cca…`             | (alias of regular)                                   |
| `sgireddy/agent-server:custom_base-slim`         | `844840c105c8…`             | no chromium/VNC/Mesa + no DinD + node 22.22 symlink  |
| `sgireddy/agent-server:custom_base-slim-1.19.1`  | `844840c105c8…`             | (alias of slim)                                      |
| `sgireddy/agent-server:custom_base-slim-0c-1.33.0` | `3eadbc3f6c8d…`           | 0-Critical, emSign-clean; **version-matched to app 1.10.0's bundled agent-server 1.33.0** (avoids ConversationInfo schema skew). NO Chromium — browser tool fails. |
| `sgireddy/agent-server:custom_base-browser-1.33.0` | *(pending first push)*    | **Keeps Chromium** (browser tool works); strips only VNC/noVNC/XFCE + DinD + toolchain. 1 Critical: libxml2 CVE-2026-6653 (unfixable DoS, a Chromium dep). version-matched to app 1.33.0. |
| `sgireddy/agent-canvas:custom_base-browser-1.54.0` | `9757893fbf5e…`           | **Latest canvas (1.54.0, agent-server 1.69.0).** Browser-capable + STRIP_BUILD_TOOLCHAIN (Option B). 1 Critical: libxml2 CVE-2026-6653 (unfixable browser floor). emSign-clean. multi-arch. |

Per-arch digests for `agent-canvas:custom_base-browser-1.54.0` (`9757893fbf5e…`):
- `linux/amd64` → `sha256:e479b14da411…`
- `linux/arm64` → `sha256:fa317a4858a1…`

Per-arch digests for `custom_base-slim-0c-1.33.0` (`3eadbc3f6c8d…`):
- `linux/amd64` → `sha256:74d1c41f7946…`
- `linux/arm64` → `sha256:14497f8cd0c4…`

Per-arch digests for the agent-server slim manifest list (`844840c105c8…`):
- `linux/amd64` → `sha256:0e85ee72836a…`
- `linux/arm64` → `sha256:d38788cfe77f…`

Per-arch digests for the openhands slim manifest list (`d3202281ddc4…`):
- amd64 + arm64 (same arch keys as agent-server, run
  `docker buildx imagetools inspect` for the current per-arch digests).

The openhands slim is built on top of `sgireddy/openhands:custom_base`
itself (which is already multi-arch on Hub), so the BASE_IMAGE for
the slim build is `docker.io/sgireddy/openhands:custom_base` — not the
local `openhands:latest` used for the regular `:custom_base`.

History of the slim digests (most recent first):

- agent-server slim
  - `844840c105c8…` — current. Built with `--provenance=false` so Scout
    can't follow the BASE_IMAGE provenance dep back to the upstream
    SBOM. This is what finally takes Scout to 0C.
  - `1ccb3dab9839…` — had STRIP_DIND + node fix in the layer content,
    but Scout still reported `grpc 1.78.0` because it was reading the
    BuildKit-generated SLSA provenance attestation, which lists
    `pkg:docker/ghcr.io/openhands/agent-server@1.19.1-python` as a
    dependency, and Scout followed that to the upstream SBOM (which
    DOES list grpc 1.78). Trivy was 0C on this digest because Trivy
    scans actual layers.
  - `b9dcaa5c2495…` — first slim with `STRIP_BROWSER_TOOLS=1` only.
    Trivy 0C, Scout 2C (grpc 1.78 from containerd, node 22.14 from
    `/opt/acp-node`).

- openhands slim
  - `d3202281ddc4…` — current, built with `--provenance=false`.
  - `7eaf2901c9c8…` — earlier, with provenance enabled.

## Scout vs Trivy DB drift

Scout sometimes ranks GHSA advisories Critical that NVD/OSV (Trivy's
sources) rank High. When the user reports a Critical that Trivy doesn't
see, the candidate is almost always one of:

- A `litellm` GHSA (LLM proxy → credential exposure / SSRF profile)
- An `lxml` CVE (XML parsing → XXE / RCE profile)
- A bundled npm pkg with a recent supply-chain advisory (undici, lodash,
  serialize-javascript, tar-fs, etc.)

### Known Scout false positive: `gh` reporting grpc 1.78.0

On `agent-server:custom_base-slim` (digest `844840c105c8…`), Scout
reports `pkg:golang/google.golang.org/grpc@1.78.0` Critical for
**CVE-2026-33186** (fixed in 1.79.3).

This is **wrong**. The only Go binary in the slim image is
`/usr/bin/gh` (GitHub CLI 2.92.0), and its actual Go BuildInfo says:

    dep    google.golang.org/grpc  v1.80.0 h1:Xr6m2WmWZL…

`v1.80.0` is past the fix (1.79.3), so the CVE does not apply. Trivy
reads the same BuildInfo correctly and reports 0 Critical. gh's
upstream `go.mod` and `go.sum` at v2.92.0 also confirm `v1.80.0` (no
1.78.0 anywhere in the source tree). gh embeds the grpc package's
`LICENSE` and `NOTICE.txt` as `embed.FS` data for its skill-install
feature, but the runtime dep is v1.80.0.

I haven't been able to reproduce the Scout report locally; presumably
Scout's Go scanner picks up the embedded LICENSE path
(`third-party/google.golang.org/grpc/`) and pairs it with a stale
version from its DB instead of reading the BuildInfo's `dep` line.

Workarounds for "0C in Scout" if absolutely required:
1. Wait for Scout to update its detector (recommended — there is no
   real CVE here, only a misreport).
2. `apt-get remove --purge gh` in the overlay. Loses GitHub CLI
   capability inside the agent — you can plumb the agent's GitHub
   work through the user's host gh, or use the GitHub API directly
   via `curl` + `$GITHUB_TOKEN`. This is a real product trade-off,
   not a security trade-off.
3. Replace gh with a self-built version that omits the third-party
   embed.FS. Maintenance burden.

Recommendation: keep gh and document the Scout report as a known false
positive. Trivy is authoritative for this CVE.

Cross-reference by asking the user to run from a GUI Terminal:

```
docker scout cves <image> --only-severity critical
```

…and paste the CVE/pkg/version. The fix path then forks:
- Python pkg → bump `PIP_UPGRADES_OPENHANDS` in `.env`
- npm pkg    → either npm overrides patch, strip the tool, or document.

## Conventions enforced

- Every change to `scripts/*.sh` must have an equivalent change in the
  matching `*.ps1` (behavioural equivalence, not line-for-line).
- Never commit upstream-from-source builds; only consume stable
  maintainer-published bases.
- Overlays must be idempotent: `docker build` twice in a row produces
  identical layers when nothing changed.
- The repo has `.env` and runtime artifacts gitignored. Never commit
  secrets, never commit reports/.

## How the user prefers to operate

- The agent identifies the issue and writes the fix; the user runs the
  build/push (because keychain unlock is in the user's Terminal.app).
- Multi-arch buildx commands should be one self-contained shell block
  the user can paste.
- After push, the agent re-scans **from the registry** (not local
  cache) to confirm the published artifacts are clean.
- Final commits are pushed to `main` after the registry verification
  passes; PRs only when explicitly requested.
