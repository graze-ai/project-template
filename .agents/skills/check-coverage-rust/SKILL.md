---
description: Two-phase diff-scoped coverage check for Rust (cargo-llvm-cov) — "did the tests I wrote cover the code I wrote?"
argument-hint: "[--base <branch>] [--uncommitted] [--commit <sha>] [--range <a>..<b>]"
allowed-tools: Bash(bash .agents/skills/check-coverage-rust/measure.sh *), Bash(cargo llvm-cov *), Bash(git diff *), Bash(git ls-files *), Bash(git rev-parse *), Bash(jq *), Bash(cat *), Read
---

# Check Coverage (Rust)

Close-the-loop coverage check for Rust code added in this branch. The Rust twin
of `/check-coverage`: it runs `cargo llvm-cov` with coverage twice — once with
the full suite, once with *only* the tests added in the diff — and reports
diff-scoped missing lines for each phase.

The measurement is done by the bundled **`measure.sh`**, which is deterministic
and shells out to `cargo llvm-cov` + `diff-cover`. This skill runs it, then reads
the JSON it writes under `.review-cache/` and authors the report. Keeping the
numbers in a script (not inline prose) is what lets the check be smoke-tested.

## Why two phases

| Phase 1 | Phase 2 | Diagnosis                                                                                                       |
|---------|---------|-----------------------------------------------------------------------------------------------------------------|
| High    | High    | New tests cover the new code. Ship it.                                                                          |
| High    | **Low** | **Existing tests happen to exercise the new code; the new tests in this diff don't. Probably testing the wrong thing.** |
| Low     | Low     | Real coverage gaps. Write more tests.                                                                           |
| Low     | High    | Impossible (strict subset).                                                                                     |

Phase 1 alone misses the "wrote tests but they test the wrong thing" failure.
Phase 2 alone misses the "code is already covered by existing tests" case. You
need both. Phase 2 runs a *fresh* coverage build with only the new tests, so it
can never credit the pre-existing suite.

## Requirements

`measure.sh` checks for these and fails with a clear message if missing:

- **cargo-llvm-cov** — `cargo install cargo-llvm-cov` and
  `rustup component add llvm-tools-preview`. Not installed by default.
- **diff-cover** (>=10.3.0,<10.4.0) — used from `PATH` if present, else run
  ephemerally via `uvx` (so `uv` satisfies it with no project setup).
- **jq** and **python3** — for reading the diff-cover JSON and the Cobertura XML.

## Preflight notes (Rust analogues of the pytest twin's Phase 0)

- **Source-config preflight → reasoned N/A, covered by Phase 1b.** The pytest twin
  warns when `[tool.coverage.run].source` is unset, because coverage.py only sees
  *imported* modules, so a brand-new module that no test imports is invisible. Rust
  has no equivalent knob: `cargo llvm-cov` instruments every unit compiled into the
  build, so a module that IS wired in appears even at 0%. The residual failure is a
  module compiled into **no** target — not declared with `mod`, or behind a disabled
  `cfg` — which Phase 1b catches and reports as "no coverage data" (a class DISTINCT
  from 0%-covered; see below). So there is nothing to preflight; Phase 1b is the
  runtime signal.
- **Default-branch sanity.** In `--base` mode `measure.sh` prints the repo's real
  default branch (`repo default branch: …`, from `origin/HEAD`) and, if it differs
  from the base being compared, suggests re-running with the right `--base`.
  Advisory only — it never changes the default. A local repo with no `origin/HEAD`
  prints `<no origin/HEAD detected>` and skips the suggestion.

## Arguments

Parse `$ARGUMENTS` and pass them straight through to `measure.sh`:

- `--base <branch>` — base branch to compare against (default: `main`)
- `--uncommitted` — review uncommitted changes (staged + unstaged + untracked) instead of branch diff
- `--commit <sha>` — review a single commit
- `--range <from>..<to>` — review a range of commits

The four modes are mutually exclusive; with no flag, `measure.sh` defaults to
`--base main`.

**Diff modes** — `measure.sh` adapts the diff command, the diff-cover
compare-branch, and whether it checks out the target ref, exactly as the pytest
twin does:

