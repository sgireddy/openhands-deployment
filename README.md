# openhands-deployment

A small, opinionated downstream deployment repo for [OpenHands](https://github.com/All-Hands-AI/OpenHands)
and the [agent-server](https://github.com/OpenHands/software-agent-sdk). It does
**not** contain any OpenHands source code — it pulls the published upstream
images, applies a thin **security hardening overlay** (OS package upgrades and
optional pinned Python upgrades), and tags the result locally for use.

> **Disclaimer.** This repository is an unofficial, third-party deployment
> wrapper. It is not affiliated with or endorsed by All-Hands AI. The
> upstream images it consumes are governed by their own licenses.

## Why

Upstream images can ship with known CVEs in their base OS packages or pinned
Python deps. Two common (and unsatisfying) responses:

1. Wait for upstream to cut a new release. Slow.
2. Fork the upstream Dockerfile. Endless merge conflicts.

This repo takes a third route: **never edit upstream**. We pull whatever
upstream publishes, layer security patches on top via two small `Dockerfile`s,
and verify the result with [Docker Scout](https://docs.docker.com/scout/).

```
upstream image  ──►  overlay (apt-get upgrade, optional pip pins)  ──►  hardened image
                                                                        │
                                                                        ▼
                                                          docker compose up -d
```

## What's in here

```
.
├── README.md
├── LICENSE                      # MIT
├── .env.example                 # template for runtime config
├── .gitignore                   # excludes .env, reports/, logs, .DS_Store, etc.
├── compose/
│   ├── docker-compose.yml       # classic stack: consumes the *hardened* images
│   └── docker-canvas.yml        # Agent Canvas all-in-one app (separate stack)
├── overlays/
│   ├── Dockerfile.openhands     # FROM ${BASE_IMAGE}; apt upgrade; optional pip
│   ├── Dockerfile.agent-server  # same shape, for sandbox runtime image
│   └── Dockerfile.agent-canvas  # same shape, for the all-in-one Canvas image
├── scripts/
│   ├── lib.sh / lib.ps1         # shared helpers (bash / PowerShell)
│   ├── build.sh / build.ps1     # scan → overlay → scan → policy gate
│   ├── verify.sh / verify.ps1   # scan-only mode + --check-pin
│   └── update.sh / update.ps1   # find newer SDK release, optionally rebuild
└── examples/
    └── run-openhands.sh / .ps1  # reference invocation that wires the
                                 # hardened openhands + agent-server images
                                 # together via AGENT_SERVER_IMAGE_REPOSITORY/TAG
                                 # (zsh on macOS/Linux, PowerShell on Windows)
```

The **bash** scripts (`*.sh`) and **PowerShell** scripts (`*.ps1`) are
behaviourally equivalent ports of one another; same flags, same exit
codes, same reports. Pick whichever your shell prefers.

### Image variants & security posture (recommended: slim)

The overlays can produce two shapes per image. **The `slim` variants are the
supported, recommended artifacts** — they carry far less attack surface:

| Variant | What it strips | Posture |
|---------|----------------|---------|
| **`custom_base-slim`** (recommended) | agent-server: Chromium/browser stack, docker-in-docker, VS Code build sandbox. openhands: OpenSSH (unfixable CVE-2026-60002), VS Code build artifacts. | Published, multi-arch, eMudhra-clean. agent-server = 1 accepted Critical (kernel-headers, non-exploitable); openhands = 0 Critical. |
| **`custom_base`** (regular) | nothing beyond apt/pip upgrades | **Deprecated** — larger surface (keeps DinD's privileged docker path, browser/Chromium CVEs). Use only if you specifically need those tools; don't make it your default. |

Hardening levers (all opt-in via build-args, see `.env.example`):
`STRIP_BROWSER_TOOLS`, `STRIP_DIND`, `STRIP_VSCODE_BUILD_ARTIFACTS`,
`STRIP_OPENSSH`, and `STRIP_BUILD_TOOLCHAIN`. The last one reaches a true
**Critical=0** agent-server by removing `linux-libc-dev` + the C/C++ toolchain,
but is **OFF by default** because an agent sandbox often compiles native code
at runtime — only enable it if your workloads never do.

Base images are **pinned by digest** in the overlays for reproducible,
tamper-evident builds; re-pin when you bump the base.

A true **Critical=0** agent-server is also published as
`custom_base-slim-0c` (toolchain stripped, no runtime native compilation).

### Signing & verification (cosign)

Signatures bind to **digests**, so consumers can verify the exact bytes they
run. `scripts/sign.sh` (and `scripts/sign.ps1`) sign/verify the published slim
digests. **You own the key** — the scripts never generate or commit a private
key; `cosign.key` is gitignored, only `cosign.pub` is committed.

```bash
# one-time: create YOUR key pair (choose a strong password when prompted)
cosign generate-key-pair            # -> cosign.key (PRIVATE, gitignored) + cosign.pub

# sign the published slim digests (uses DOCKER_CONFIG auth for the push)
export COSIGN_PASSWORD='…'          # or let cosign prompt
DOCKER_CONFIG=$HOME/.docker-ssh ./scripts/sign.sh sign

# anyone can then verify:
./scripts/sign.sh verify            # uses cosign.pub
# or directly:
cosign verify --key cosign.pub docker.io/sgireddy/agent-server:custom_base-slim
```

Keyless (OIDC/Fulcio) signing is also supported with `SIGN_MODE=keyless`, but
needs an interactive browser login and identity-based verification.

## Prerequisites

- Docker Desktop (or Docker Engine ≥ 24.x).
- A CVE scanner — at least one of:
  - **Docker Scout** (`docker scout version`) — preferred; gives base-image
    suggestions and richer reports. Requires a Docker Hub login.
  - **[Trivy](https://aquasecurity.github.io/trivy/)** (`trivy --version`)
    — works without any registry login, so it's the right choice for CI,
    cron jobs, or any non-interactive context where Scout's keychain-backed
    auth doesn't reach. `brew install trivy` on macOS, `winget install
    AquaSecurity.Trivy` on Windows, `apt-get install trivy` on Linux.
  - The scripts auto-detect: Scout if both are present, otherwise Trivy.
    Override with `SCANNER=trivy` (or `SCANNER=scout`) in `.env` or env.
- One of:
  - **macOS** — bash scripts work as-is.
  - **Linux** (incl. **WSL2 Ubuntu**) — bash scripts work as-is.
  - **Windows** — either run the bash scripts inside WSL2 (recommended,
    same code path as Linux) **or** run the native PowerShell scripts
    (`build.ps1`, `verify.ps1`, `update.ps1`) under PowerShell 7+.
- **Both upstream images already present in your local Docker cache.** This
  repo does not pull or build the upstream images — that is the operator's
  job. See "Obtaining the upstream images" below.

### Platform notes

**macOS.** Tested with Docker Desktop on Apple Silicon. No extra setup.

**Linux / WSL2 Ubuntu.** Install Docker Engine + the scout plugin (or use
Docker Desktop on WSL2). For WSL2, ensure Docker Desktop's WSL integration
is enabled for your distro (Settings → Resources → WSL integration), then
run the bash scripts from inside the WSL shell:
```bash
sudo apt-get update && sudo apt-get install -y curl python3
docker scout version       # verify
./scripts/build.sh
```

**Windows (native, no WSL).** Install
[PowerShell 7+](https://learn.microsoft.com/en-us/powershell/scripting/install/installing-powershell-on-windows)
and Docker Desktop for Windows. Allow script execution if you haven't
already (one-time, per-user):
```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```
Then from the repo root in PowerShell:
```powershell
.\scripts\build.ps1
.\scripts\verify.ps1 -CheckPin
.\scripts\update.ps1 -Apply
```

## Obtaining the upstream images

Before running `./scripts/build.sh`, make sure both of these come back with
something:

```bash
docker image inspect openhands:latest                              >/dev/null && echo openhands OK
docker image inspect ghcr.io/openhands/agent-server:1.19.0-python  >/dev/null && echo agent-server OK
```

If either is missing:

**`openhands:latest`** is built from the OpenHands source repository:

```bash
git clone https://github.com/All-Hands-AI/OpenHands.git
cd OpenHands
make build      # produces local image: openhands:latest
```

If your fleet publishes OpenHands to its own registry, you can override
`OPENHANDS_BASE_IMAGE`/`OPENHANDS_BASE_TAG` in `.env` and `docker pull`
that instead.

**`ghcr.io/openhands/agent-server:<version>-python`** is published publicly
on GHCR by the [software-agent-sdk](https://github.com/OpenHands/software-agent-sdk)
project. Each SDK GitHub release `vX.Y.Z` produces a corresponding image
tag `X.Y.Z-python`. No login required:

```bash
docker pull ghcr.io/openhands/agent-server:1.19.0-python
```

### Versioning policy

> **Track the latest stable SDK release.** Deviate only when justified —
> e.g., when a critical CVE in the latest stable forces you to hold or
> jump to a non-stable hotfix.

The default in `.env.example` is pinned (not floating) so that
`./scripts/build.sh` produces a deterministic `:custom_base`. The pin
should still be kept current; that's what `update.sh` and the drift
warnings exist for.

```bash
./scripts/verify.sh --check-pin    # exit 0 in sync, 1 drift, 3 offline
                                   # — fast, no Docker, suitable for cron
./scripts/update.sh                # informational: print current vs newest
./scripts/update.sh --apply        # bump AGENT_SERVER_BASE_TAG and rebuild
```

`build.sh` and `verify.sh` print a one-line drift banner at the top of
every run. It's never a build blocker, just visibility:

```
[ OK ] agent-server pin is on latest stable (1.19.0-python)
# or
[WARN] agent-server pin DRIFT: current=1.18.1-python  latest-stable=1.19.0-python
[WARN]   policy: track latest stable. Bump unless a known regression justifies holding.
[WARN]   to update: ./scripts/update.sh --apply
```

Discovery uses the `software-agent-sdk` [GitHub releases API](https://api.github.com/repos/OpenHands/software-agent-sdk/releases/latest)
as the authoritative source — that endpoint already excludes prereleases
and drafts, so we only ever propose stable bumps. The GHCR tags/list
endpoint isn't usable for this (~20k commit-SHA tags drown out semver).

### Automation (optional)

Goal: notice drift early without having to remember. The scripts'
`--check-pin` / `-CheckPin` mode is fast (no Docker, two HTTP calls) and
returns a clean exit code — exactly what schedulers want.

| Platform | Mechanism | Cost |
|---|---|---|
| macOS / Linux / WSL | user **cron** (or systemd-timer / launchd) | $0 |
| Windows native | **Task Scheduler** (PowerShell `Register-ScheduledTask`) | $0 |
| Any (cloud-side) | **GitHub Actions** scheduled workflow | $0 — Actions is **free with no minute cap on public repos** ([docs](https://docs.github.com/en/billing/managing-billing-for-your-products/managing-billing-for-github-actions/about-billing-for-github-actions)) |

#### macOS — `crontab` + `osascript` notification

```bash
# crontab -e
# Mondays at 09:00 local. cd is required because the script reads ./.env.
0 9 * * 1 cd "$HOME/projects/openhands-deployment" && \
  ./scripts/verify.sh --check-pin >> /tmp/oh-deploy-pin.log 2>&1 || \
  /usr/bin/osascript -e 'display notification "Run ./scripts/update.sh --apply" with title "OpenHands agent-server pin drift"'
```

Test the notification path immediately (without waiting for Monday):
```bash
cd ~/projects/openhands-deployment && ./scripts/verify.sh --check-pin; echo "exit=$?"
```

If you'd rather use **launchd** (better suited to laptops that may be
asleep at 09:00), drop a plist into `~/Library/LaunchAgents/`:

```xml
<!-- ~/Library/LaunchAgents/com.openhands.deployment.checkpin.plist -->
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>             <string>com.openhands.deployment.checkpin</string>
  <key>ProgramArguments</key>
    <array>
      <string>/bin/bash</string>
      <string>-c</string>
      <string>cd "$HOME/projects/openhands-deployment" &amp;&amp; ./scripts/verify.sh --check-pin || /usr/bin/osascript -e 'display notification "Run ./scripts/update.sh --apply" with title "OpenHands pin drift"'</string>
    </array>
  <key>StartCalendarInterval</key>
    <dict>
      <key>Weekday</key> <integer>1</integer>
      <key>Hour</key>    <integer>9</integer>
      <key>Minute</key>  <integer>0</integer>
    </dict>
  <key>RunAtLoad</key>         <false/>
  <key>StandardOutPath</key>   <string>/tmp/oh-deploy-pin.log</string>
  <key>StandardErrorPath</key> <string>/tmp/oh-deploy-pin.log</string>
</dict>
</plist>
```

Load it: `launchctl load ~/Library/LaunchAgents/com.openhands.deployment.checkpin.plist`.

#### Linux / WSL2 — `crontab` + `notify-send` (or just a log)

```bash
# crontab -e
0 9 * * 1 cd "$HOME/projects/openhands-deployment" && \
  ./scripts/verify.sh --check-pin >> /tmp/oh-deploy-pin.log 2>&1 || \
  notify-send "OpenHands pin drift" "Run ./scripts/update.sh --apply"
```

On WSL2, `notify-send` may not work without extra setup (libnotify isn't
wired to Windows toast by default). Two simpler options that just work:

- Append to a log file you `cat` when you log in (the `>> /tmp/oh-deploy-pin.log`
  above already does this).
- Pipe to `powershell.exe` from WSL to raise a Windows toast — see the
  Windows section below for the toast snippet, then call it as
  `powershell.exe -File ...` from cron.

If you use **systemd timers** instead of cron:

```ini
# ~/.config/systemd/user/oh-checkpin.service
[Service]
Type=oneshot
WorkingDirectory=%h/projects/openhands-deployment
ExecStart=%h/projects/openhands-deployment/scripts/verify.sh --check-pin

# ~/.config/systemd/user/oh-checkpin.timer
[Unit]
Description=Weekly OpenHands agent-server pin drift check
[Timer]
OnCalendar=Mon 09:00
Persistent=true
[Install]
WantedBy=timers.target
```

Enable: `systemctl --user enable --now oh-checkpin.timer`.

#### Windows — Task Scheduler via PowerShell

Run **once** in an elevated PowerShell to register a weekly task that
runs `verify.ps1 -CheckPin` and shows a Windows toast on drift:

```powershell
$repo = "$HOME\projects\openhands-deployment"   # adjust to your path

$cmd = @"
Set-Location '$repo'
& '$repo\scripts\verify.ps1' -CheckPin
if (`$LASTEXITCODE -eq 1) {
    # Drift -> toast notification
    [Windows.UI.Notifications.ToastNotificationManager,Windows.UI.Notifications,ContentType=WindowsRuntime] | Out-Null
    [Windows.Data.Xml.Dom.XmlDocument,Windows.Data.Xml.Dom.XmlDocument,ContentType=WindowsRuntime] | Out-Null
    `$xml = New-Object Windows.Data.Xml.Dom.XmlDocument
    `$xml.LoadXml('<toast><visual><binding template="ToastGeneric"><text>OpenHands pin drift</text><text>Run .\scripts\update.ps1 -Apply</text></binding></visual></toast>')
    `$toast = New-Object Windows.UI.Notifications.ToastNotification `$xml
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('OpenHands').Show(`$toast)
}
"@

$action  = New-ScheduledTaskAction `
    -Execute 'pwsh.exe' `
    -Argument "-NoProfile -Command `"$cmd`""
$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday -At 9am
Register-ScheduledTask -TaskName 'OpenHands-PinDrift' `
    -Action $action -Trigger $trigger -Description 'Weekly drift check'
```

Test it once without waiting for Monday:
```powershell
Start-ScheduledTask -TaskName 'OpenHands-PinDrift'
Get-ScheduledTaskInfo -TaskName 'OpenHands-PinDrift' | Select-Object LastRunTime, LastTaskResult
```

#### GitHub Actions (cloud-side, optional)

A weekly workflow that runs `verify.sh --check-pin` and opens a PR when
drift is detected. Not enabled by default; add as `.github/workflows/check-pin.yml`
when you want it. Free for this public repo.

## Quick start

```bash
git clone https://github.com/sgireddy/openhands-deployment.git
cd openhands-deployment

# 1. (optional) Override defaults — image tags, scan policy, etc.
#    Skip this if the defaults in .env.example are fine; build.sh works
#    without an .env file at all.
cp .env.example .env
$EDITOR .env

# 2. Build & verify the hardened images. Needs Docker + Scout only.
#    No LLM credentials, no GitHub auth, nothing else required —
#    but both upstream images must already be cached locally
#    (see "Obtaining the upstream images" above).
./scripts/build.sh

# 3. To actually run OpenHands, set runtime secrets in .env first
#    (LLM_API_KEY, LLM_MODEL, LLM_BASE_URL) — these are read at compose-up,
#    not at build-time.
docker compose -f compose/docker-compose.yml --env-file .env up -d
# → http://localhost:3000
```

`build.sh` exits non-zero if the post-overlay image still violates policy
(`POLICY_MAX_CRITICAL` from `.env`, default `0`). Reports for each run land
under `$HOME/openhands-deployment/reports/<UTC-timestamp>/` — see *Local
on-disk layout* below.

### Agent Canvas (all-in-one app)

The newer **Agent Canvas** app ships as one self-contained image (frontend +
automation + a bundled agent-server behind a single ingress on `:8000`). It is
deployed from its own compose file, `compose/docker-canvas.yml`, which is
independent of the classic `docker-compose.yml` above — bringing Canvas up does
**not** touch the classic `:3000`/`:3002` stacks.

```bash
# 1. Pull (or build) the hardened Canvas image.
docker pull sgireddy/agent-canvas:custom_base-browser-1.54.0
#   …or build locally: ./scripts/build.sh agent-canvas
#   (the canvas build defaults to STRIP_BUILD_TOOLCHAIN=1 → 1 Critical, the
#    unfixable libxml2 browser floor; clear BUILD_ARGS_AGENT_CANVAS to keep the
#    in-sandbox C toolchain and accept 3 Critical.)

# 2. Set the Canvas knobs in .env (at minimum a backend key):
#      LOCAL_BACKEND_API_KEY=$(openssl rand -hex 32)
#      CANVAS_HOST_PORT=3000        # target cutover port
#      CANVAS_BIND_ADDR=127.0.0.1   # localhost-only

# 3. Bring it up (ingress bound to 127.0.0.1 only):
docker compose -f compose/docker-canvas.yml --env-file .env up -d
# → http://127.0.0.1:${CANVAS_HOST_PORT}/canvas
```

The hardened image is **multi-arch (amd64+arm64)** and scans to **1 CRITICAL**
— the unfixable `libxml2 CVE-2026-6653` (a Chromium dependency, DoS-only), the
accepted floor for a browser-capable image. For a literal `Critical=0` image
without the in-sandbox browser tool, build with
`./scripts/build.sh agent-canvas` after setting `STRIP_BROWSER_TOOLS=1` (or
`docker build --build-arg STRIP_BROWSER_TOOLS=1 …`).

The LLM is configured **per-user through the Canvas Settings UI/API on first
run** (persisted in the `agent-canvas-state` volume), not via environment
variables. Point it at your existing litellm proxy
(`http://host.docker.internal:4000`) — the compose file already wires
`host.docker.internal`.

**Cutover to `:3000`** (while keeping the classic `:3002` alive for a day):
run Canvas on a spare `CANVAS_HOST_PORT` first and verify it; then stop the
classic `:3000` container (`docker stop openhands`) and re-up Canvas with
`CANVAS_HOST_PORT=3000`. Conversation history does not carry over — that is
expected for the migration.

### Alternate: launch without compose

For environments where you'd rather not use `docker compose` (e.g. you
want one-shot bring-up with explicit env vars and detached log tailing),
the `examples/` directory has reference scripts that issue a single
`docker run`:

```bash
# macOS / Linux (zsh)
export OH_SECRET_KEY=$(openssl rand -hex 32)
./examples/run-openhands.sh                            # default port 3000
./examples/run-openhands.sh 8080 'anthropic/claude-sonnet-4-5'
```

```powershell
# Windows (PowerShell 5.1+ or PowerShell 7+)
$env:OH_SECRET_KEY = (python -c "import secrets;print(secrets.token_hex(32))")
.\examples\run-openhands.ps1                           # default port 3000
.\examples\run-openhands.ps1 -Port 8080 -Model 'anthropic/claude-sonnet-4-5'
```

Both ports write runtime state to `$DEPLOY_HOME` (default
`$HOME/openhands-deployment` — same parent dir the compose flow uses for
`workspace/` and `reports/`), and detach a `docker logs -f` tailer that
appends to `<instance>.log` (the PowerShell port additionally splits
stderr into `<instance>.err.log` because `Start-Process` cannot redirect
both streams to the same file). The tailer's PID is recorded at
`<instance>.pid` so the next run of *that same instance* cleans it up
before launching a fresh one — without touching other running
instances.

#### Multiple simultaneous instances

Every per-instance bit of state — container name, data dir, log file,
pidfile — derives from `INSTANCE_NAME` (default: `openhands-<port>`).
That means two invocations on different ports stay fully isolated:

```bash
# Terminal A — Claude on port 3010
./examples/run-openhands.sh 3010 'anthropic/claude-sonnet-4-5'

# Terminal B — GPT-5 on port 3020 (no flags collide, no state collides)
./examples/run-openhands.sh 3020 'openai/gpt-5'
```

```powershell
# Terminal A — Claude on port 3010
.\examples\run-openhands.ps1 -Port 3010 -Model 'anthropic/claude-sonnet-4-5'

# Terminal B — GPT-5 on port 3020
.\examples\run-openhands.ps1 -Port 3020 -Model 'openai/gpt-5'
```

You'll end up with:

| Container       | UI                       | Data dir                                           | Log file                                   |
|-----------------|--------------------------|----------------------------------------------------|--------------------------------------------|
| `openhands-3010`| <http://localhost:3010>  | `$DEPLOY_HOME/openhands-3010/{state,workspace,.openhands}` | `$DEPLOY_HOME/openhands-3010.log`  |
| `openhands-3020`| <http://localhost:3020>  | `$DEPLOY_HOME/openhands-3020/{state,workspace,.openhands}` | `$DEPLOY_HOME/openhands-3020.log`  |

Each instance has its own conversation DB and settings store, so
they don't interfere. List them all at any time:

```bash
docker ps --filter name=openhands- --format 'table {{.Names}}\t{{.Ports}}\t{{.Status}}'
```

Stop one without affecting the other:

```bash
docker rm -f openhands-3010
kill "$(cat "$HOME/openhands-deployment/openhands-3010.pid")"
```

You can also override the name explicitly (handy when port numbers
aren't memorable):

```bash
INSTANCE_NAME=claude-prod ./examples/run-openhands.sh 3010 'anthropic/claude-sonnet-4-5'
```

```powershell
.\examples\run-openhands.ps1 -Port 3010 -InstanceName 'claude-prod' -Model 'anthropic/claude-sonnet-4-5'
```

> **Migration note**: earlier versions of these scripts hardcoded the
> container as `openhands` and the data dir as `$DEPLOY_HOME/data/`.
> If you have conversation history under that path and want to keep it,
> rename the directory once before the next run:
>
> ```bash
> mv "$HOME/openhands-deployment/data" "$HOME/openhands-deployment/openhands-3000"
> ```
>
> ```powershell
> Rename-Item "$HOME\openhands-deployment\data" "$HOME\openhands-deployment\openhands-3000"
> ```

## Local on-disk layout

By design, **nothing in this repo writes runtime state inside the cloned
working tree**. All script-generated artifacts and runtime data default to
a single parent under your home directory:

```
$HOME/openhands-deployment/
├── reports/<UTC-timestamp>/    # build.sh / verify.sh scout output
├── workspace/                  # WORKSPACE_BASE for compose (sandbox files)
├── <instance>/                 # examples/run-openhands.{sh,ps1} container state
│   ├── state/                  #   conversation DB + agent state
│   ├── workspace/              #   per-instance file workspace
│   └── .openhands/             #   settings, secrets, mcp config
├── <instance>.log              # examples/run-openhands.{sh,ps1} container stdout
├── <instance>.err.log          # examples/run-openhands.ps1 container stderr (Windows only)
└── <instance>.pid              # examples/run-openhands.{sh,ps1} log-tailer PID
```

…where `<instance>` defaults to `openhands-<port>` (e.g.
`openhands-3000`), so a typical single-instance install on port 3000
has `openhands-3000/`, `openhands-3000.log`, etc. Run two scripts on
different ports and you get two parallel sets — see *Multiple
simultaneous instances* above.

This is intentional defense-in-depth:

1. Defaults point outside the repo so accidents (like `git add -A` after a
   long session, or an IDE auto-staging files) cannot stage runtime data
   that may include API keys, session tokens, conversation prompts, or
   code the agent generated.
2. The repo's `.gitignore` is *also* configured to exclude `reports/`,
   `workspace/`, `data/`, `*.log`, etc. as a backstop — so even if you
   override a default back inside the tree (e.g. `WORKSPACE_BASE=./ws`),
   nothing leaks.

Override env vars (any subset):

| Variable | Default | Used by |
|---|---|---|
| `REPORTS_DIR` | `$HOME/openhands-deployment/reports` | `scripts/build.{sh,ps1}`, `scripts/verify.{sh,ps1}` |
| `WORKSPACE_BASE` | `$HOME/openhands-deployment/workspace` | `compose/docker-compose.yml` |
| `DEPLOY_HOME` | `$HOME/openhands-deployment` | `examples/run-openhands.{sh,ps1}` (groups all `<instance>/` data dirs, log files, and pidfiles under one parent). On the PowerShell port the same effect is also achievable via the `-DeployHome` parameter. |
| `INSTANCE_NAME` | `openhands-<port>` | `examples/run-openhands.{sh,ps1}` (scopes container name + every per-instance bit of state, so two parallel runs on different ports stay isolated). On the PowerShell port: `-InstanceName`. |

## Configuration

All knobs live in `.env`. Defaults are visible in `.env.example`.

| Variable | Default | Purpose |
|---|---|---|
| `OPENHANDS_BASE_IMAGE`        | `openhands`                                    | Local image name (built via `make build`). Override to point at your registry. |
| `OPENHANDS_BASE_TAG`          | `latest`                                       | Tag of the upstream OpenHands image |
| `AGENT_SERVER_BASE_IMAGE`     | `ghcr.io/openhands/agent-server`               | Upstream agent-server repo |
| `AGENT_SERVER_BASE_TAG`       | `1.19.0-python`                                | Upstream tag to pull |
| `OPENHANDS_OUT_IMAGE/TAG`     | `openhands:custom_base`                        | Locally-built hardened image |
| `AGENT_SERVER_OUT_IMAGE/TAG`  | `agent-server:custom_base`                     | Locally-built hardened image |
| `HOST_PORT`                   | `3000`                                         | Host port for the web UI |
| `WORKSPACE_BASE`              | `${HOME}/openhands-deployment/workspace`       | Mounted into the orchestrator and sandboxes. Always use an absolute path; see *Local on-disk layout*. |
| `POLICY_MAX_CRITICAL`         | `0`                                            | Max allowed CRITICAL CVEs after overlay |
| `POLICY_MAX_HIGH`             | *(unbounded)*                                  | Max allowed HIGH CVEs (empty = no limit) |
| `PIP_UPGRADES_OPENHANDS`      | *(empty)*                                      | Whitespace-separated pip specs to upgrade in the overlay |
| `PIP_UPGRADES_AGENT_SERVER`   | *(empty)*                                      | Same, for agent-server |
| `LLM_API_KEY`, `LLM_MODEL`, `LLM_BASE_URL` | *(empty)*                         | Read by the orchestrator at runtime |

## Common workflows

### Rebuild only one image
```bash
./scripts/build.sh openhands
./scripts/build.sh agent-server
```

### Scan only, no build
```bash
./scripts/verify.sh                     # the hardened images
./scripts/verify.sh --upstream          # the raw upstream images
```

### Upgrade specific Python packages in the overlay
Set in `.env`:
```bash
PIP_UPGRADES_AGENT_SERVER="urllib3==2.5.0 cryptography==45.0.0"
```
Then `./scripts/build.sh agent-server`.

### Bump to newer upstream tags
```bash
./scripts/update.sh                     # list newer tags (read-only)
./scripts/update.sh --apply             # bump .env and rebuild
```

### Slim variants — strip unused embedded stacks

Both upstream images bundle large optional stacks that scanners count
against the CVE budget but that many deployments never exercise. Each
overlay exposes an opt-in build-arg that purges the unused stack at
overlay-build time, getting the result to **0 Critical CVEs across both
Trivy and Scout, on `linux/amd64` and `linux/arm64`**.

#### `agent-server:custom_base-slim` — strip embedded browser/VNC + docker-in-docker

The upstream `agent-server` image bundles two large optional stacks the
agent doesn't always need:

1. **A full graphical desktop** — chromium, a Mesa GL driver chain, ~30
   X11 / freedesktop libs, TigerVNC, novnc, and the system Debian Node 20
   — so the agent's "browser" tool can drive a real headless Chromium and
   a human operator can VNC-attach to watch desktop sessions. Source of
   every chromium / Mesa / TigerVNC / novnc-undici CVE.

2. **Docker-in-docker** — `containerd.io`, `docker-ce`, `docker-ce-cli`,
   `docker-buildx-plugin`, `docker-compose-plugin`, `runc`, plus the
   `dockerd` daemon and `rootlesskit`/`tini` lifecycle plumbing — so the
   agent can `docker build` and `docker run` inside its sandbox during a
   conversation. Source of every `containerd` / `dockerd` / `ctr` Go-binary
   CVE. As of this writing, `containerd.io 2.2.3` (the latest version
   Docker has published in their Debian apt feed) statically links
   `google.golang.org/grpc 1.78.0`, which Scout grades **CRITICAL** as
   `CVE-2026-33186` (CVSS 9.1) — and there is no `2.2.4` to upgrade to,
   so apt cannot fix it. Stripping the stack is the only path to 0C.

The slim variant also replaces a stale Node 22.14.0 binary at
`/opt/acp-node/bin/node` (used by the bundled gemini-cli / claude-agent-acp
/ codex-acp third-party Agent-Client-Protocol tools) with a symlink to
the already-shipped fixed `/usr/local/bin/node` v22.22.x — clears
**CVE-2025-55130 (CRITICAL)** without dragging in a fresh tarball.

If your conversations never use the browser tool, never `docker build`
inside the agent sandbox, and the agent only edits code and runs shells,
build the slim variant with both strips on:

```bash
docker buildx build \
    --file overlays/Dockerfile.agent-server \
    --platform linux/amd64,linux/arm64 \
    --build-arg BASE_IMAGE=ghcr.io/openhands/agent-server:1.64.0-python \
    --build-arg PIP_UPGRADES="pip==26.3 certifi==2026.11.20 anyio==4.16.0 litellm==1.108.16" \
    --build-arg STRIP_BROWSER_TOOLS=1 \
    --build-arg STRIP_DIND=1 \
    --provenance=false \
    --tag <your-registry>/agent-server:custom_base-slim \
    --tag <your-registry>/agent-server:custom_base-slim-1.64.0 \
    --push .
```

The two strip flags are independent — turning on only one is supported
if you need just half of the trade-off.

The `PIP_UPGRADES` above clears the fixable Critical Python CVEs
(`certifi`/`uv` emSign CA distrust, `anyio` TLS spoofing). Two further
default-on steps run without any flag: the emSign system-root blacklist
and the bundled-npm fix (updates `npm`→12.2.1, `@google/gemini-cli`→0.39.1,
`proxy-addr`→2.0.8). Opt out with `--build-arg KEEP_EMSIGN_ROOT=1` and
`--build-arg KEEP_BUNDLED_NPM=1` respectively.

> **Why `--provenance=false`?** Without that flag, BuildKit attaches an
> in-toto SLSA provenance attestation that lists the BASE_IMAGE as a
> `resolvedDependency`. Docker Scout follows that pointer and indexes the
> base image's SBOM **as if those packages were still present in our
> image**. So even after `STRIP_DIND=1` physically deletes
> `/usr/bin/containerd` (etc.), Scout would still report
> `google.golang.org/grpc 1.78.0` as Critical because the upstream
> `agent-server` image's SBOM lists containerd. Disabling the provenance
> attestation forces Scout to fall back to scanning the actual filesystem
> layers, which is what we want here. (Trivy is unaffected — it always
> scans layers directly.)

**What stops working in the slim image**

- The agent's **browser tool** (any task that fetches/renders/screenshots
  a web page through Chromium). Plain HTTP via `curl` / Python `requests`
  still works — fine for JSON APIs and static HTML, useless for SPAs.
- **VNC desktop attach** (you can no longer point a viewer at the sandbox).
- **Docker-in-docker**. The agent can no longer `docker build`,
  `docker run`, `docker compose up`, etc. *from inside* the sandbox. The
  host's Docker (which is what runs the agent in the first place) is
  unaffected — this is purely about whether the agent itself can drive a
  nested Docker engine. Most deployments don't need that.
- **System `node`**. The bundled Node 22 at `/usr/local/bin/node` (which
  `openvscode-server` actually uses) is untouched, so the embedded editor
  keeps working. Custom user code that expected `/usr/bin/node` to exist
  needs to switch to `/usr/local/bin/node`.

To rebuild without one of the strips later, omit that specific build-arg
or pass it empty (`--build-arg STRIP_BROWSER_TOOLS=`,
`--build-arg STRIP_DIND=`).

#### `agent-server:custom_base-browser` — KEEP Chromium, strip only the VNC desktop

If your conversations **do** need the agent's browser tool, do **not** use
`STRIP_BROWSER_TOOLS=1` — that removes Chromium, and new conversations then
fail at startup with *"Chromium is required for browser operations but is not
installed."* Instead use `STRIP_VNC_DESKTOP=1`, which keeps Chromium (and the
libraries it links) but removes the genuinely-unused human-facing graphical
stack: the TigerVNC server, the noVNC web client, and the full XFCE desktop.

```bash
docker buildx build \
    --file overlays/Dockerfile.agent-server \
    --platform linux/amd64,linux/arm64 \
    --build-arg BASE_IMAGE=ghcr.io/openhands/agent-server:1.33.0-python@sha256:9b96c86134d74cf9ad4846ab288af7ebcbb4423559c38e314ff922761d1c1e4d \
    --build-arg PIP_UPGRADES="pip==26.2.2 certifi==2026.10.19 anyio==4.14.2 litellm==1.93.2" \
    --build-arg STRIP_VNC_DESKTOP=1 \
    --build-arg STRIP_DIND=1 \
    --build-arg STRIP_BUILD_TOOLCHAIN=1 \
    --provenance=false \
    --tag <your-registry>/agent-server:custom_base-browser \
    --tag <your-registry>/agent-server:custom_base-browser-1.33.0 \
    --push .
```

`STRIP_VNC_DESKTOP=1` clears two of the three Criticals that the full browser
strip removes — `CVE-2026-34352` (tigervnc) and `CVE-2026-1525` (node-undici,
via noVNC) — because neither the VNC server nor noVNC is used by the agent's
headless Chromium. A build-time guard fails the build if Chromium is removed by
accident, and `STRIP_VNC_DESKTOP` is ignored if `STRIP_BROWSER_TOOLS=1` is also
set (Chromium is already gone).

**CVE cost of keeping Chromium:** this image is **not** Critical=0. Trivy
reports exactly one Critical — `libxml2 CVE-2026-6653`, an **unfixable**
(no upstream fix) denial-of-service via crafted XML. `libxml2` is a mandatory
Chromium dependency, so the only way to reach Critical=0 is to drop Chromium
entirely (the slim variant). This single unfixable DoS is the floor for any
Chromium-capable image.

#### `openhands:custom_base-slim` — strip VS Code extension build sandbox + bump litellm/lxml

The upstream `openhands` web image ships the source tree of the
"OpenHands Integration" VS Code extension under
`/app/openhands/integrations/vscode/`, including:

- `node_modules/` — ~219 MB of npm devDependencies + transitive deps
  used to compile the extension (minimatch, undici, flatted, glob, jws,
  lodash, picomatch, serialize-javascript, tar-fs, underscore, …).
- `out/extension.js{,.map}` — the compiled output of those sources.
- `openhands-vscode-0.0.1.vsix` — the actual deliverable users install
  in their own VS Code.

The web container is a Python ASGI app and never executes any of that
JavaScript at runtime — only the `.vsix` is shipped to end users. The
build sandbox is the source of every fixable npm HIGH that Trivy reports
on this image, and Scout grades at least one of those advisories
(typically the `litellm` GHSA, sometimes `lxml`) as Critical.

The slim variant removes the build sandbox and pins fresher versions of
two security-sensitive Python libraries:

```bash
docker buildx build \
    --file overlays/Dockerfile.openhands \
    --platform linux/amd64,linux/arm64 \
    --build-arg BASE_IMAGE=docker.io/sgireddy/openhands:custom_base \
    --build-arg PIP_UPGRADES="pip==26.3 certifi==2026.11.20 anyio==4.16.0 litellm==1.108.16 pillow==13.0.0 GitPython==3.2.1 PyJWT==2.15.1 jupyter_server==2.21.1 lxml==6.1.3 Authlib==1.9.10" \
    --build-arg STRIP_VSCODE_BUILD_ARTIFACTS=1 \
    --build-arg STRIP_OPENSSH=1 \
    --provenance=false \
    --tag <your-registry>/openhands:custom_base-slim \
    --push .
```

The `PIP_UPGRADES` list clears the fixable Critical/High Python CVEs
(`certifi` emSign distrust, `anyio` TLS spoofing, `litellm`, `pillow`,
`GitPython`, `PyJWT`, `jupyter_server`, and `Authlib` — the latter carries
the CRITICAL `CVE-2026-96760` signature-verification bypass, fixed in
1.9.1+), refreshed to the latest safe versions in the 2026-11-24 review.
`pillow` 12→13 is a major bump — review if you depend on its API. The
emSign system-root blacklist also runs by default here
(`--build-arg KEEP_EMSIGN_ROOT=1` to opt out).

`STRIP_OPENSSH=1` purges OpenSSH, which carries the unfixable
`CVE-2026-60002` (a client-side use-after-free in `ssh` when a server
swaps its host key during rekey; no Debian fix in any suite). The app
runs no sshd and clones over HTTPS+token, so this is safe here and is
what takes the openhands slim image to **0 Critical**. Omit the flag if
you clone via `git+ssh` from inside the container. `agent-server` does
not ship OpenSSH, so it needs no equivalent flag.

> **litellm pin — important.** `litellm==1.108.16` is deliberate, not just
> "latest". `1.107.0` is a **malicious** release (OSV `MAL-2026-2144`,
> now yanked from PyPI) — never use it. `1.108.16` is the newest release
> inside the `openhands-sdk` v1.64.0 window `>=1.108.3,<1.109` (1.106+
> needs MCP 2.x; 1.109 changes cost accounting), has no known OSV
> advisories, and is well past the `CVE-2026-84377` fix (1.93.2).
> See the litellm block in `.env.example` for the full rationale.

(Replace `BASE_IMAGE` with whichever upstream openhands image you build
your regular `:custom_base` from — e.g. a locally-built `openhands:latest`,
`ghcr.io/all-hands-ai/openhands:<tag>`, or your fleet's own published
tag. Stacking on top of `:custom_base` like the example above is the
fastest path because it skips re-applying the apt upgrade layer.)

`--provenance=false` is important: see the explanation under the
`agent-server:custom_base-slim` section above.

**What stops working in the slim image**

- Re-building the bundled VS Code extension from inside the container
  (you'd need to `npm install` first). The shipped `.vsix` is untouched,
  so end-users keep installing it in their editor exactly as before.
- Nothing else. The web app, frontend bundle, agent orchestration code,
  Jupyter integration, and Python CLI are all unaffected.

To rebuild without the strip later, omit the build-arg or pass an empty
value (`--build-arg STRIP_VSCODE_BUILD_ARTIFACTS=`).

#### Switching to the slim variants

Set the corresponding `*_OUT_TAG` in your `.env` and `docker compose pull
&& up -d`:

```env
OPENHANDS_OUT_TAG=custom_base-slim
AGENT_SERVER_OUT_TAG=custom_base-slim
```

Verify any published tag with Trivy:

```bash
for img in <your-registry>/openhands:custom_base-slim \
           <your-registry>/agent-server:custom_base-slim; do
    for arch in amd64 arm64; do
        echo "=== $img linux/$arch ==="
        trivy image --severity CRITICAL --scanners vuln \
              --pkg-types library,os \
              --platform "linux/$arch" "$img" 2>/dev/null | tail -5
    done
done
# Expected: Total: 0 (CRITICAL: 0) for every combination.
```


### Check what changed between baseline and hardened
```bash
REPORTS="${REPORTS_DIR:-$HOME/openhands-deployment/reports}"
ls "$REPORTS"                           # latest run is at the bottom
LATEST="$(ls "$REPORTS" | tail -1)"
diff -u "$REPORTS/$LATEST/openhands-01-baseline-quickview.txt" \
        "$REPORTS/$LATEST/openhands-02-post-overlay-quickview.txt"
```

## Security notes

- **Defaults write outside the repo.** All script-generated artifacts and
  runtime data land under `$HOME/openhands-deployment/` by default — see
  *Local on-disk layout*. The repo's `.gitignore` is a *second* line of
  defence in case an operator overrides defaults back inside the tree.
- `.env` is gitignored. Never commit secrets.
- The overlays themselves contain no credentials and produce no auth state.
- Use SSH (`git@github.com:...`) or `credential.helper=osxkeychain` for the
  `origin` remote — never put a token in the URL.
- If you ever need to inspect the runtime state directory, remember the
  log file (`$DEPLOY_HOME/openhands.log`) can contain prompt/response
  payloads when `LOG_LEVEL=DEBUG` is set, which may incidentally include
  secrets. Treat it as sensitive even though it lives outside the repo.

## Limitations

- An overlay can only fix CVEs whose patches are available in **package
  metadata** (apt or pip). If a CVE lives in an old binary not managed by
  apt/pip (e.g. a bundled chromium), the overlay cannot patch it; bumping
  the upstream tag is the only fix. Use `update.sh` to discover those bumps.
- Image size grows by one layer per overlay. Periodically re-baseline by
  bumping to a newer upstream tag — the `update.sh` script automates this.
- Scout's auto-detected base image may not exactly match the upstream tag
  (it picks the closest published digest). For deterministic provenance,
  build upstream with `--provenance=mode=max`.

## Contributing

PRs welcome. Keep the overlays minimal — anything that requires source-level
changes belongs in the upstream OpenHands or software-agent-sdk repo.

## License

MIT — see [LICENSE](LICENSE).
