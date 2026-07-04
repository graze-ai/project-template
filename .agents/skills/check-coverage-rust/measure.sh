#!/usr/bin/env bash
# measure.sh — deterministic measurement core for the /check-coverage-rust skill.
#
# Rust twin of the pytest/diff-cover `check-coverage` skill. Runs cargo-llvm-cov
# TWICE against the same in-range diff and diff-covers each phase so the numbers
# answer "did the tests I wrote cover the code I wrote?":
#
#   Phase 1  — the FULL test suite            -> .review-cache/coverage-all.xml
#   Phase 2  — ONLY the tests added in-range  -> .review-cache/coverage-new.xml
#
# Phase 2 isolates the new tests with cargo-llvm-cov's two-phase accumulation
# (`clean` -> N x `--no-report <target>` -> `report`), the Rust
# analogue of the incumbent's "run pytest on only the changed test files". A
# fresh `clean` between phases guarantees Phase 2 credits ONLY the new tests,
# never the pre-existing suite.
#
# NON-GATING by design: it never exits non-zero on low coverage. It reports.
# The diff-cover JSON under .review-cache/ is the source of truth; SKILL.md
# authors the human report from it. This script prints a KEY=VALUE summary that
# both SKILL.md and the smoke test consume.
#
# Exit codes (mirror the incumbent): 0 normal incl. empty diff; 1 dirty tree in
# a checkout mode; 2 --commit on a root commit.
#
# Usage: measure.sh [--base <branch>] [--uncommitted] [--commit <sha>] [--range <from>..<to>]
#        (modes are mutually exclusive; default is --base main)
#
# CWD-RELATIVE: every cargo/git command and the .review-cache/ output dir are
# relative to the CURRENT WORKING DIRECTORY. Integrate it by `cd`-ing to the
# target crate/workspace root first; cwd must be inside a git work tree and a
# cargo package/workspace. From a vid worktree it is invoked as the skill drives
# it:  (cd <crate-or-workspace-root> && bash .agents/skills/check-coverage-rust/measure.sh <args>)
set -euo pipefail

CACHE=.review-cache
mkdir -p "$CACHE"

die() { printf 'check-coverage-rust: %s\n' "$*" >&2; exit "${2:-1}"; }

# --- HEAD restoration (checkout modes) -------------------------------------
# --commit/--range checkout the target ref so coverage line numbers align with
# the diff. A trap restores HEAD on EVERY exit path (success or failure); the
# .review-cache/orig-ref sentinel is the authoritative store, recovered up front
# if a previous run crashed before restoring.
# shellcheck disable=SC2329  # invoked indirectly via `trap restore_head EXIT`
restore_head() {
  if [ -f "$CACHE/orig-ref" ]; then
    local saved cur
    saved=$(cat "$CACHE/orig-ref")
    cur=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || git rev-parse --verify HEAD)
    if [ "$cur" != "$saved" ]; then git checkout "$saved" >/dev/null 2>&1 || true; fi
    rm -f "$CACHE/orig-ref"
  fi
}
trap restore_head EXIT

if [ -f "$CACHE/orig-ref" ]; then
  STALE=$(cat "$CACHE/orig-ref")
  printf 'Recovering from prior crashed run; restoring HEAD to %s\n' "$STALE" >&2
  git checkout "$STALE" >/dev/null 2>&1 || true
  rm -f "$CACHE/orig-ref"
fi

# --- argument parsing ------------------------------------------------------
MODE=base; BASE=main; COMMIT=; RANGE_FROM=; RANGE_TO=
mode_seen=0
set_mode() { [ "$mode_seen" -eq 0 ] || die "modes (--base/--uncommitted/--commit/--range) are mutually exclusive"; MODE=$1; mode_seen=1; }
while [ $# -gt 0 ]; do
  case "$1" in
    --base)        set_mode base;        BASE=${2:?--base needs a branch};        shift 2 ;;
    --uncommitted) set_mode uncommitted;                                          shift ;;
    --commit)      set_mode commit;      COMMIT=${2:?--commit needs a sha};       shift 2 ;;
    --range)       set_mode range
                   case "${2:?--range needs <from>..<to>}" in
                     *..*) RANGE_FROM=${2%%..*}; RANGE_TO=${2##*..} ;;
                     *)    die "--range expects <from>..<to>, got: $2" ;;
                   esac; shift 2 ;;
    -h|--help)     grep '^# ' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)             die "unknown argument: $1 (see --help)" ;;
  esac