| Mode                    | Files-changed set                                 | diff-cover compare-branch | untracked included | working-tree checkout?  |
|-------------------------|---------------------------------------------------|---------------------------|--------------------|-------------------------|
| `--base main` (default) | `main...HEAD` + working tree + untracked          | `main`                    | yes                | no                      |
| `--uncommitted`         | `HEAD` + `--cached` + untracked                   | `HEAD`                    | yes                | no                      |
| `--commit abc123`       | `abc123^..abc123`                                 | `abc123^`                 | no                 | yes (checkout `abc123`) |
| `--range abc..def`      | `abc..def`                                         | `abc`                     | no                 | yes (checkout `def`)    |

In `--commit`/`--range` modes the working tree is checked out to the target ref
so coverage line numbers align with the diff; the tree must be **clean** first
(`measure.sh` refuses a dirty tree with exit 1). HEAD is restored on every exit
path via an `EXIT` trap, and a sentinel (`.review-cache/orig-ref`) recovers a
crashed prior run.

## Running the check

Run the bundled measurement core from the repo root, forwarding `$ARGUMENTS`:

```bash
bash .agents/skills/check-coverage-rust/measure.sh $ARGUMENTS
```

It prints a `KEY=VALUE` summary (`PHASE1_PERCENT`, `PHASE2_PERCENT`, the selected
new-test targets, any `NO_COVERAGE_DATA` / `UNRESOLVED_NEW_TESTS` notes) and
writes these files under `.review-cache/`:

- `coverage-all.xml`, `coverage-new.xml` — Cobertura from cargo-llvm-cov (Phase 1 / Phase 2)
- `diff-cover-all.json`, `diff-cover-new.json` — the diff-scoped results you read below

`.review-cache/` holds throwaway artifacts — keep it in the project's
`.gitignore` (alongside `/target`) so its files don't count as untracked changes.

If the summary prints `STATUS=empty-diff`, there were no changes in scope — report
that and stop.

## Reading the results

Read `.review-cache/diff-cover-all.json` (and `-new.json` if Phase 2 ran). Each
has this shape (identical to the pytest twin's):

```json
{
  "total_num_lines": 42,
  "total_num_violations": 7,
  "total_percent_covered": 83,
  "src_stats": {
    "src/thing.rs": {
      "percent_covered": 75.0,
      "violation_lines": [12, 15, 28, 47]
    }
  }
}
```

`violation_lines` is the per-file list of uncovered changed lines.

**Phase 1b — production `.rs` absent from coverage data.** `measure.sh` prints a
`NO_COVERAGE_DATA` block for any changed production `.rs` file that is missing
from `coverage-all.xml` entirely (compiled into no built target — e.g. a new
module never declared with `mod`, or gated behind a disabled `cfg`). Call these
out **separately** from "0% covered": the file exists but nothing builds it, so
coverage has nothing to say. (Test, bench, and example files — `tests/`,
`benches/`, `examples/` — are excluded from this check; cargo-llvm-cov omits
`tests/` from the report, so their absence is expected, not a finding.)

**Phase 2 — how new tests are selected.** `measure.sh` runs, in a fresh coverage
build, only the tests added/changed in-range:

- a changed `tests/<name>.rs` — repo-root OR crate-nested `crates/<pkg>/tests/<name>.rs`
  (workspace) → the integration target `<name>`, run with `cargo llvm-cov -p <pkg> --test <name>`
  (reported as `<pkg>:<name>`);
- a changed `src/**/*.rs` whose diff *added* a `#[test]`-family attribute → its new test
  fn names, run via `-p <pkg> --lib`/`--bins` with a libtest name filter so only those
  unit tests execute.

Anything test-ish it can't map to a runnable target (a non-top-level file under
`tests/`, a macro-generated test) is reported under `UNRESOLVED_NEW_TESTS`, never
silently dropped. If no new tests are found, Phase 2 is skipped and the summary
says so — not automatically a problem (you may not have written tests this turn).

The recognized `#[test]`-family attributes are exactly `#[test]`, `#[test_case]`,
`#[rstest]`, and any `path::`-prefixed form of them (e.g. `#[tokio::test]`);
`#[cfg(test)]` is deliberately NOT one (it gates a module, not a test fn). Known
edges of this selection are listed under **Limits** below.

