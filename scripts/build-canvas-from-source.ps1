#requires -Version 7.0
# scripts/build-canvas-from-source.ps1 — PowerShell parity of
# scripts/build-canvas-from-source.sh.
#
# Build a hardened agent-canvas image FROM a customized agent-canvas SOURCE
# checkout, not from the stock published ghcr.io/openhands/agent-canvas base.
#
#   Stage 1 — build the custom-source canvas image from the fork's
#             docker/Dockerfile (frontend built from our modified TypeScript),
#             multi-arch, and PUSH it as an intermediate manifest list.
#   Stage 2 — run overlays/Dockerfile.agent-canvas with BASE_IMAGE pointed at
#             that intermediate (same CVE flow as 1.54.0), multi-arch, PUSH the
#             DISTINCT test tag.
#   Then    — Trivy re-scan BY DIGEST from the registry on BOTH arches.
#
# Usage:
#   ./scripts/build-canvas-from-source.ps1              # build+push both stages, then scan
#   ./scripts/build-canvas-from-source.ps1 -NoPush      # local --load, single-arch
#   ./scripts/build-canvas-from-source.ps1 -ScanOnly    # Trivy by digest only
#
# Config comes from .env (CANVAS_SRC_* keys). See .env.example.

[CmdletBinding()]
param(
    [switch]$NoPush,
    [switch]$ScanOnly
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib.ps1')

Load-Env -RepoRoot $RepoRoot
Test-Tools | Out-Null

function Require-Env([string]$Name) {
    $v = (Get-Item -LiteralPath ("Env:{0}" -f $Name) -ErrorAction SilentlyContinue).Value
    if ([string]::IsNullOrEmpty($v)) { Log-Err "set $Name in .env"; exit 1 }
    return $v
}

$SrcRepoUrl = Require-Env 'CANVAS_SRC_REPO_URL'
$SrcRef     = Require-Env 'CANVAS_SRC_REF'
$SrcOut     = Require-Env 'CANVAS_SRC_OUT'
$TestOut    = Require-Env 'CANVAS_TEST_OUT'

$Platforms = if ($env:CANVAS_TEST_PLATFORMS) { $env:CANVAS_TEST_PLATFORMS } else { 'linux/amd64,linux/arm64' }
$ExtraBuildArgs = if ($env:BUILD_ARGS_AGENT_CANVAS) { $env:BUILD_ARGS_AGENT_CANVAS } else { 'STRIP_BUILD_TOOLCHAIN=1' }
$PipUpgrades = $env:PIP_UPGRADES_AGENT_CANVAS

function Scan-ByDigest([string]$Ref) {
    $digest = (& docker buildx imagetools inspect $Ref --format '{{json .Manifest}}' 2>$null |
        python3 -c 'import sys,json;print(json.load(sys.stdin).get("digest",""))')
    if ($digest) { Log-Info "manifest-list digest: $digest" }
    foreach ($arch in @('amd64', 'arm64')) {
        Log-Hdr "Trivy CRITICAL (by digest) — linux/$arch"
        & trivy clean --all 2>$null | Out-Null
        # Warm the local by-digest copy, then scan the exact published layers
        # (never a stale tag cache — see AGENTS.md "Trivy cache gotcha").
        & trivy image --platform "linux/$arch" --pkg-types os,library `
            --severity CRITICAL --scanners vuln ($SrcOut -replace '@.*$','') 2>$null | Out-Null
        & trivy image --platform "linux/$arch" --pkg-types os,library `
            --severity CRITICAL --scanners vuln $Ref
    }
}

if ($ScanOnly) {
    Scan-ByDigest -Ref $TestOut
    exit 0
}

$Builder = if ($env:CANVAS_BUILDX_BUILDER) { $env:CANVAS_BUILDX_BUILDER } else { 'ohpush' }
& docker buildx inspect $Builder 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
    Log-Info "creating buildx builder: $Builder"
    & docker buildx create --name $Builder --driver docker-container --use | Out-Null
} else {
    & docker buildx use $Builder
}

$WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ("canvas-src-" + [System.Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $WorkDir | Out-Null
try {
    $Src = Join-Path $WorkDir 'src'
    Log-Hdr "Stage 1 — clone customized canvas source ($SrcRef)"
    & git clone --depth 1 --branch $SrcRef $SrcRepoUrl $Src

    function Read-Json([string]$Expr) {
        return (python3 -c "import json;print(json.load(open(r'$Src/config/defaults.json'))$Expr)")
    }
    $AgentServerVersion = Read-Json "['versions']['agentServer']"
    $AutomationVersion  = Read-Json "['versions']['automation']"
    $AgentServerImg     = Read-Json "['images']['agentServer']"
    $AgentServerImage   = "${AgentServerImg}:${AgentServerVersion}-python"
    $CanvasBasePath     = Read-Json "['paths']['canvasBasePath']"
    Log-Info "AGENT_SERVER_IMAGE = $AgentServerImage"
    Log-Info "AUTOMATION_VERSION = $AutomationVersion"

    if ($NoPush) {
        $Stage1Platforms = "linux/$((& docker version -f '{{.Server.Arch}}'))"
        $Stage1Output = '--load'
        Log-Warn "-NoPush: stage 1 single-arch --load as $SrcOut (local only)"
    } else {
        $Stage1Platforms = $Platforms
        $Stage1Output = '--output=type=image,push=true'
    }

    Log-Hdr "Stage 1 — build custom-source canvas -> $SrcOut ($Stage1Platforms)"
    & docker buildx build `
        --builder $Builder `
        --platform $Stage1Platforms `
        -f (Join-Path $Src 'docker/Dockerfile') `
        --build-arg "AGENT_SERVER_IMAGE=$AgentServerImage" `
        --build-arg "AGENT_SERVER_VERSION=$AgentServerVersion" `
        --build-arg "AUTOMATION_VERSION=$AutomationVersion" `
        --build-arg "VITE_BASE_PATH=$CanvasBasePath" `
        --provenance=false `
        -t $SrcOut `
        $Stage1Output `
        $Src
    if ($LASTEXITCODE -ne 0) { Log-Err 'stage 1 build failed'; exit 1 }

    if ($NoPush) {
        $Stage2Platforms = $Stage1Platforms
        $Stage2Output = '--load'
    } else {
        $Stage2Platforms = $Platforms
        $Stage2Output = '--output=type=image,push=true'
    }

    $ExtraArgs = @()
    foreach ($kv in ($ExtraBuildArgs -split '\s+' | Where-Object { $_ })) {
        $ExtraArgs += @('--build-arg', $kv)
    }
    if ($ExtraArgs.Count -gt 0) { Log-Info "extra build-args: $ExtraBuildArgs" }

    Log-Hdr "Stage 2 — harden overlay -> $TestOut ($Stage2Platforms)"
    & docker buildx build `
        --builder $Builder `
        --platform $Stage2Platforms `
        -f (Join-Path $RepoRoot 'overlays/Dockerfile.agent-canvas') `
        --build-arg "BASE_IMAGE=$SrcOut" `
        --build-arg "PIP_UPGRADES=$PipUpgrades" `
        @ExtraArgs `
        --provenance=false `
        --no-cache `
        -t $TestOut `
        $Stage2Output `
        $RepoRoot
    if ($LASTEXITCODE -ne 0) { Log-Err 'stage 2 build failed'; exit 1 }

    Log-Ok "built $TestOut"

    if (-not $NoPush) {
        Log-Hdr 'Re-scan BY DIGEST from the registry'
        Scan-ByDigest -Ref $TestOut
        Log-Hdr 'Published refs'
        & docker buildx imagetools inspect $TestOut
    } else {
        Log-Warn '-NoPush: skipping registry digest re-scan (image is local only)'
    }
}
finally {
    Remove-Item -Recurse -Force $WorkDir -ErrorAction SilentlyContinue
}