done

# --- per-mode derivation (mirrors the incumbent's Phase 0 table) -----------
case "$MODE" in
  base)        COMPARE=$BASE;         INCLUDE_UNTRACKED=--include-untracked; NEED_CHECKOUT=;         SCOPE="vs $BASE" ;;
  uncommitted) COMPARE=HEAD;          INCLUDE_UNTRACKED=--include-untracked; NEED_CHECKOUT=;         SCOPE="working tree vs HEAD" ;;
  commit)      git rev-parse --verify "${COMMIT}^" >/dev/null 2>&1 \
                 || die "${COMMIT} is a root commit (no parent); use --range or amend onto a parent first" 2
               COMPARE="${COMMIT}^";  INCLUDE_UNTRACKED=;                    NEED_CHECKOUT=$COMMIT;   SCOPE="commit $COMMIT" ;;
  range)       COMPARE=$RANGE_FROM;   INCLUDE_UNTRACKED=;                    NEED_CHECKOUT=$RANGE_TO; SCOPE="$RANGE_FROM..$RANGE_TO" ;;
esac

# --- collect the in-range changed files (same union diff-cover measures) ----
UNTRACKED=$(git ls-files --others --exclude-standard 2>/dev/null || true)
case "$MODE" in
  base)        ALL_CHANGED=$( { git diff --name-only --diff-filter=AMR "${BASE}"...HEAD
                                git diff --name-only --diff-filter=AMR HEAD
                                git diff --name-only --diff-filter=AMR --cached
                                printf '%s\n' "$UNTRACKED"; } 2>/dev/null | awk 'NF' | sort -u ) ;;
  uncommitted) ALL_CHANGED=$( { git diff --name-only --diff-filter=AMR HEAD
                                git diff --name-only --diff-filter=AMR --cached
                                printf '%s\n' "$UNTRACKED"; } 2>/dev/null | awk 'NF' | sort -u ) ;;
  commit)      ALL_CHANGED=$(git diff --name-only --diff-filter=AMR "${COMMIT}^..${COMMIT}" | awk 'NF' | sort -u) ;;
  range)       ALL_CHANGED=$(git diff --name-only --diff-filter=AMR "${RANGE_FROM}..${RANGE_TO}" | awk 'NF' | sort -u) ;;
esac

if [ -z "$ALL_CHANGED" ]; then
  printf 'No changes for %s. Nothing to check.\n' "$SCOPE"
  echo "STATUS=empty-diff"
  exit 0
fi

# --- checkout modes: refuse a dirty tree, then checkout the target ----------
if [ -n "$NEED_CHECKOUT" ]; then
  if ! git diff --quiet HEAD || ! git diff --quiet --cached \
     || [ -n "$(git ls-files --others --exclude-standard)" ]; then
    die "working tree is not clean; --commit/--range checkout the target ref to align line numbers. Stash or commit first." 1
  fi
  ORIG=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || git rev-parse --verify HEAD)
  printf '%s\n' "$ORIG" > "$CACHE/orig-ref"
  git checkout "$NEED_CHECKOUT" >/dev/null 2>&1
fi

printf 'Scope: %s\n' "$SCOPE"