## Phase 3: Synthesis

Produce a summary for the user:

1. **Coverage table** — two rows (or one if Phase 2 was skipped):

   | Phase         | Coverage | Missing lines             |
   |---------------|----------|---------------------------|
   | 1 (all tests) | N%       | list of `file:line-range` |
   | 2 (new tests) | N%       | list of `file:line-range` |

2. **Phase delta diagnostic** — if Phase 1 coverage is materially higher than
   Phase 2 (e.g. >10 percentage points), call it out explicitly:

   > Phase 1 is X% but Phase 2 is Y%. The new code is covered by *existing*
   > tests but not by the new tests in this diff. The new tests may be testing
   > the wrong thing (wrong function, wrong module, wrong fixture) — read the new
   > tests and verify they actually exercise the code you just wrote.

3. **Per-file action list** — for each file with missing lines, think about each
   uncovered line before proposing a fix:

- Is this a path that could be buggy? Add a test that would **catch** the bug,
  not just exercise the line.
- Are there edge cases here (`None`/`Err`, empty, zero, overflow, boundary,
  off-by-one) the current tests don't hit?
- Is this an error path? Assert the error is actually returned/handled
  (`assert!(matches!(x, Err(_)))`), not merely reached.
- Is it intentionally uncovered (a trivial `Display`, a `#[cfg]` branch, a
  debug/log line)? Flag it for a targeted `#[cfg(not(coverage))]` or an
  `--ignore-filename-regex` exclusion — don't force a test that adds no value.

4. **Do not chase 100%.** Coverage is necessary but not sufficient. Academic
   research (arXiv 2412.14137) shows LLMs filtering for "tests that pass"
   systematically **miss real bugs** — tests written to satisfy a coverage target
   encode whatever behavior the code has, bugs included. If the code under test
   has a bug, a passing test is worse than no test. Re-read the code before
   writing tests for a gap, and only add tests that would *catch the bug if the
   implementation were wrong*.

## Limits

- **Unit-test name filter is a substring match.** Phase 2 selects new unit tests
  by fn name, so a new `foo` also matches an existing `foobar`. Check the reported
  `NEW_UNIT_TESTS` when names could collide.
- **`#[test]` reached via `#[path]` or a test-generating macro is not detected** —
  the diff scan only sees literal `#[test]`-family attributes on added lines; tests
  reached indirectly surface under `UNRESOLVED_NEW_TESTS` and are not run.
- **Workspaces are handled.** Phase-2 selection resolves each changed
  `crates/<pkg>/tests/*.rs` to its package and runs `-p <pkg> --test <name>` (same
  `-p` for unit tests). cargo-llvm-cov emits workspace-root-relative Cobertura paths
  that match diff-cover's git paths, so Phase 1 / 1b / 2 all work across a multi-crate
  workspace (verified by the smoke's workspace scenario).
- **diff-cover fetched via `uvx`.** When `diff-cover` is not on `PATH`, the first
  run needs network to fetch it (pinned `>=10.3.0,<10.4.0`), then it is cached.
  Offline environments should install `diff-cover` on `PATH`.

## What this command is not

- **Not a pass/fail gate.** No threshold anywhere. Report, don't block.
- **Not a test generator.** It tells you what's missing; you write the tests.
- **Not a replacement for thinking.** The per-file action list is a checklist,
  not a substitute for understanding the code.

## Variants

Common scoping invocations:

- "compare against a different base" — `/check-coverage-rust --base develop`
- "only working-tree changes" — `/check-coverage-rust --uncommitted`
- "only the last commit" — `/check-coverage-rust --commit HEAD`
- "a specific commit" — `/check-coverage-rust --commit abc123`
- "the last N commits" — `/check-coverage-rust --range HEAD~N..HEAD`
- "an arbitrary range" — `/check-coverage-rust --range abc123..def456`
- "staged changes only" — no dedicated flag: `--uncommitted` already includes
  staged changes (staged + unstaged + untracked). To scope to *staged only*, run
  diff-cover directly with `--compare-branch=HEAD --ignore-unstaged` (the pytest
  twin's escape hatch).
