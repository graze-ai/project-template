#!/usr/bin/env bash
# PreToolUse guard (Bash matcher): deny git commit/push/merge invocations that
# skip hooks. Hooks and tests are the review gate — a failure gets fixed, not
# bypassed. Applies user-wide so no agent in any repo can slip past it.
set -euo pipefail

cmd=$(jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
[ -z "$cmd" ] && exit 0

# Strip quoted strings so a commit MESSAGE mentioning --no-verify can't
# false-positive; the flags we care about are never quoted when effective.
# Newlines are folded first — sed is line-oriented, and a multi-line quoted
# message would otherwise leave its quotes unpaired per-line and unstripped.
cmd=$(printf '%s' "$cmd" | tr '\n' ' ' | sed -E "s/'[^']*'//g; s/\"[^\"]*\"//g")

deny() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Blocked: %s skips the git hooks (pre-commit checks/tests). Fix the failing check and commit normally — never bypass verification."}}\n' "$1"
  exit 0
}

# `git ... commit ...` with --no-verify or the -n shorthand (clustered or bare).
if printf '%s' "$cmd" | grep -Eq 'git([[:space:]]+-[-[:alnum:]=]+)*[[:space:]]+commit[^|;&]*[[:space:]](--no-verify|-[a-zA-Z]*n[a-zA-Z]*)([[:space:]]|$)'; then
  # Allow -n-ish flags that are NOT no-verify shorthands (e.g. none for commit;
  # every -n cluster on commit means no-verify, so deny outright).
  deny "--no-verify/-n on git commit"
fi

# `git push/merge ... --no-verify` (push -n is dry-run, allowed).
if printf '%s' "$cmd" | grep -Eq 'git([[:space:]]+-[-[:alnum:]=]+)*[[:space:]]+(push|merge)[^|;&]*[[:space:]]--no-verify([[:space:]]|$)'; then
  deny "--no-verify on git push/merge"
fi

exit 0
