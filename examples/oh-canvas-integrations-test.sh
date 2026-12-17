#!/bin/zsh

# Launch the CUSTOMIZED (Integrations + Connect-Repo for the LOCAL backend)
# hardened Agent Canvas test image, SIDE BY SIDE with the production launcher.
#
# This is a copy of examples/oh-canvas.sh that pins the DISTINCT test tag built
# by scripts/build-canvas-from-source.sh. It runs its OWN container
# ("agent-canvas-integrations-test") on its OWN port (default 8005) so it never
# collides with the production "agent-canvas" container from oh-canvas.sh.
#
# It reuses your EXISTING state volume (settings/secrets/conversations/LLM
# config) by default, so you don't have to reconfigure the LLM. Point it at a
# fresh dir instead by setting DATA_DIR if you want an isolated trial.
#
# Usage:
#   ./oh-canvas-integrations-test.sh            # localhost:8005
#   ./oh-canvas-integrations-test.sh 8006       # localhost:8006
#
# After scripts/build-canvas-from-source.sh pushes the test tag and prints the
# manifest-list digest, pin it here for a tamper-evident run:
#   CANVAS_TEST_DIGEST=sha256:<manifest-list-digest> ./oh-canvas-integrations-test.sh

# Configuration
PORT=${1:-8005}
BIND_ADDR=${BIND_ADDR:-127.0.0.1}
CONTAINER_NAME="agent-canvas-integrations-test"

# --- Customized, hardened test image ----------------------------------------
# Built by scripts/build-canvas-from-source.sh (stage 1: build Canvas FROM the
# sgireddy/OpenHands customization-release_1.54.0 source; stage 2: the SAME
# overlays/Dockerfile.agent-canvas hardening). Registry Trivy re-scan BY DIGEST
# must show the accepted floor only (libxml2 CVE-2026-6653). Pin by digest once
# known via CANVAS_TEST_DIGEST.
TEST_TAG="docker.io/sgireddy/agent-canvas:custom_base-browser-1.54.0-integrations-test"
if [[ -n "$CANVAS_TEST_DIGEST" ]]; then
  IMAGE="${TEST_TAG%:*}@${CANVAS_TEST_DIGEST}"
else
  IMAGE="$TEST_TAG"
fi

SCRIPT_DIR="${0:a:h}"
# Reuse the production state volume by default so the LLM config carries over.
DATA_DIR=${DATA_DIR:-"$SCRIPT_DIR/canvas-data"}
LOG_FILE="$SCRIPT_DIR/agent-canvas-integrations-test.log"
KEY_FILE="$DATA_DIR/.backend_api_key"

mkdir -p "$DATA_DIR"/{state,projects}

# Reuse the existing backend API key if present; else generate one.
if [[ ! -s "$KEY_FILE" ]]; then
  openssl rand -hex 32 > "$KEY_FILE"
  chmod 600 "$KEY_FILE"
fi
LOCAL_BACKEND_API_KEY=$(<"$KEY_FILE")

# Replace only our OWN test container; never touch the production stacks.
docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1
pkill -f "docker logs -f $CONTAINER_NAME" >/dev/null 2>&1

echo "Pulling customized Agent Canvas test image..."
docker pull "$IMAGE" >/dev/null 2>&1

CONTAINER_ID=$(docker run -d --restart unless-stopped --name "$CONTAINER_NAME" \
  -p "${BIND_ADDR}:${PORT}:8000" \
  --shm-size=2g \
  --add-host "host.docker.internal:host-gateway" \
  -v "$DATA_DIR/state:/home/openhands/.openhands" \
  -v "$DATA_DIR/projects:/projects" \
  -e "LOCAL_BACKEND_API_KEY=$LOCAL_BACKEND_API_KEY" \
  -e "OH_ENABLE_BROWSER=true" \
  -e "OH_ENABLE_VSCODE=true" \
  -e "CHROMIUM_FLAGS=--no-sandbox --disable-dev-shm-usage --disable-gpu" \
  "$IMAGE" 2>&1)

if [[ $? -eq 0 ]]; then
    { docker logs -f "$CONTAINER_NAME" >> "$LOG_FILE" 2>&1 } &!
    print -P "%F{green}Agent Canvas (integrations-test) backgrounded.%f"
    print "UI:  http://${BIND_ADDR}:${PORT}/canvas"
    print "Key: $KEY_FILE (backend API key; keep it)"
    print "LLM: reuses the state volume; configure in Settings if this is a fresh DATA_DIR"
else
    print -P "%F{red}Failed: $CONTAINER_ID%f"
fi
