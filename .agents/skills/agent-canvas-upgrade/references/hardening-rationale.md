# Agent Canvas Hardening — Rationale

Why each overlay step exists, so a failing self-guard or an unexpected scan
result can be diagnosed rather than blindly worked around.

## The libxml2 floor (accepted CRITICAL)

`libxml2 CVE-2026-6653` is a DoS with **no apt fix** in any Debian suite. It is
a mandatory **Chromium** dependency. A browser-capable Canvas image therefore
cannot reach a literal 0 without deleting the browser tool. The published
default keeps Chromium and accepts this single Critical. `STRIP_BROWSER_TOOLS=1`
purges chromium + the XFCE/GTK desktop + libxml2 for a true 0, at the cost of
the in-sandbox browser. This is the only Critical that is allowed to remain.

## emSign / eMudhra CA distrust (three independent trust stores)

The emSign (eMudhra) roots had compromised intermediates and are being
distrusted everywhere. They appear in THREE places; fixing one does not cover
the others, and the "safe" upstream versions still ship the non-G3 family:

1. **Debian OS trust store** — the overlay blacklists every `mozilla/emSign*`
   line (prefix `!`, case-insensitive) in `/etc/ca-certificates.conf` and runs
   `update-ca-certificates --fresh`. It self-fails if no emSign entry is found
   (upstream rename) or if any emSign link survives in `/etc/ssl/certs`.
2. **Python certifi** — `strip-emsign-certifi.py` removes the whole eMudhra
   family from the top-level `cacert.pem` AND pip's vendored copy. Pinning
   certifi alone is insufficient (2026.10.19 still ships G1/C1/ECC-C3).
3. **uv** — vendors a `webpki-root-certs` bundle compiled into the binary.
   `ENV UV_NATIVE_TLS=1` routes uv through the (already-cleaned) OS store
   instead. The overlay also asserts uv >= `UV_MIN_VERSION` as defense-in-depth.

If a scan or guard flags emSign after an upgrade: the new base likely renamed
the cert files or shipped a different certifi layout. Re-check the three stores
individually with the in-image commands in the playbook's Phase 4.

## Scan BY DIGEST, never by tag

Trivy caches results keyed by tag and will serve a STALE scan for a freshly
pushed tag (observed reporting dozens of phantom Criticals from a prior digest).
Always `trivy clean --all` then scan the explicit `@sha256:` digest. Verify any
surprising Trivy result against `dpkg-query -W` / on-disk versions before
believing it.

## `--provenance=false` on multi-arch push

BuildKit's default SLSA provenance attestation lists the BASE_IMAGE as a
`resolvedDependency`. Scout follows that pointer and indexes the base image's
SBOM as if those packages were still present — so cleanly purged Criticals get
re-reported. Trivy (which scans actual layers) is unaffected. Always pass
`--provenance=false` when the goal is a clean Scout result.

## Frozen Debian snapshot (why apt upgrade needs the live-mirror repoint)

Upstream bases pin apt to `snapshot.debian.org/archive/debian[-security]/<TS>/`
with `Check-Valid-Until: no`. `apt-get upgrade` then can NEVER pull fixes
published after that timestamp — Criticals show as "fixed-but-available" yet
stay installed. The overlay repoints the snapshot URIs to the LIVE
`deb.debian.org` + `security.debian.org` mirrors before upgrading (must run as
`USER root`; Canvas restores `USER openhands` at the end). This is what clears
the chromium CVEs on a new release.

## PIP_UPGRADES policy

Leave `PIP_UPGRADES_AGENT_CANVAS` empty only when the baseline scan shows 0
Python Criticals (the 1.45.0/1.63.1 base already shipped fixed litellm
1.108.16 / certifi 2026.11.20 / anyio 4.16.0 / Authlib 1.9.10 / pip 26.2.2). If
a new base regresses, add pins to the newest OSV-clean versions. Cross-check
every pin against OSV AND the PyPI-yanked list — never pin a malicious release
(e.g. litellm 1.107.0 / 1.82.7 / 1.82.8). Respect SDK version caps (a given SDK
constrains the litellm window; a pin outside it breaks install).

## Version-match the bundled agent-server (schema skew)

Canvas bundles its own agent-server; it is self-contained and does not spawn
separate sandbox containers, so there is no external version-match requirement
like the classic stack has. Still record the bundled version each upgrade — a
mismatch between what the app expects and what is installed would surface as a
`ConversationInfo` pydantic validation error at conversation start. Confirm the
bundled version in Phase 1 and re-confirm it in the Phase 8 smoke test.
