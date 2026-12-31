---
name: pr-creation-rule
description: This skill should be used BEFORE opening any pull request (or pushing a branch intended for a PR) in this repo, or when the user asks to "open a PR", "create a pull request", "check the branch is safe to publish", "scan for personal data before the PR", or "make sure no sensitive info leaks". It enforces the repo's publish-safety gate — the only personal identifiers allowed in tracked files are the operator's public Docker namespace and GitHub handle; everything else (emails, usernames, home paths, hosts, tokens, keys) must be absent — and then opens the PR only after the gate passes.
---

# PR Creation Rule (publish-safety gate)

Both repos in this project are **public**. Every PR therefore ships to the open
internet. This skill is the mandatory gate that runs **before** a PR is opened,
so no secret or personal/environment detail leaks.

## The rule (what is allowed vs. forbidden)

**Allowed** personal identifiers in tracked files:
- The operator's public **Docker namespace** and **GitHub handle** (default
  `sgireddy`), appearing as image refs (`sgireddy/<repo>`) or
  `github.com/sgireddy/...`.
- Git-identity trailers only: `openhands@all-hands.dev` and
  `*.users.noreply.github.com` co-author lines.

**Forbidden** (any occurrence is a FAIL — do NOT open the PR):
- Secrets/tokens/keys: `ghp_…`, `github_pat_…`, `sk-…`, AWS keys, Slack tokens,
  `-----BEGIN … PRIVATE KEY-----`, hardcoded `password=…`.
- Real **email addresses** (other than the allowed git-identity set).
- **OS usernames** / real **home paths** (`/Users/<name>`, `/home/<name>`,
  `C:\Users\…`) — except the in-container runtime `/home/enduser`.
- Any **personal name/handle** other than the allowed one (e.g. `reactivedev`,
  `shashi`).
- **IP addresses** / private hostnames (localhost + `host.docker.internal` ok).

Ops conventions that are NOT secrets and are fine to keep: the `ssh mac` host
alias, `DOCKER_CONFIG=$HOME/.docker-ssh`, and generic `~/projects/<repo>` clone
paths (no username, no token, no token-file path). Never commit a concrete
token-file path (e.g. a `.github_token` location) — that is a FAIL.

## Procedure (run every time, in order)

1. **Identify the PR diff.** Determine the base and head
   (`BASE_REF=origin/<target>`, usually `origin/main`; `HEAD_REF=HEAD`).
   Make sure the branch is committed and pushed, so the diff reflects the PR.

2. **Run the gate.** From the repo root:
   ```bash
   .agents/skills/pr-creation-rule/scripts/pr_safety_scan.sh [BASE_REF] [HEAD_REF]
   # override the allowed handle if different:
   ALLOWED_HANDLE=<handle> .agents/skills/pr-creation-rule/scripts/pr_safety_scan.sh
   ```
   The script scans only the **added lines** of the committed
   `BASE_REF..HEAD_REF` diff (what the PR actually introduces). Exit 0 = clean;
   exit 1 = findings.

3. **If it FAILS:** fix the findings (scrub the file, or if the value already
   reached a public commit, do a history rewrite + force-push — see the
   OpenHands-deployment convention of scrubbing + `--force-with-lease`). Re-run
   until exit 0. The ONLY acceptable "override" is a confirmed false positive
   where the match is literal regex-pattern text inside a scan script, not real
   data — verify by eye before proceeding.

4. **Confirm scope + hygiene.** Eyeball `git diff --stat BASE..HEAD`: only the
   intended files, no stray runtime artifacts, no `.env`, and runtime dirs stay
   gitignored (`git check-ignore .env reports canvas-data`).

5. **Open the PR only after the gate passes.** Use the platform PR tool /
   `create_pr`. Keep ONE PR per issue. Include the AI-disclosure note in the PR
   body (an AI agent opened it on behalf of the operator). Do not push to `main`
   directly.

## When to run

- Before EVERY `create_pr` / "open a pull request" request.
- Before pushing any branch the user says is "for a PR".
- Any time the user asks to verify a branch is safe to publish.

If the user asks you to open a PR and you have NOT run the gate in this session
for the current head commit, run it first — do not skip it.

## Script

- `scripts/pr_safety_scan.sh [BASE_REF] [HEAD_REF]` — the gate. Env
  `ALLOWED_HANDLE` (default `sgireddy`) sets the permitted Docker/GitHub handle.
  Exit 0 = safe to PR; exit 1 = findings printed with file+line. Self-contained
  (plain `git` + `grep`); runs locally, no network. Validated to pass on clean
  branches and to catch planted secrets/emails/paths/handles/IPs.

## Self-exclusion caveat

The gate skips its OWN directory (`.agents/skills/pr-creation-rule/`) because
that is the one place forbidden-pattern literals legitimately live (the regexes
and the documented examples like `ghp_…`, `reactivedev`). Consequence: do NOT
place any real secret or personal data under this skill directory — it is the
single trusted path the scanner will not inspect. Review changes to this skill
by eye.

## Parity note

This gate is a `.sh` script. If a PowerShell-first environment needs it, add an
equivalent `scripts/pr_safety_scan.ps1` with the same categories and exit codes,
per the repo's sh/ps1 parity convention.
