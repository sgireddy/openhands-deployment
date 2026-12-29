# OpenHands Stack Upgrade — Troubleshooting

Known failure modes from real upgrades in this repo, with the exact cause and
fix. Check these BEFORE deep-diving a new investigation.

## 1. Conversations fail to start after an upgrade — pydantic ValidationError

**Symptom:** HTTP 200 on conversation create, then "Error starting
conversation". App logs show a pydantic `ValidationError` /
`extra_forbidden` at
`live_status_app_conversation_service.py:_start_app_conversation ->
ConversationInfo.model_validate` (e.g. an unexpected field like
`agent.mcp_config.default.enabled`).

**Cause:** the sandbox `agent-server` is **NEWER** than the version the app
bundles. The newer sandbox returns `ConversationInfo` JSON with fields the
app's older model rejects.

**Fix:** pin the sandbox DOWN to the app's bundled version (Rule #1). Check:
```bash
docker exec <app-container> /app/.venv/bin/python -c \
  'import importlib.metadata as m; print(m.version("openhands-agent-server"))'
```
Set `AGENT_SERVER_IMAGE_TAG` to a `...-<that-version>` tag, restart.

## 2. Conversations fail to start — AssertionError, orphaned sandboxes

**Symptom:** the sandbox container launches, then the start aborts; logs show
`AssertionError` at `live_status_app_conversation_service.py` (around the
`assert sandbox_spec is not None`). Orphaned sandboxes accumulate.

**Cause:** `AGENT_SERVER_IMAGE_REPOSITORY` includes the `docker.io/` prefix.
The preset spec id is `docker.io/sgireddy/agent-server:<tag>`, but the stored id
is `container.image.tags[0]` which Docker strips to `sgireddy/agent-server:<tag>`,
so they never match.

**Fix:** set `AGENT_SERVER_IMAGE_REPOSITORY=sgireddy/agent-server` (NO
`docker.io/`). The app `IMAGE` var may keep the prefix; only this env is
prefix-sensitive. Restart; clean up orphaned `oh-agent-server-*` containers.

## 3. Trivy still reports Criticals that apt says are "already newest"

**Symptom:** e.g. `libbrotli1`, `libgnutls`, `perl`, `openssl` show CRITICAL
with Status=fixed, but `apt-get upgrade` inside the base says nothing to do.

**Cause:** the upstream base pins apt to a FROZEN `snapshot.debian.org/.../<TS>/`
with `Check-Valid-Until: no`. Security fixes published after that timestamp can
never be pulled, no matter how many rebuilds (even `--no-cache`).

**Fix:** the overlays repoint the snapshot URIs to the LIVE `deb.debian.org` +
`security.debian.org` mirrors before `apt-get upgrade` (ARG
`APT_SNAPSHOT_OVERRIDE=1`, default on; must run as `USER root` — the
agent-server base default user is non-root). Confirm the override step ran.

## 4. emSign / eMudhra roots survive (build-guard fails or TLS still trusts)

The compromised emSign CA family lives in THREE independent trust stores; each
needs its own fix:

- **OS store (`ca-certificates`)**: trixie still ships FOUR emSign roots. The
  overlay blacklists every `mozilla/emSign*` line (prefix `!`, case-insensitive)
  then `update-ca-certificates --fresh`. The build FAILS if any emSign link
  survives in `/etc/ssl/certs` — don't bypass it.
- **Python `certifi`**: pin `certifi` to a fixed version AND run
  `overlays/strip-emsign-certifi.py` on BOTH the top-level `certifi/cacert.pem`
  AND pip's vendored copy. A "safe" certifi version still ships the non-G3
  family — the strip is what makes it clean. Keep pip at a version whose
  vendored certifi is current (so Trivy reads consistent SBOM markers).
