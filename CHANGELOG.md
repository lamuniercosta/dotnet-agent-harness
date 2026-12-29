# Changelog

Notable changes to `dotnet-agent-harness`. The version here is written into a
consuming repo's `harness.yml` as `harnessVersion`, so an install reports
the old and new versions rather than overwriting silently.

Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); this
project uses [semantic versioning](https://semver.org/), where a **major** bump
means a consuming repo's gates may start failing on code that previously passed.

## [Unreleased]

### Fixed

- **`install.ps1` works on PowerShell 7.0 and creates `.cursor/` before copying `.cursor/mcp.json`.** `Test-ExactLegacyClaudeAgent` converts SHA-256 bytes with `ToString('x2')` instead of `[Convert]::ToHexString`, which was added in .NET 5 (PowerShell 7.1+). Under `-Confirm`, declining the cursor hooks prompt no longer aborts the install when accepting the MCP config copy, because `.cursor/` is created inside the MCP `ShouldProcess` block.
- **`Test-MutationTestSelection.ps1` formats `Assert-True` failure details with PowerShell syntax** instead of `${Detail:+( $Detail )}`, which dropped the detail from the failure output.
- **`_gate-common.ps1` requires a `/` path boundary for suffix matches** in `Test-TargetsFile` and in `Invoke-AnalyzerBuild`'s target-file fallback, so `Foo.cs` no longer matches `BarFoo.cs` and `Tests.cs` no longer resolves to `MyTests.cs`. **May turn a passing gate red.**
- **`new-task-branch.ps1` and `rebase-task-branch.ps1` pass `-Remote` to `Resolve-BaseRef`**, which now accepts an optional `-Remote` parameter defaulting to `'origin'`, so a non-default remote resolves `<remote>/HEAD` instead of always stripping against `origin/HEAD`.
- **`run-gherkin-mutation.ps1` escapes VSTest filter metacharacters** (`\`, `(`, `)`, `&`, `|`, `=`, `!`, `~`) in scenario names before building the `DisplayName~` filter, via a new `ConvertTo-VsTestFilterValue` helper in `_gherkin-mutation-lib.ps1`. **May turn a passing gate red.**
- **`Test-ModelProbe.ps1` keeps arguments with spaces in one piece.** `Start-Process` joins its argument list without quoting it, so a path such as `C:\my dir` reached the CLI as two arguments. Every argument is now quoted first, including quotes, trailing backslashes and empty values.
- **`Test-SeatMapLive.ps1` fails the B6 restore check when it has nothing to compare.** An empty or incomplete snapshot passed, and so did files that appeared or disappeared during the sync.
- **`_seat-map.ps1` accepts the hosts `pi` and `muse`, and rejects a tier that is not a whole number.** Valid maps failed with `unknown host`, while a tier such as `urgent` or `2.5` was read as a valid one. **May turn a passing gate red.**
- **`run-gherkin-mutation.ps1` no longer passes when it finds no scenarios. May turn a passing gate red.** With `.feature` files present but no `Scenario:` or `Scenario Outline:` heading in any of them, it reported "passed (no survivors)" and exited 0 without testing anything. It now prints `GATE COULD NOT RUN` and exits 1, before the first build.
- **`run-vulnerable-packages.ps1` no longer passes when it cannot read the scan report. May turn a passing gate red.** Output that was not valid JSON fell through to a text parser that matched nothing, so the gate printed PASS. It now prints `GATE COULD NOT RUN` with the raw output and exits 1. The text parser is gone: the scan always asks for `--format json`. Warnings on stderr are kept out of the parse.
- **`Test-SeatMapLive.ps1` restores the real Anvil role file.** A second snapshot, taken after the test had already overwritten the file, was written back over the correct one, which left a fixture in `.maestri/roles`.
- **`run-mutation.ps1` no longer reports an untouched file as "mutated outside changed files" because of one ignored mutant.** The scope check treated a file as filtered out only when every mutant was "Removed by mutate filter" or a compile error, so a file the mutate glob left out that also held a mutant another filter dropped first (`ignore-methods: ToString`, a disable comment) failed the gate with nothing in it tested. Once a file shows mutate-filter removals, every ignored mutant now counts as filtered; a tested mutant still puts it in scope, and a file with no mutate-filter removal still fails as before. Two `Test-RunMutation.ps1` cases (6b, 9b) pin both sides.
- **`install-gates.ps1` installs `Test-MutationTestSelection.ps1`**, the self-test for the static test selector. It was in the pack and in this repo's CI, but missing from the installer's list, so consumers got the selector without its self-test. **`install.ps1` renders `stryker-config.json` in a fixed key order**, and keys the repo already has keep their position: `Add-Member -Force` appended existing keys to the end and used a plain hashtable for new ones, so every reinstall showed a reordered file with the same values.
- **`_mutation-test-selection.ps1` reads C# 14 `extension` members correctly.** The member pattern was greedy, so it exported only the last letter of each name (`WordCount` became `t`), and a test class that reached the file only through such a member was not selected. It also read the whole file once one `extension` block was present; now it reads only the blocks, and falls back to the whole file when a block's end cannot be found. Generic extension methods (`Foo<T>(...)`) are still not recognised.
- **`run-jetbrains-inspectcode.ps1` inspects only the changed file, not every file with the same name.** The `--include` pattern was `**/Foo.cs`, so an unchanged `tests/B/Foo.cs` could fail the gate for a change in `src/A/Foo.cs`. The pattern is now the path relative to the solution's folder, which is what `jb` matches against; a file outside that folder keeps the name-only pattern.
- **`Resolve-BuildTarget` in `_gate-common.ps1` finds a lone project deeper than two folders.** With no solution and the only `.csproj` further down, the gates stopped with "no solution or project found". The deep search runs only when the shallow one finds nothing.
- **`install.ps1` and `install-gates.ps1` no longer report files they did not write.** Under `-WhatIf`, or after a declined `-Confirm`, the mirrored folders, `github-workflow.mdc`, the gate scripts, the config files and `.editorconfig` were listed as `SYNCED`, `ADDED`, `UPDATED` or `APPENDED`. They are now `WHATIF` or `SKIPPED`, and a missing `rules/pipeline` is only `MISSING`. `install.ps1` also skips `bin/` and `obj/` projects on Linux and macOS when it works out the target framework.
- **`install-gates.ps1 -Help` works without a target repo.** The parameter was mandatory, so PowerShell prompted for it before the help could print. A call without it now stops with `Target repo is required`.
- **`seat-map-selector.html` shows an error when a swap request fails.** A refused connection or a reply that was not JSON left the "Setting ..." message on screen.
- **`Test-SeatMapLive.ps1` tests the real `Save-SeatMapFile`** in its Windows PowerShell temp-file check instead of a copy defined in the test, and finds the `anvil` seat by id instead of assuming it is first in the map.

### Added

- **The Roslyn and complexity gates compile only the projects that own the target files.** `Invoke-AnalyzerBuild` in `_gate-common.ps1` runs an incremental solution build, so compile errors anywhere still fail the gate, then forces a compile of each owning project and reads the findings from that. Owners are the solution projects in the target's folder and every parent folder, plus any that name the file through `<Compile Include>`. It falls back to the full `--no-incremental` solution build for `-All`, a target outside the solution, an owner that cannot be determined, a failed step, or an owner with no proof that it compiled. The gates print which mode they used. `Test-ScopedAnalyzerBuild.ps1` compares both gates with the full-build versions.
- **Fixed: these two gates could pass a target they never compiled. May turn a passing gate red.** With `TreatWarningsAsErrors` on, a finding in one project failed it, and every project that references it was skipped; findings there were not reported and the gate exited 0. `run-cyclomatic-complexity.ps1 -Threshold 6` was the usual trigger, because any older method above 6 in a lower project was enough. Findings are now read as warnings, after a strict build has already checked that the code compiles.

- **`scripts/run-mutation.ps1`: the mutation gate, ported from LamuFlix.** A worktree-safe replacement for `dotnet stryker --since` that resolves the diff through `git merge-base`, maps changed files to their projects, writes one temporary Stryker config per project with `since` disabled, and evaluates each report itself. It exits 0/1/2 with `SKIPPED (scope-empty)` and `NOT APPLICABLE` as distinct exit-2 verdicts, refuses to report a pass when no report was produced, and writes `mutation-timing.json`. Artifact kills fail the gate: kills attributed to `*ArchitectureTests`, one test killing more than `gates.mutation.maxKillShare` percent of tested mutants (default 50, not applied below 20 tested), or one test spanning more than `gates.mutation.maxKillFileSpan` source files (default 15). See ADR 0028.
- **`scripts/new-mutation-receipt.ps1`**: measures one pushed commit and writes a committable receipt per project, including whether the test process actually loaded the mutated assembly.
- **`scripts/run-web-gates.ps1`**: the repo-owned frontend gate (`gates.web.enabled`), lint, `tsc --noEmit`, tests and build, `-All` to ignore the diff.
- **Four `harness.yml` keys under `gates.mutation`**: `maxKillShare` (50), `maxKillFileSpan` (15), `concurrency` (unset: half the runner's cores), and `exclusions`, the first map-typed key: project name to the reason printed with its `NOT APPLICABLE` verdict. `gates.mutation.runner` (`vstest`/`mtp`, unset by default) is what `install.ps1` renders into `stryker-config.json`.
- **`gates.mutation.killFileSpanExempt`**: a map from a test class's full name to the reason it is exempt from `maxKillFileSpan`, empty by default. An exempt test skips only the span rule; `maxKillShare` still applies to it. The gate output lists the exempt tests and the widest exempt span, and a blank reason is a configuration error.
- **`Test-RunMutation.ps1`**: a synthesised-fixture suite (47 cases) for the mutation gate, covering classification, scope, the artifact-kill rules, runner wiring and whole-project mode. It builds its own git repository and a stub `dotnet`, so it runs in this repo, which has no C# solution of its own.
- **The mutation gate selects test classes statically instead of running every test.** `scripts/_mutation-test-selection.ps1` is the reverse-reference closure from a project's changed files to the test classes that can reach them, and the gate hands it to Stryker as `test-case-filter`. Capturing per-test coverage is most of a mutation run's cost, and a narrowed run can only score lower than the full one, so a narrowed PASS is a real pass and a narrowed FAIL is settled before it is reported. Two `harness.yml` keys control it: `gates.mutation.testSelection` (`static` by default, `off` to run every eligible test) and `gates.mutation.testSelectionFallback` (`confirm` by default, which reruns only the narrowed run's surviving mutants against every eligible test with coverage analysis off; `full` reruns the whole project straight away). `scripts/run-mutation.ps1 -TestSelection` overrides the key for one run, a tracked `test-case-filter` turns the selection off, and `mutation-timing.json` now records the selection, the runs it made and which one gave the verdict. `Test-MutationTestSelection.ps1` is the new self-test for the parser and the selector.

### Changed

- **`run-gherkin-mutation.ps1` batches its baseline and mutation runs.** Scenarios are grouped into chunked `dotnet test` runs (baseline, then one mutated run with a per-scenario sentinel step) and results are matched back per scenario through TRX files. A scenario counts as killed in the batch only when a Failed result for that scenario shows its own sentinel step directly followed by Reqnroll's undefined trace line for that step and the failure message says no matching step definition was found (a sentinel step printed as skipped, done or error never counts), and everything else is checked one by one exactly as before. A leftover `*.feature.mutation.bak` backup stops the gate instead of being overwritten.
- **The analyzer gates start `git` once per file list, not once per file, when they check whether the last build can be reused.** The key they compute is the same. If `git` fails or returns an unexpected number of hashes, the gate builds again.
- **Claude hook commands answer plainly harmless calls without starting PowerShell.** The `guard`, `format-on-edit` and `gate-nudge` commands in `adapters/claude/settings.json` first source the new `hooks/quick-allow.sh` in the shell Claude Code has already opened. It can only allow a call, and only when bash 4+ runs it, the installed `.ps1` matches a stored SHA-256 and the payload has one plain shape; everything else goes to the same PowerShell hook. Changing one of the three hooks means updating its hashes there. `install.ps1` replaces the old commands on upgrade, so no hook runs twice. `hooks/Test-QuickAllow.ps1` covers it.
- **`format-on-edit.ps1` now runs `dotnet format whitespace` on the project folder instead of the whole project.** The project is still loaded where the fast mode could give another result: files with `#if`, a global config, or a build file that removes or lists its own `Compile` items or imports another file. It fixes whitespace only; `/verify` phase 8 now fixes style once with `dotnet format --include` when its check fails.
- **The `self-tests` CI job is split into six jobs that run at the same time.** Every step moved unchanged, and each job keeps the Ubuntu and Windows matrix, so the workflow takes about as long as its slowest group instead of the sum of all of them. If you require status checks by name, add the five new `PowerShell self-tests - ...` jobs.
- **The Roslyn and complexity gates reuse one analyzer build when the tree has not changed.** `Invoke-AnalyzerBuild` in `_gate-common.ps1` caches the last successful build's output in the worktree's git directory and reuses it on the next gate run. Any difference in the tree forces a rebuild, as does an entry older than 60 minutes. Set `HARNESS_ANALYZER_REUSE=0` to switch reuse off. `Test-AnalyzerBuildReuse.ps1` covers the contract and is registered in CI.

- **The `/verify` pipeline reuses its Phase 1 build in Phase 4 (InspectCode) and Phase 6 (property tests).** `run-property-tests.ps1` adds `-NoBuild`, passing `--no-build` to `dotnet test` and skipping its own build when the caller has just built the current code. `skills/verify/SKILL.md` passes `-NoBuild` to `run-jetbrains-inspectcode.ps1` (Phase 4) and `run-property-tests.ps1` (Phase 6) in the full-pipeline block only; standalone, refactor-gate, and post-edit runs omit the switch. `Test-PropertyGate.ps1` adds cases for `-NoBuild` on a fresh build and on missing `bin` folders (multi- and single-project, verifying exit 1).

- **The property gate builds every target test project once and runs their tests side by side.** `run-property-tests.ps1` still keeps one run and one result per project, but with two or more targets it now builds just those target projects through a temporary MSBuild project (`dotnet msbuild <file> -t:Restore`, then `-t:Build -m`), instead of restoring and building once per project. A failed shared build prints one line and falls back to today's serial `dotnet test` path, keeping the same verdict code. Otherwise each target runs `dotnet test <project> --no-build`, at most four at a time, with its own captured output and exit code, and the results print in target order. `Test-PropertyGate.ps1` covers the shared build, fallback, stale-build, failure, no-test and ordering cases, and is registered in CI and `install-gates.ps1`.

- **`run-web-gates.ps1` runs lint, `tsc --noEmit`, `test:run` and `build` in parallel by default**, capturing each step's output and printing it in order once all four finish, so every failure is named in one run; `-Serial` keeps the old one-at-a-time behaviour. `Test-WebGates.ps1` covers the parallel contract with fake steps.
- **Pipeline ceremony scales to ticket size: a `size:S` ticket gets a brief and a PR only.** S tickets (mechanical, at most 5 files) skip stages 2 to 5: no `spec.md`, `plan.md`, `tasks.md`, checklist, `DRAFTING_RECEIPT.md`, Gherkin, plan challenge, Gate 1 or grill session. The only artifacts are a short `specs/<feature>/brief.md` (at most 40 lines: what changes, closing bar, test plan) and the PR description. M and L keep the full flow. The `pipeline` skill gains a Size S path table; the `agent-pipeline` rule gains Size tiers; the `task` skill and `github-workflow` rule scope the mandatory grill to M and L. The speckit scripts have no S mode: `check-prerequisites.ps1 -RequireTasks` and `setup-tasks.ps1` still exit 1 without `plan.md`, so the skill says not to call them on S. Ported from LamuFlix (DEV-474).

- **YouTrack intake uses `YOUTRACK_API_URL` and `YOUTRACK_API_KEY`.** Ported from LamuFlix: the task script, installed task skill and workflow rule, setup instructions, configuration example, and regression fixtures now use the same variable names. Existing environment-based setups must rename `YOUTRACK_URL` and `YOUTRACK_TOKEN`; the DPAPI token file path and process/file/User-scope resolution order are unchanged.

- **The no-comments rule names the three exemptions it actually has.** `coding-conventions.mdc` allowed only AAA test headers, while the consumer repos carrying this harness had added two more: a stated reason on an intentionally empty block, and narrowly scoped warning suppressions (`#pragma warning disable`/`restore` pairs, `// ReSharper disable once …`) justified on the same line. Both are exemptions a reviewer would grant anyway, and a rule that does not name them pushes an agent to either delete the justification or write it somewhere worse. The rule, `skills/testing/SKILL.md`, and the Codex/Claude digests of the non-negotiables now list all three. Ported from LamuFlix, whose local rule already said this and which lost the wording on reinstall because the rule is harness-owned.

- **The mutation gate is invoked as `pwsh -NoProfile -File ./scripts/run-mutation.ps1`**, not `dotnet stryker --since:$(git merge-base HEAD origin/main)`, in the architect and verify skills, the architect-gate rule, the `mutation-analyst` and `gate-runner` agents, and the consumer `CLAUDE.md`/`AGENTS.md`. Stryker's `--since` filter measures nothing from a linked worktree, so an unscoped pipeline run could score another branch's code. Ported from LamuFlix.
- **`install.ps1` merges into `stryker-config.json` instead of rebuilding it.** Only the keys the harness owns are rendered; `test-runner`, `ignore-methods`, `solution`, `project` and anything the team added survive a reinstall. The old behaviour deleted `test-runner` on every run, which left the mutation gate reporting `GATE NOT WIRED` for a gate that had been wired the day before.
- **The shipped `stryker-config.json` and `dotnet-tools.json` templates move to Stryker 5.0.0 and ReSharper 2026.1.5.2**, and the Stryker template now names its runner (`vstest`) and sets `additional-timeout: 30000`.
- **The shipped `dotnet-tools.json` template moves to Stryker 5.2.0.** 5.0.0 ignores `test-case-filter` with the `mtp` runner, so a narrowed mutation run still ran every test; 5.2.0 honours the filter. Repositories that already have `.config/dotnet-tools.json` keep their version, because `install-gates.ps1` skips an existing file: set `dotnet-stryker` to 5.2.0 there by hand and run `dotnet tool restore`.

### Fixed

- **`harness.yml` accepts an explicitly written `null` for any non-map key**, so `gates.mutation.concurrency: null` and `gates.mutation.runner: null` read as unset instead of failing the integer parser.

- **ship-review no longer makes the consuming clone shallow.** The `origin/main` refresh in `_Get-ShipReviewRebaseDelta.ps1` (and the matching SKILL.md and ADR 0014 wording) dropped `--depth=1`. In a full clone that flag wrote `.git/shallow` at the fetched tip, hiding the history `git merge-base HEAD origin/main` needs and making later pulls fail with `refusing to merge unrelated histories`. Freshness is still established by the forced fetch plus the `ls-remote` tip check.
- **Stryker diffs against the branch fork point.** Every unscoped pipeline invocation (architect, verify, architect-gate rule, gate-runner and mutation-analyst agents, consumer CLAUDE.md/AGENTS.md) now passes `--since:$(git merge-base HEAD origin/main)`, and the rendered `stryker-config.json` sets `since.target` to `origin/<baseBranch>`. A local `main` goes stale and a moving `origin/main` pulls in upstream churn; neither is the branch's own change set. Ported from LamuFlix.
- **`gates.web.enabled` is a known `harness.yml` key** (default `false`), for a repo-owned web gate script. A consumer that set it failed every gate with `unknown key` after a reinstall. Ported from LamuFlix.
- **`rebase-task-branch.ps1` ignores untracked files** in its clean-tree check (`--untracked-files=no`). A rebase can't lose them and git stops if one would be overwritten; local notes no longer block a rebase. Ported from LamuFlix.
- **`Test-SecretScan.ps1` builds its fake PEM header and DB password from parts**, so repository secret scanners (gitleaks) don't flag the test fixture itself. Ported from LamuFlix.
- **YouTrack permanent tokens may start with `perm-`** as well as `perm:` (`get-task.ps1` validation and the secret-scan pattern).

## [0.7.1] — 2026-09-20

### Changed

- **Remove the open-PR dependency/file-overlap guard from ship-review rebase-delta self-tests (PR-overlap-guard).** Multiple concurrent PRs may touch the same paths; origin/main base, freshness, discriminated transport, and artifact consumer checks remain. See ADR 0027.

## [0.7.0] — 2026-09-13

### Fixed

- **`pr-review` helper review render is a three-line inline body with one `## Not inline` section (DEV-176).** Evidence stays in the fingerprint and out of the post. `fix`, `suggestion`, and `body` do not split substance. Over-cap (>500) `summary`/`failure_scenario`/`fix` fails validation naming file and field. Markdown fallback matches the payload, including empty/null/CRLF/Unicode cases.
- **`/address-pr-review` pin no longer aborts on local remediation HEAD movement (DEV-185).** The pin is the remote head SHA. Local HEAD advancing during `/remediate` is expected. Re-check the remote SHA before writes and push; abort if the remote head moved. Push only a fast-forward; never force.
- **`Test-InstallArtifacts` legacy scalar tier diagnostics fixed (DEV-186).**
- **Rule stems are escaped before grep matching, and skill-load reachability is guarded in lint-harness CI (DEV-191).**
- **`Test-InstallArtifacts` assertions pin the exact scoped pipeline filenames and `**/*.cs` paths (DEV-192).**
- **Exit-2 opt-out classification is reconciled, the exit-2 split is completed at echo sites, and a Phase 4 InspectCode remediation path is documented (DEV-193, DEV-199).**
- **The route deviation log guidance is retired (DEV-106).**
- **Harness gate greps are case-insensitive with a file-existence guard (DEV-212).**
- **Focused coverage proves CI fails when skip count is nonzero (DEV-189).**
- **`Get-GitHubTask` splits `gh` stderr from stdout, with redact-order diagnostics and a boundary-straddling redact test (DEV-208).**

### Added

- **`/pr-review` reviews a PR you did not author and publishes one `COMMENT` review (DEV-114).** User-invocable supporting skill, not a pipeline stage: pin via `-Resolve`, run `/code-review` on the pinned diff, publish through `-Validate` → `-Dedupe` → `-BuildPayload` → `-Preflight` → `-Post`. A moved head aborts before any GitHub write. A declined diff reports locally and posts nothing.
- **Code-review findings artifact contract written down (DEV-177).**
- **PR review helper hardened around its workspace seam (DEV-112, DEV-115, DEV-116, DEV-117, DEV-190).** Seam split, lock proven via competing Post children, skip reporting recorded and gated, `review-threads.json` usable as a `-Dedupe` prior, and dedupe identity/marker parsing made observable.
- **Context-floor regression guardrail (DEV-120, DEV-203).** A durable workflow pointer and a porcelain guard protect the measured baseline.
- **YouTrack provider for tracker-neutral task intake (DEV-110).** `harness.yml` gains a configurable `tracker`; `get-task.ps1` reads tasks over YouTrack REST using `YOUTRACK_URL` and `YOUTRACK_TOKEN`, sent only as a Bearer header.
- **Post-merge smoke runbook for code-review refusal and C# paths (DEV-205).**
- **Opt-in DPAPI-encrypted file for `YOUTRACK_TOKEN` storage on Windows (DEV-206).**
- **File-read secret scan gains a warn-only mode plus a gitleaks permission rule (DEV-207).**
- **Lint gate asserts skill index Read targets exist (DEV-194).**
- **`/code-review` accepts an explicit diff range (DEV-184).** Range validation happens before Step 1, caller literals are pinned, and the transport into the `/code-review` invocation prompt is documented.

### Changed

- **Progressive disclosure applied across the code-review process skill, large reference skills, and always-on descriptions (DEV-122, DEV-123, DEV-124, DEV-125).** Duplicate derived context is removed from review and ship-review fan-out, and the pre-pass artifact handoff wording is clarified.
- **Both grill skills now checkpoint-and-compact after a durable conclusion (DEV-126).** After each confirmed decision, `/grilling` and `/grill-with-docs` append the full decision exchange to a conclusions artifact, then treat that write as the license for the host to summarize the resolved branch. Each question carries a recommendation with implications. Pre-grill reconnaissance may read deferred format files (`CONTEXT-FORMAT.md`, `ADR-FORMAT.md`) as facts, not decisions.
- **Diagnosing-bugs companions are trimmed and verify retries compacted (DEV-127).**
- **Tier 1 pipeline rules are scoped via globs and skill-load paths, with stale import-count comments fixed (DEV-121).**
- **`/code-review` is scoped to C# and refuses diffs with no compiled code (DEV-113).** See ADR 0022.
- **Codex `AGENTS.md` distillation is refreshed from the canonical pipeline rules, including the Gherkin adoption predicate (DEV-195, DEV-200, DEV-202).**

## [0.6.0] — 2026-09-02

### Added

- **`/address-pr-review` is now stage 11 (DEV-109).** It processes external feedback on this branch's open PR: comments are untrusted data, findings are grouped by root cause, and one approval table is required before any write. Approved groups go to `/remediate`; `--dry-run` stops at approval with zero writes.
- **/ship-review correctness lane is now scoped to the rebase delta.** It invokes `/code-review` on the delta (stage-9-cleared commit to rebased head) instead of a bare `code-reviewer` pass. Empty deltas now record a named confirmation, avoiding `/code-review` which fails closed on empty diffs. Documented in ADR 0014.
- **/code-review is now a gated stage 9.** It now fails closed on missing loop terms (e.g., missing brief.md context or ambiguous briefs), accepts an explicit diff range, and routes above-bar findings to `/remediate`. Below-bar and out-of-scope findings are now managed as follow-up issues.

## [0.5.0] — 2026-08-11

### Added

- **A deterministic, retry-safe PR review publisher.** The new `pr-review` skill
  accepts findings that another workflow has already decided, validates and
  deduplicates them, pins publication to one base/head pair, and submits one
  batched GitHub `COMMENT` review. Its PowerShell helper and JSON schema contain
  publishing mechanics only—no review methodology or convergence protocol—and
  are exercised against a fake `gh` on both Windows and Linux.
- **Cursor hooks now emit explicit JSON decisions.** The shared hook scripts gain
  Cursor output contracts so `preToolUse`, `beforeSubmitPrompt`,
  `beforeReadFile`, and `postToolUse` return the event-specific JSON Cursor
  expects. The credential scanner and gate nudge stay advisory on Cursor instead
  of blocking prompt submission or completed edits.

## [0.4.1] — 2026-08-08

### Fixed

- **`rebase-task-branch.ps1` no longer force-pushes on a first push.** The rebase
  helper passed `--force-with-lease` unconditionally — both on the `-Push` it ran
  and in the push command it printed — so a task branch that had never been pushed
  advertised a force even though no remote ref existed to overwrite. On that common
  path (straight after `new-task-branch.ps1`) the force was pointless and tripped
  force-push guards, so the documented rebase-then-PR flow failed on first use. The
  helper now forces only when the remote task ref already exists **and** the rebase
  left local history diverged from it; a first push, and a re-push that
  fast-forwards, are plain `--set-upstream` pushes.
- **`rebase-task-branch.ps1` refuses to force over a remote task branch that
  advanced independently.** When another actor had pushed a commit this checkout
  never had, the helper's own `git fetch` moved the remote-tracking ref onto that
  commit, so an implicit `--force-with-lease` still succeeded and silently deleted
  it. The guard is containment-based: the remote tip must be an ancestor of this
  checkout's pre-rebase local HEAD (`git merge-base --is-ancestor`), not a
  change-detection check against the remote-tracking ref (which is only a fetch
  cache a prior IDE auto-fetch or manual `git fetch` can already pollute). Refuses
  with reconcile guidance when the tip is not in local history — forcing only over
  history this checkout already contained. The force uses an explicit
  `--force-with-lease=<ref>:<validated-sha>` pin (both when pushing and in the
  printed guidance) so a fetch after the command is emitted cannot widen the lease
  onto a peer commit.
- **Gate discovery ignores nested checkouts.** A git worktree inside the repo —
  `.claude/worktrees/<name>/` from Claude Code's agent isolation, or any
  `*.worktrees/` root — had its `.csproj`, `Directory.Build.props`, and
  `.editorconfig` files discovered as part of the outer repo, mixing one branch's
  files into another's gate results. `new-task-branch.ps1` already refuses to
  create such a worktree; the gates now exclude them defensively too, through a
  single shared `Test-HarnessExcludedPath` used by every recursive discovery site
  in the pack: the five project/config sites, solution discovery
  (`Resolve-Solution`), and feature-file discovery (`run-gherkin-mutation.ps1`).
  The exclusion is evaluated relative to the repo root, so a task worktree under
  `<repo>.worktrees/<task>` keeps discovering its own files while nested
  checkouts below it stay excluded. A worktree found inside the repo is also
  warned about once per run rather than staying silent.

## [0.4.0] — 2026-08-08

### Added

- The `guard.ps1` PreToolUse hook now blocks **deleting a protected branch via
  push**, closing a gap where only force-pushes were caught. A delete is refused
  whether expressed as `--delete`/`-d` (including any unique abbreviation Git
  accepts — `--de` through `--delete` — and clustered forms such as `-fd`) or as
  an empty-source `:dst` refspec (`git push origin :main`, `:refs/heads/main`,
  `+:main`). Detection is per-refspec, so deleting a task branch alongside a
  plain push to a protected branch in one command is still allowed, as are
  fast-forward pushes, `--no-delete`, and `--dry-run`.

### Breaking

- **Solution resolution now requires a unique repo-root candidate when multiple
  solutions exist.** A repo with solutions only at depth > 0 and no unique
  root-level `.sln`/`.slnx` (e.g. `src/App.sln` + `tools/Other.sln`) previously
  built `src/App.sln` silently in the analyzer and complexity gates; it now
  refuses with remediation. Fix: `solution: src/App.sln` in `harness.yml`.

### Fixed

- **All gates and callers now use one solution resolver (`Resolve-Solution`).**
  Three functions previously resolved solutions independently with different
  policies. `Resolve-BuildTarget` picked the shallowest candidate silently;
  `Get-TestProjects` refused on ambiguity; `Get-HarnessConfig` refused on
  ambiguity eagerly at config load, breaking `new-task-branch.ps1` and
  `install.ps1` in any repo with multiple solutions and no `solution:` set —
  even though neither command needs a solution.
- **`solution:` in `harness.yml` is now honoured by every gate.** The analyzer,
  complexity, and InspectCode gates previously ignored it, using their own
  discovery instead.
- **Candidate scans now exclude `bin/`, `obj/`, `node_modules/`, and
  `artifacts/` everywhere.** `Get-HarnessConfig`'s glob previously lacked this
  filter, so a stale `.sln` copied into `artifacts/` could trip it.

## [0.3.0] — 2026-08-07

### Breaking

- **Agent tier configuration is now nested by `model` and `effort`.** The old
  scalar Claude and Cursor keys are intentionally rejected instead of silently
  preserving inert configuration. Migrate this:

  ```yaml
  agents:
    tiers:
      fast:
        claude: inherit
        cursor: auto
  ```

  to this:

  ```yaml
  agents:
    tiers:
      fast:
        claude:
          model: claude-haiku-4-5-20251001
          effort: low
        cursor:
          model: gpt-5.6-luna
          effort: low
        codex:
          model: gpt-5.6-terra
          effort: low
  ```

  To undo the new cheap-model default for any host, set both of that host's
  fields to `inherit`.

### Added

- Seven tiered named agents now install in every host's native discovery format:
  `.claude/agents/*.md`, `.cursor/agents/*.md`, and `.codex/agents/*.toml`.
- `code-scout` handles bounded read-only searches whose conclusion is much
  smaller than their input.
- `edit-applier` handles one fully specified mechanical edit over an exclusive
  file set, with a stop-and-report contract for ambiguity or partial work.
- An always-on cost-aware delegation rule governs cheap mid-task errands, the
  cases that stay inline, semantic-verdict prohibitions, and one-strike fallback.

### Changed

- `fast` profiles default to verified cheaper models at low effort on Claude
  Code, Cursor, and Codex. `balanced` and `deep` continue to inherit.
- Read-only profiles render native controls per host: Claude Code plan mode,
  Cursor `readonly`, and Codex's read-only sandbox.
- Generated agents use marker-based per-file ownership. Reinstallations refresh
  marked files, preserve unrelated agents, report unmarked same-name collisions,
  and adopt only byte-exact 0.2.0 Claude profiles during migration.
- Codex skill invocations inside generated agent instructions use `$name` syntax.

## [0.2.0] — 2026-08-05

Everything here came from installing `0.1.0` into two real projects. The fixture
had proved the gates against code written to be caught by them; the first
contact with repositories that already had history, a `CLAUDE.md`, and more than
one test assembly found every defect listed below, none of which the fixture
could have surfaced.

### Breaking

The number stays below 1.0, but read this section before upgrading: **a caller
that treats any non-zero exit as failure will break.**

No gate reports FAIL on code it previously passed. What changed is that gates
which verified *nothing* now say so — exit `2` instead of a claimed pass — and
one scan that examined nothing now exits `1`. Whether that is "major" depends
entirely on how you consume the exit codes, so it is written out rather than
argued about: if your pipeline fails on non-zero, this release breaks it until
you handle `2`.

- **A gate with nothing to verify now exits `2` (SKIPPED), not `0`.** The three
  diff-scoped gates returned `0` when no `.cs` file had changed, so the first
  run after an install reported green over a codebase no gate had read. Every
  document in this repo already said 2 was the answer; only the code disagreed.
  **A caller treating any non-zero result as failure will now see routine no-op
  runs as failures** — read `2` as "verified nothing" and re-run with `-All`
  when verification is what you want.
- **The property gate runs one test project per invocation.** It used to run the
  whole solution and classify the interleaved output, which cannot distinguish
  "this assembly had no matching tests" from "that assembly died before
  reporting". Costs one `dotnet test` per test project.
- **`run-property-tests.ps1 -Project` no longer accepts a solution.** Name a
  `.csproj`, or omit it to run every discovered test project.
- **A vulnerable-package scan that enumerated no projects exits `1`**, not `0`
  with "no vulnerable packages".

### Fixed

- Property tests were reported as SKIPPED on any solution with more than one
  test assembly — the ordinary shape of a .NET solution, so the gate was
  effectively dead for most consumers
- `CLAUDE.md` `@imports` were never installed into a repo that already had a
  `CLAUDE.md`, so **no harness rule loaded on Claude Code at all** — silently,
  because a missing import is indistinguishable from a quiet rule
- The constitution was documented as rendered by `install.ps1` and was rendered
  by nothing
- `.specify/extensions.yml` was overwritten unconditionally, silently disabling
  any registered Spec Kit extension
- The `after_refactor` hook could never fire — Spec Kit emits no such event
- The Gherkin mutation gate crashed on the last scenario of every feature file,
  ran tests without rebuilding the mutated feature, and counted a failed run as
  a killed mutant
- The vulnerable-package gate crashed on any solution containing a project with
  no advisories, hiding 44 live advisories across two projects
- `install.ps1` crashed on the upgrade path when `harness.yml` had no version
  stamp
- Gates never found `.editorconfig` on Linux or macOS
- `/code-review`'s position in the pipeline, the failure-routing table, and the
  human-gate time budgets, all lost when the harness was extracted

### Added

- Five self-test suites — secret scanning, the Spec Kit coupling, the installed
  artifacts, the Gherkin mutation logic and the gate exit contract — bringing the
  total to eight. Each was verified to fail against the code it replaced, because
  a test written after the fix proves only that the fix is self-consistent
- An acceptance-test fixture proving the Gherkin mutation gate in both
  directions, retiring one of the two stated limitations
- `AVAILABLE` install status for templates that ship but are deliberately not
  copied

## [0.1.0] — 2026-07-31

First release. Extracted from a private, gitignored Cursor setup and generalised
to run on both Cursor and Claude Code with no paid service.

### The pipeline
- 11 stages from issue to PR, with three human approval gates
- Mandatory `/grill-with-docs` alignment before any spec is written
- Chains into [Spec Kit](https://github.com/github/spec-kit) `0.8.14` via a
  15-line `extensions.yml` — the entire coupling

### The gates
Six checks, all running locally after `dotnet tool restore`, none needing an
account:

| Gate | Default |
|---|---|
| Roslyn analyzers, incl. the security families | warning+ |
| Cyclomatic complexity | ≤ 15 implementing, ≤ 6 at refactor |
| InspectCode inspections and duplication | zero on changed files |
| Mutation score | ≥ 80% |
| Property tests | required for pure logic |
| Vulnerable packages | zero, incl. transitive |

- **Exit contract: 0 = pass, 1 = fail, 2 = SKIPPED.** A gate that verified
  nothing reports 2 and is never folded into a green verdict.
- `AnalysisMode=All` enables CA2100 / CA3xxx / CA5xxx, which are off by default —
  this is what replaces the local half of a hosted static-analysis service.
- A gate whose analyzer is not wired exits 1 with remediation rather than
  reporting a pass it did not earn.

### Configuration
- `harness.yml` is the entire config surface; thresholds live there and are
  rendered into `CodeMetricsConfig.txt`, `stryker-config.json`, the
  `.editorconfig` severities, and the constitution's Verification Gates article
- Parsed by a strict subset reader — **unknown keys are a hard error**, so a
  typo cannot silently revert a threshold to its default

### Both platforms
- 25 skills and 5 agents in `.claude/`, read natively by Cursor and Claude Code
- Vendored .NET rules load by glob on both: `globs:` for Cursor,
  generated `paths:` for Claude Code
- Only five files differ between platforms — the adapters

### Verification
- `fixtures/BadCode` carries one deliberate violation per gate; CI asserts every
  gate exits non-zero on the broken state and zero on the fixed one
- Self-tests for the guard hook (23 checks) and the config parser (14 checks)
- The guard's suite includes the escaped-quote payload that defeats a
  `grep`-based hook

### Known limitations
- The vulnerable-package gate is proven against a canned advisory document, not
  a real CVE — see `fixtures/BadCode/README.md`
- Gherkin mutation has no fixture; acceptance tests are opt-in and the gate
  reports SKIPPED when no `.feature` files exist
- Agent frontmatter carries `readonly:` (Cursor) and `tools:` (Claude Code);
  neither platform documents ignoring the other's key. See the pre-publish
  checklist in `CONTRIBUTING.md`

[0.1.0]: https://github.com/lamuniercosta/dotnet-agent-harness/releases/tag/v0.1.0
[0.2.0]: https://github.com/lamuniercosta/dotnet-agent-harness/releases/tag/v0.2.0
[0.3.0]: https://github.com/lamuniercosta/dotnet-agent-harness/releases/tag/v0.3.0
[0.4.0]: https://github.com/lamuniercosta/dotnet-agent-harness/releases/tag/v0.4.0
[0.4.1]: https://github.com/lamuniercosta/dotnet-agent-harness/releases/tag/v0.4.1
[Unreleased]: https://github.com/lamuniercosta/dotnet-agent-harness/compare/v0.7.1...HEAD
[0.7.1]: https://github.com/lamuniercosta/dotnet-agent-harness/releases/tag/v0.7.1
[0.7.0]: https://github.com/lamuniercosta/dotnet-agent-harness/releases/tag/v0.7.0
[0.6.0]: https://github.com/lamuniercosta/dotnet-agent-harness/releases/tag/v0.6.0
[0.5.0]: https://github.com/lamuniercosta/dotnet-agent-harness/compare/v0.4.1...v0.5.0
