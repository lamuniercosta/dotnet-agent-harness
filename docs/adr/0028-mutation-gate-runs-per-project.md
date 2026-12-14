# Mutation testing runs per project, from a config the gate generates

`dotnet stryker --since:<merge-base>` was the pipeline's mutation command. It
does not work in the layout this harness creates for itself.

## Problem

- **`--since` measures nothing from a linked git worktree.** Stryker resolves the
  filter against the main checkout, so a task worktree — created by
  `new-task-branch.ps1`, by Claude Code's agent isolation, or by hand — scores
  code that is not in the branch. The task reports a pass it did not earn, or a
  failure that belongs to another branch. This was confirmed on Stryker 4.16.0 and
  has not been re-verified on 5.x, so it stays disabled either way.
- **The score was reported without any check that the measurement happened.**
  No report, a report from the previous run, a run that tested zero mutants, and a
  run whose kills all came from one leaking test were all indistinguishable from a
  genuine pass.
- **A test that fails on every mutant inflates the score.** In a project where
  xUnit v3 tests are executables under VSTest, they run in a child process that
  never sees the active mutant, so *every* mutant survives and the gate reports 0%.
  The reverse also happens: one test that fails for environmental reasons kills
  every mutant it is linked to, and the score rises while the code is untested.

## Decision