- **uv (agent-server only)**: uv vendors a `webpki-root-certs` bundle compiled
  INTO `/usr/bin/uv`. Do NOT pin uv via pip (that can't move the standalone
  musl binary, only shadows it with an older pip-packaged uv). Fix is
  `ENV UV_NATIVE_TLS=1` so uv uses the cleaned OS store. The overlay also
  asserts base uv `>= UV_MIN_VERSION`.

On older agent-server bases (1.33.x), `uv` lives in TWO paths
(`/usr/local/bin` AND `/usr/bin`) and `uvx` is a shim that reports uv's version
— replace `uvx` by CONTENT (`cmp`), not by `--version`, and remove stale
`uv-*.dist-info`. Pin uv to 0.13.5 (0.13.6's uvx re-introduces a vendored `zip`
CVE).

## 5. Trivy result looks stale / contradicts the image

**Symptom:** `trivy image <tag>` reports many Criticals that the freshly built
image shouldn't have.

**Cause:** Trivy caches results BY TAG and can serve an old digest's result.

**Fix:** `trivy clean --all`, then scan BY DIGEST (`@sha256:...`), not by tag.
Cross-check suspicious results with `dpkg-query -W` / on-disk versions inside
the image before believing them.

## 6. Scout reports Criticals Trivy does not

- **Provenance follow-through:** multi-arch `--push` WITHOUT
  `--provenance=false` makes BuildKit attach an SLSA attestation listing the
  BASE_IMAGE as a dependency; Scout indexes the base SBOM and reports CVEs you
  purged. Always push with `--provenance=false`.
- **Known false positive:** Scout may report `grpc 1.78.0` for `/usr/bin/gh`
  (GitHub CLI). gh's actual BuildInfo is grpc `v1.80.0` (past the fix); Trivy
  reads it correctly. Document as a known false positive, keep gh.
- **DB drift:** Scout sometimes ranks `litellm`/`lxml`/bundled-npm GHSAs
  Critical where OSV ranks High. Ask the user to run
  `docker scout cves <image> --only-severity critical` and fork the fix by
  package type (Python → `PIP_UPGRADES_*`; npm → overrides/strip/document).

## 7. linux-libc-dev Criticals won't clear

Kernel HEADERS only — not a running kernel; not runtime-exploitable in a
container. Fixable ones clear on the live-mirror apt upgrade; the rest are
accepted. For a literal Critical=0 agent-server, `STRIP_BUILD_TOOLCHAIN=1`
purges the toolchain (use `apt-get purge -y linux-libc-dev && apt-get
autoremove --purge -y` — purge the ROOT and let apt compute the cascade; an
explicit wildcard list trips `pkgProblemResolver`). Trade-off: no in-sandbox
native compilation; runtime `libstdc++6`/`libgcc-s1` are kept.

## 8. openhands OpenSSH Criticals

`CVE-2026-60002` (client-side UAF) has no Debian fix. The app uses git over
HTTPS, so ssh is unused. `STRIP_OPENSSH=1` purges all four openssh packages
(verified no cascade to git/libssl) for 0 Critical. Default OFF.

## 9. Model-profile drift (operational, not a build issue)

New conversations may spawn on an older LLM profile (observed:
`azure-anthropic-claude-opus-4-8`) instead of the intended `opus-5-5`, and can
"spiral" (huge context, empty-turn loops, the harness message "Your last
response did not include a function call or a message"). Not caused by the image
upgrade, but worth checking after a restart: confirm the active profile, and
consider setting `max_budget_per_run` on long tasks so a spiral stops cleanly.

## 10. Restart didn't pick up a new tag/digest

The launcher pins the app by `@sha256:` and the sandbox by tag. Re-running only
refreshes what those identifiers point to. To adopt a NEW tag/digest, edit the
launcher's `IMAGE=...@sha256:` and/or `AGENT_SERVER_IMAGE_TAG=` lines FIRST,
then restart. New conversations use the sandbox tag — that's the one to bump for
"new conversations on the latest agent-server" (keep it version-matched).