# --- default-branch sanity (base mode only; informational) ------------------
# The default base is `main`; surface the repo's real default branch so a
# comparison against the wrong one is visible before coverage runs. Purely
# advisory — it never changes the default (mirrors the incumbent's Phase 0 note).
if [ "$MODE" = base ]; then
  DEFAULT_REF=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  DEFAULT_BRANCH=${DEFAULT_REF#origin/}
  printf 'repo default branch: %s\n' "${DEFAULT_BRANCH:-<no origin/HEAD detected>}"
  if [ -n "$DEFAULT_BRANCH" ] && [ "$DEFAULT_BRANCH" != "$BASE" ]; then
    printf 'note: --base is %s but the repo default is %s; re-run with --base %s if unintended.\n' \
      "$BASE" "$DEFAULT_BRANCH" "$DEFAULT_BRANCH"
  fi
fi

# --- resolve diff-cover: PATH first, else uvx with the template's pin -------
if command -v diff-cover >/dev/null 2>&1; then
  DIFFCOVER="diff-cover"
elif command -v uvx >/dev/null 2>&1; then
  DIFFCOVER="uvx --from diff-cover>=10.3.0,<10.4.0 diff-cover"
else
  die "diff-cover not found (not on PATH and uvx unavailable). Install diff-cover, or install uv for 'uvx diff-cover'."
fi

run_diffcover() { # <coverage.xml> <json-out>
  # shellcheck disable=SC2086  # $DIFFCOVER and $INCLUDE_UNTRACKED are intentionally word-split
  $DIFFCOVER "$1" --compare-branch="$COMPARE" --format "json:$2" $INCLUDE_UNTRACKED >/dev/null
}

pct() { jq -r '.total_percent_covered // "n/a"' "$1" 2>/dev/null || echo n/a; }

# ============================ Phase 1: ALL tests ============================
cargo llvm-cov clean --workspace
rm -f "$CACHE/coverage-all.xml"   # D5: `clean` does not touch .review-cache/, so drop any prior
                                  # run's report — never proceed on stale numbers after a failed run.
# Run Phase 1 WITHOUT set -e aborting, so we can distinguish "no tests collected"
# (a coverage OUTCOME) from a genuine failure (e.g. a compile error). With no test
# binaries, cargo-llvm-cov exits non-zero with a "no profraw / no tests or binaries"
# message and writes no report — that must be a graceful stop, not an error.
set +e
p1_out=$(cargo llvm-cov --cobertura --output-path "$CACHE/coverage-all.xml" 2>&1)
p1_rc=$?
set -e
printf '%s\n' "$p1_out"
if [ ! -s "$CACHE/coverage-all.xml" ]; then
  if printf '%s' "$p1_out" | grep -Eq 'not found .*profraw|without running any tests or binaries|no targets matched'; then
    # Incumbent's "no tests collected" case: exit 0, skip Phase 1b/2. The EXIT
    # trap still restores HEAD in checkout modes.
    printf 'No coverage data — cargo llvm-cov collected no tests.\n'
    printf 'Add tests and re-run (cargo test verifies test discovery).\n'
    echo "STATUS=no-coverage-data"
    exit 0
  fi
  # A genuine coverage-run failure (build error, etc.) — surface it.
  die "cargo llvm-cov failed to produce a Phase-1 report (exit ${p1_rc}); see output above." "${p1_rc:-1}"
fi
run_diffcover "$CACHE/coverage-all.xml" "$CACHE/diff-cover-all.json"

# --- Phase 1b: changed PRODUCTION .rs files absent from the coverage data ---
# diff-cover only reports on files present in coverage.xml. A changed production
# .rs that is compiled but exercised by nothing shows up at 0%; one that is not
# wired into any built target (no `mod`, behind a disabled cfg) is absent
# entirely -> report it as "no coverage data", distinct from "0% covered". Test
# and bench harness files are excluded: cargo-llvm-cov omits tests/ from the
# report, so counting them here would be a false positive. (Cobertura filenames
# are crate-root-relative; in a multi-crate workspace a member prefix can cause
# false positives — advisory.)
NEW_RS=$(printf '%s\n' "$ALL_CHANGED" | grep -E '\.rs$' | grep -vE '(^|/)(tests|benches|examples)/' || true)
ABSENT=
if [ -n "$NEW_RS" ] && [ -s "$CACHE/coverage-all.xml" ]; then
  ABSENT=$(NEW_RS="$NEW_RS" python3 - "$CACHE/coverage-all.xml" <<'PY'
import os, sys, xml.etree.ElementTree as ET
diff = {l.strip() for l in os.environ["NEW_RS"].splitlines() if l.strip()}
tracked = {(c.get("filename") or "").lstrip("./") for c in ET.parse(sys.argv[1]).iter("class")}
for f in sorted(diff - tracked):
    print(f)
PY
)
fi

# ========================= Phase 2: NEW tests only =========================
# Select the tests ADDED/CHANGED in-range. Two kinds:
#   integration -> a changed top-level tests/<name>.rs is target <name>  (--test)
#   unit        -> a changed src/**/*.rs whose diff ADDED a #[test]-family
#                  attribute contributes new test fn names, run via --lib/--bins
#                  with a libtest name filter so ONLY the new unit tests execute.
# Anything test-ish we cannot map to a runnable target is REPORTED, never dropped.
is_untracked() { printf '%s\n' "$UNTRACKED" | grep -qxF "$1"; }

added_lines_for() { # <file> -> the file's added-line bodies (leading + stripped)
  local f=$1
  if is_untracked "$f"; then cat -- "$f" 2>/dev/null; return; fi
  case "$MODE" in
    base)        { git diff "${BASE}...HEAD" -- "$f"; git diff HEAD -- "$f"; git diff --cached -- "$f"; } 2>/dev/null ;;
    uncommitted) { git diff HEAD -- "$f"; git diff --cached -- "$f"; } 2>/dev/null ;;
    commit)      git diff "${COMMIT}^..${COMMIT}" -- "$f" 2>/dev/null ;;
    range)       git diff "${RANGE_FROM}..${RANGE_TO}" -- "$f" 2>/dev/null ;;
  esac | awk '/^\+/ && !/^\+\+\+/ { print substr($0,2) }'
}

