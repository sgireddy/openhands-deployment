#!/usr/bin/env bash
# pr_safety_scan.sh — pre-PR safety/security gate for this repo.
#
# Scans the changes that a PR would introduce (default: origin/main..HEAD) for
# secrets, PII, and personal/environment identifiers that must NOT be published.
#
# POLICY (repo-specific): the ONLY personal identifiers allowed in tracked files
# are the operator's public Docker namespace and GitHub handle. By default that
# is "sgireddy"; override with ALLOWED_HANDLE. Everything else personal — real
# emails, OS usernames, home paths, host names, tokens, keys — is a FAIL.
#
# Exit 0 = clean (safe to open PR). Exit 1 = findings (do NOT open PR).
#
# Usage:
#   scripts/pr_safety_scan.sh [BASE_REF] [HEAD_REF]
#   ALLOWED_HANDLE=myhandle scripts/pr_safety_scan.sh
#
set -u

BASE_REF="${1:-origin/main}"
HEAD_REF="${2:-HEAD}"
ALLOWED_HANDLE="${ALLOWED_HANDLE:-sgireddy}"

# Allowed, non-sensitive git identities (co-author trailer + GitHub noreply).
ALLOW_EMAIL='openhands@all-hands\.dev|users\.noreply\.github\.com|@example\.|@placeholder'

fail=0
hr() { printf '%s\n' "------------------------------------------------------------"; }
section() { hr; printf '### %s\n' "$1"; }

# Resolve the list of files the PR adds/modifies (tracked, text).
# Exclude this gate's OWN skill directory: it necessarily contains the
# forbidden-pattern examples and regexes (ghp_, usernames, BEGIN KEY, ...) as
# documentation/pattern-text, which would otherwise self-trigger. This is the
# only path allowed to hold such literals.
SELF_DIR='.agents/skills/pr-creation-rule/'
mapfile -t FILES < <(git diff --name-only "${BASE_REF}..${HEAD_REF}" 2>/dev/null \
  | grep -vF "$SELF_DIR")
if [ "${#FILES[@]}" -eq 0 ]; then
  echo "No changed files between ${BASE_REF} and ${HEAD_REF} — nothing to scan."
  exit 0
fi

echo "PR safety scan: ${BASE_REF}..${HEAD_REF}  (allowed handle: ${ALLOWED_HANDLE})"
printf 'Changed files (%d):\n' "${#FILES[@]}"
printf '  %s\n' "${FILES[@]}"

# Grep only the added lines of the diff (what the PR actually introduces).
added() { git diff "${BASE_REF}..${HEAD_REF}" -- "${FILES[@]}" | grep -nE '^\+' ; }

report() { # $1=label  $2=regex  $3=allowlist-regex(optional)
  local label="$1" re="$2" allow="${3:-}"
  local hits
  if [ -n "$allow" ]; then
    hits="$(added | grep -iE "$re" | grep -viE "$allow")"
  else
    hits="$(added | grep -iE "$re")"
  fi
  if [ -n "$hits" ]; then
    section "FAIL: $label"
    printf '%s\n' "$hits"
    fail=1
  fi
}

# 1) Secrets / tokens / keys (hard fail, no allowlist).
report "secrets / tokens / private keys" \
  'ghp_[a-z0-9]{20,}|github_pat_[a-z0-9_]{20,}|sk-[a-z0-9]{20,}|AKIA[0-9A-Z]{16}|xox[baprs]-[a-z0-9-]+|-----BEGIN (RSA|OPENSSH|EC|DSA|PGP) PRIVATE KEY-----|aws_secret_access_key|password\s*[:=]\s*[^$<{ ]'

# 2) Real email addresses (allow only the git-identity set).
report "email addresses" \
  '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}' \
  "$ALLOW_EMAIL"

# 3) OS usernames / real home paths.
#    Allowlist: the in-container runtime home (/home/enduser), the documented
#    placeholder (/Users/you), and the literal regex-pattern form used by scan
#    scripts (/Users/[ ... ]) — a '[' after /Users/ is a char class, not a path.
report "home paths / OS usernames" \
  '/Users/[a-z0-9._-]+|/home/[a-z0-9._-]+|[A-Za-z]:\\\\Users\\\\' \
  '/home/enduser|/Users/you|/Users/\['

# 4) Personal names/handles OTHER than the allowed Docker/GitHub handle.
#    (The allowed handle is expected only as `<handle>/<repo>` image refs or
#    github.com/<handle>/..., which we do NOT flag.)
report "personal handles beyond the allowed one" \
  '\breactivedev\b|\bshashi\b|\bgireddy\b' \
  "${ALLOWED_HANDLE}/"

# 5) IPs / non-local hostnames (localhost + docker gateway are fine).
report "IP addresses / private hosts" \
  '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' \
  '127\.0\.0\.1|0\.0\.0\.0|host\.docker\.internal'

hr
if [ "$fail" -eq 0 ]; then
  echo "PASS: no secrets or disallowed personal data in the PR diff."
  echo "Allowed identifiers present (expected): Docker/GitHub handle '${ALLOWED_HANDLE}'."
  exit 0
else
  echo "RESULT: FINDINGS ABOVE — do NOT open the PR until resolved."
  echo "If a finding is a false positive (e.g. a regex inside a scan script),"
  echo "confirm it is literal pattern text, not real data, before overriding."
  exit 1
fi