`packs/dotnet/scripts/run-mutation.ps1` replaces `dotnet stryker --since` as the
mutation gate, and the Gherkin mutation gate stays beside it (it mutates
scenarios, not C#).

1. **Scope comes from the diff, applied through `mutate`.** The gate resolves
   `git merge-base HEAD origin/<baseBranch>`, maps each changed `.cs` file to its
   nearest ancestor project, and writes one temporary Stryker config per project
   with `since.enabled: false` and `mutate` limited to those files. A changed file
   that belongs to a test project is not production scope; a changed file in no
   project cannot produce mutants and is listed and skipped. No `src/` prefix is
   assumed — the layout comes from the project files.
2. **The tracked `stryker-config.json` is the project's own file.** The generated
   config is a copy of it with only the gate-owned keys replaced (`mutate`,
   `test-projects`, `thresholds`, `since`, `concurrency`, `additional-timeout`,
   `test-runner`). Rebuilding from a fixed key list dropped `ignore-methods` and
   `solution` and changed the score without changing the code.
3. **The runner is named, never guessed.** A repo on xUnit v3 sets
   `test-runner: mtp` with `coverage-analysis: off`; `mtp` also requires
   `additional-timeout` of at least 30000 ms, because a timeout counts as detected
   and a tight allowance turns survivors into timeouts on a busy machine. A config
   that names no runner is `GATE NOT WIRED`, not a score of zero. `install.ps1`
   renders the runner from `harness.yml gates.mutation.runner` when it is declared
   and otherwise leaves the file's own value alone.
4. **A test may not carry the run.** `gates.mutation.maxKillShare` (default 50,
   not applied below 20 tested mutants) fails the gate when one test kills more
   than that share of tested mutants, and `gates.mutation.maxKillFileSpan`
   (default 15) when one test kills mutants across more files than that, except a
   test in a class listed in `gates.mutation.killFileSpanExempt`, which still answers
   to the share rule. Kills
   attributed to `*.ArchitectureTests` fail outright: those tests break on the
   `Stryker.*` types injected into the assembled mutant, which is an artifact kill,
   not a signal about the code.
5. **Nothing to measure is a verdict, not a pass.** Exit 2 means `SKIPPED`
   (scope-empty) or `NOT APPLICABLE` (every changed project is listed in
   `gates.mutation.exclusions` with its reason). A changed project with no eligible
   test project and no exclusion fails the gate rather than vanishing silently.

## Consequences

- The gate is minutes-expensive and writes outside the repo (`-OutputRoot` is
  rejected inside it), so it stays a pre-PR gate rather than a per-edit one.
- `mutation-timing.json` is written next to the per-project output so wall time,
  mutant counts and the concurrency used can be tracked across runs.
- `new-mutation-receipt.ps1` turns one pushed commit's run into a committable
  receipt, including whether the test process actually loaded the mutated
  assembly.
- A repo that keeps production code outside `src/` needs no configuration; a repo
  that keeps it in a test project's directory is out of scope by construction.

## Test selection (amended 2026-12-14)

**Problem.** Locally the gate runs `coverage-analysis: perTestInIsolation`, which
first runs every eligible test once, alone, to record what it covers. On
LamuFlix (about 5,300 tests in the two eligible test projects) that capture was
about 85% of a 47-minute run for a one-file change, and it scales with the size
of the suite, not with the size of the change. Every repo that grows a large
suite would hit the same wall.

**Decision.** The gate narrows the test run to the test classes that can reach
the changed code, and settles any narrowed failure against every eligible test
before reporting it.

1. **Selection is static and file-based.** `_mutation-test-selection.ps1` reads
   the C# files of the mutated project, the eligible test projects and their
   project references, strips comments and string text, and follows references
   backwards from the top-level types the changed files declare (extension
   methods and attribute short names included) until it reaches test classes.
   Only an interpolated string's holes count as code. Nested types are reached
   through their outer type, so their own short names (a per-class `Log`, a
   `Failed` result) do not link unrelated files. Scored against 40 past
   LamuFlix gate reports, no killing test was ever left out, and the median
   selection was 16% of the test classes. The
   result becomes the generated config's `test-case-filter`
   (`FullyQualifiedName~<class>` terms). Stryker applies the filter at test
   discovery, so the coverage capture covers only the selected tests. Measured
   on LamuFlix: identical verdicts, 47 minutes down to under 3 for a small
   change (54 mutants, 7 test classes). A live gate run on a 38-line handler
   change selected 3 of 599 test classes and passed from the narrowed run in
   4 minutes; the 14 full-suite gate runs on that file the week before took 28
   to 45.
2. **The full suite runs whenever selection cannot help.** No test class
   reaches the change, the selection covers 60% or more of the test classes, the
   tracked config already sets `test-case-filter`, `-WholeProject`, or any error
   inside the selector: each of these runs every eligible test, as before, and
   the log says which one applied.
3. **A narrowed PASS is the verdict.** The gate's tested count includes
   NoCoverage, so dropping tests cannot raise the score: a mutant a selected
   test kills is killed in a full run too. Every kill a narrowed PASS counts
   came from a selected test, so the pass is earned.
4. **A narrowed FAIL is confirmed before it is reported**
   (`gates.mutation.testSelectionFallback: confirm`, the default). Only mutants
   the narrowed run left Survived or NoCoverage could change the verdict, so the
   gate reruns exactly those, against every eligible test, with
   `coverage-analysis: off` and `mutate` limited to their lines. If none is
   killed or timed out, the narrowed FAIL stands, and the log says it was confirmed against
   the full suite. If any is killed, any is static (an initialiser a
   coverage-off run cannot be trusted to reach), there are more than 25 of them,
   or the confirm run cannot be matched to the narrowed one, the gate reruns the
   whole project with every test and that run is the verdict. A narrowed FAIL
   with no surviving or uncovered mutant (an artifact-kill failure, for
   example) stands as it is, because more tests cannot settle it: the reason
   either does not depend on which tests ran, or it is a share or span rule,
   which a full run judges no more reliably (see Consequences).
   `testSelectionFallback: full` skips the confirm step and always reruns the
   whole project.
5. **`gates.mutation.testSelection: off`** (or `-TestSelection off` for one run)
   restores the old behaviour. The default is `static`.

**Consequences.**

- The verdict's report is always at `<output root>/<Project>/reports/`, where
  `new-mutation-receipt.ps1` reads it. A confirm run leaves
  `<Project>.confirm/` beside it; a full rerun moves the narrowed run to
  `<Project>.narrowed/`. `mutation-timing.json` records the selection, every run
  and which run gave the verdict.
- The kill-share and kill-span rules read which test each kill is credited
  to, and that varies between runs over the same tests: on LamuFlix one
  mutant's `killedBy` named tests of one test project in one run and of the
  other project in the next. When every test that kills a mutant of the change
  is selected, a narrowed run gives those rules the same kind of credits a full
  run would, so they judge it as they would any single full run. A selector
  miss can shift credits either way.
- Selection is a static over-approximation. It can miss a test that reaches the
  changed code only through something the reference walk cannot see, such as
  a type named only inside a string. A miss can cost time (a confirm run or a full
  rerun) or lower a passing score, but it cannot turn a failing score into a pass
  (point 3).
- The CI shards are unchanged: they run `-WholeProject` with
  `coverage-analysis: off`, where selection does not apply.