# Extract fn names armed by a #[test]-family attribute. #[cfg(test)] does NOT arm.
extract_new_test_fns() {
  awk '
    /^[[:space:]]*#\[[[:space:]]*([A-Za-z_][A-Za-z0-9_]*::)*(test|test_case|rstest)([[:space:]]*[])(])/ { armed=1; next }
    /^[[:space:]]*#\[/                                                                                 { next }
    /^[[:space:]]*$/                                                                                   { next }
    armed==1 {
      if (match($0, /(^|[^A-Za-z0-9_])fn[[:space:]]+[A-Za-z_][A-Za-z0-9_]*/)) {
        s = substr($0, RSTART, RLENGTH); sub(/^.*fn[[:space:]]+/, "", s); print s
      }
      armed=0
    }
  '
}

# Owning cargo package of a path = nearest ancestor Cargo.toml's [package].name (or "").
# Needed so Phase 2 targets the right crate in a WORKSPACE (crate-nested tests/ + -p).
toml_pkg_name() {
  awk '
    /^[[:space:]]*\[/ { inpkg = ($0 ~ /^[[:space:]]*\[package\][[:space:]]*$/) }
    inpkg && /^[[:space:]]*name[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*/, ""); gsub(/["[:space:]]/, ""); print; exit }
  ' "$1"
}
pkg_of() {
  local d n; d=$(dirname "$1")
  while :; do
    if [ -f "$d/Cargo.toml" ]; then n=$(toml_pkg_name "$d/Cargo.toml"); [ -n "$n" ] && { printf '%s' "$n"; return; }; fi
    if [ "$d" = "." ] || [ "$d" = "/" ]; then break; fi
    d=$(dirname "$d")
  done
}

# SELECTIONS: one record per new-test target, pipe-delimited (| never in pkg/target/fn names):
#   T|<pkg>|<integration-target>          — a changed tests/<name>.rs, repo-root OR crate-nested
#   U|<pkg>|<lib|bins>|<space-joined fns> — a changed src file that ADDED #[test]-family fns
# <pkg> is the owning package for `-p` targeting; "" for a single root package.
SELECTIONS=; UNRESOLVED=; CAPTURED=
mark_captured() { CAPTURED="${CAPTURED}$1
"; }
is_captured() { printf '%s\n' "$CAPTURED" | grep -qxF "$1"; }
add_int() {  # <file> <rest-after-tests/>
  mark_captured "$1"
  if [ "${2%/*}" = "$2" ]; then SELECTIONS="${SELECTIONS}T|$(pkg_of "$1")|${2%.rs}
"
  else UNRESOLVED="${UNRESOLVED}$1 (non-top-level integration file — shared module, not a runnable target)
"; fi
}
while IFS= read -r f; do
  [ -n "$f" ] || continue
  case "$f" in
    tests/*.rs)   add_int "$f" "${f#tests/}" ;;
    */tests/*.rs) add_int "$f" "${f##*/tests/}" ;;
  esac
done <<EOF
$ALL_CHANGED
EOF

SRC_CHANGED=$(printf '%s\n' "$ALL_CHANGED" | grep -E '(^|/)src/.*\.rs$' || true)
if [ -n "$SRC_CHANGED" ]; then
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    names=$(added_lines_for "$f" | extract_new_test_fns || true)
    if [ -n "$names" ]; then
      case "$f" in
        */bin/*.rs|src/main.rs|*/main.rs) kind=bins ;;
        *)                                kind=lib ;;
      esac
      names1=$(printf '%s' "$names" | awk 'NF' | sort -u | tr '\n' ' ' | sed 's/ *$//')
      SELECTIONS="${SELECTIONS}U|$(pkg_of "$f")|${kind}|${names1}
"; mark_captured "$f"
    fi
  done <<EOF
$SRC_CHANGED
EOF
fi

# Safety net (judge-2 W4): any test-ish changed .rs we did NOT resolve to a target
# still lands in UNRESOLVED — never silently dropped. Test-ish = lives under a tests/
# dir, or a file whose diff ADDED a #[test]-family attribute.
while IFS= read -r f; do
  [ -n "$f" ] || continue
  case "$f" in *.rs) ;; *) continue ;; esac
  is_captured "$f" && continue
  testish=
  case "$f" in tests/*|*/tests/*) testish=1 ;; esac
  if [ -z "$testish" ] && added_lines_for "$f" | extract_new_test_fns | grep -q .; then testish=1; fi
  [ -n "$testish" ] && UNRESOLVED="${UNRESOLVED}$f (test-ish but not mapped to a runnable target — verify manually)
"
done <<EOF
$ALL_CHANGED
EOF

SELECTIONS=$(printf '%s\n' "$SELECTIONS" | awk 'NF' | sort -u)

PHASE2=skipped
if [ -n "$SELECTIONS" ]; then
  PHASE2=ran
  cargo llvm-cov clean --workspace
  # shellcheck disable=SC2086  # $pflag (-p <pkg> or empty) and $b (fn-name filters) are word-split intentionally
  while IFS='|' read -r kind pkg a b; do
    [ -n "$kind" ] || continue
    pflag=; [ -n "$pkg" ] && pflag="-p $pkg"
    case "$kind" in
      T) cargo llvm-cov --no-report $pflag --test "$a" ;;
      U) cargo llvm-cov --no-report $pflag "--$a" -- $b ;;
    esac
  done <<EOF
$SELECTIONS
EOF
  rm -f "$CACHE/coverage-new.xml"   # D5: same stale-guard before the Phase-2 report
  cargo llvm-cov report --cobertura --output-path "$CACHE/coverage-new.xml"
  [ -s "$CACHE/coverage-new.xml" ] || die "coverage-new.xml missing after Phase 2 accumulation"
  run_diffcover "$CACHE/coverage-new.xml" "$CACHE/diff-cover-new.json"
fi

# ============================== summary ====================================
printf '\n== check-coverage-rust summary ==\n'
printf 'SCOPE=%s\n' "$SCOPE"
printf 'PHASE1_PERCENT=%s\n' "$(pct "$CACHE/diff-cover-all.json")"
if [ "$PHASE2" = ran ]; then
  printf 'PHASE2_PERCENT=%s\n' "$(pct "$CACHE/diff-cover-new.json")"
else
  printf 'PHASE2=skipped (no new test targets in-range)\n'
fi
printf 'PHASE1_JSON=%s\n' "$CACHE/diff-cover-all.json"
[ "$PHASE2" = ran ] && printf 'PHASE2_JSON=%s\n' "$CACHE/diff-cover-new.json"
NEW_INT=$(printf '%s\n' "$SELECTIONS" | awk -F'|' '$1=="T"{print ($2==""?"":$2":")$3}' | awk 'NF' | tr '\n' ',' | sed 's/,$//')
NEW_UNIT=$(printf '%s\n' "$SELECTIONS" | awk -F'|' '$1=="U"{print $4}' | tr ' ' '\n' | awk 'NF' | sort -u | tr '\n' ',' | sed 's/,$//')
[ -n "$NEW_INT" ]  && printf 'NEW_INTEGRATION_TARGETS=%s\n' "$NEW_INT"
[ -n "$NEW_UNIT" ] && printf 'NEW_UNIT_TESTS=%s\n' "$NEW_UNIT"
if [ -n "$ABSENT" ]; then
  printf 'NO_COVERAGE_DATA (changed .rs absent from coverage.xml):\n'
  printf '%s\n' "$ABSENT" | awk 'NF{print "  - "$0}'
fi
if [ -n "$UNRESOLVED" ]; then
  printf 'UNRESOLVED_NEW_TESTS (reported, not run):\n'
  printf '%s\n' "$UNRESOLVED" | awk 'NF{print "  - "$0}'
fi
exit 0
