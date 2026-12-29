# Development instructions

This repository uses **dotnet-agent-harness**. The pipeline, gates, and conventions
below are enforced by scripts, not by good intentions.

Codex reads this file natively from the repository root. Unlike the Cursor and
Claude Code adapters, it **imports nothing** — Codex has no `@import`, so the
three always-on rules are distilled here rather than referenced. The eight
scoped rules load through skill invocation (and, on Cursor/Claude, glob/`paths`
matching). `.cursor/rules/*.mdc` is the canonical source for each; if this file
and those ever disagree, those files are the source and this one is stale —
say so rather than picking one silently.

Read [Limitations under Codex](#limitations-under-codex) before your first
session. Project hooks must be reviewed before their safety nets run.

## Non-negotiables

- `TimeProvider` for time, injected seeded `Random` for randomness. `DateTime.Now`
  is in `BannedSymbols.txt` and **fails the build** (RS0030 is an error).
- A surviving mutant is a missing test. Fix the test, never the threshold.
- Match the repo's existing architecture, assertion library, and mocking library.
  Introducing a second one is a defect.
- No explanatory comments. Only three exemptions are permitted: AAA test headers
  (`// arrange` / `// act` / `// assert`), a stated reason on an intentionally empty
  block, and narrowly scoped warning suppressions (`#pragma warning disable`/`restore`
  pairs, `// ReSharper disable once …`) with a brief justification on the same line.
- Never mock the data-access driver for behaviour that depends on real query
  translation or serialisation — use Testcontainers.
- Never hardcode a threshold, and never edit a generated file — the next install
  overwrites it.
- Never lower a gate threshold to make a gate pass. That is the one move the
  pipeline exists to prevent.

## Cost-aware delegation

Agent tiers reflect the cost of a silent miss, not apparent difficulty. Use a
`fast` named agent for a cheap errand only when all four conditions hold:

1. You need a compact answer, not source material you will quote, edit, or
   reason over line by line.
2. The material to inspect is much larger than the returned answer.
3. The brief is short and complete without replaying accumulated conversation.
4. The work is one-shot and should not need clarification.

Keep the work inline when you need the contents afterward, the brief transfers
substantial context, trusting the result requires re-reading the source, or one
tool call answers the question. The governing asymmetry is: **delegate
conclusions; keep required content inline.** There is no numeric threshold.

A cheap errand may gather evidence for a verdict you will make, but may not make
semantic verdicts, feed a human gate, or perform unspecified writes. It also may
not feed a grilling session in progress — that follows from the four conditions,
not from an exception to them: a fact put to a live interrogation is material you
reason over to form the next question (1), and its brief cannot be complete
without replaying the conversation so far (3). One carve-out: a single
reconnaissance pass before the first question, where no conversation exists yet
to replay. That pass includes reading deferred format files (`CONTEXT-FORMAT.md`,
`ADR-FORMAT.md`); those are facts, not decisions. A mid-grill lull is not a new
pre-grill pass. `gate-runner`
has one mechanical exception: it may translate a reported command and exit code
into `Pass`, `Failure`, `Skipped`, `Opt-out`, or `Could not run`; it may not dismiss
findings, judge equivalent mutants, or overrule tool evidence.

- **No unspecified writes.** If any part of an edit still needs deciding, keep it
  with the parent.

Delegate a writable errand to `edit-applier` only when the brief gives one exact
transformation, an explicit file set, and an objective check. Those files belong
exclusively to the errand until it returns. Do not edit them concurrently, and
parallel writable errands must have disjoint file sets. Review the diff afterward.
If partial edits already exist, review the current diff and continue from it; do
not roll back automatically.

### One strike

If an errand returns ambiguity, a partial answer, or a result you cannot trust,
finish it inline and do not re-brief the cheap agent.

## Documentation sources

When a question turns on a specific API's surface or semantics, query the MCP
documentation servers rather than answering from memory or a web search:

- **microsoft-learn** — .NET/C#, ASP.NET Core, Azure (Functions, Service Bus, Blob
  Storage, Entra, Key Vault, App Insights), MSBuild, Roslyn `CA*`/`IDE*` rules.
  Microsoft Learn always wins on a Microsoft or Azure topic.
- **context7** — everything else: MongoDB C# driver, Polly, xUnit, FsCheck,
  Reqnroll, NSubstitute, Testcontainers, WireMock.NET, Stryker.NET, k6.

Cite the source when a doc answer drives a decision. Skip the lookup when
refactoring working code or discussing design in the abstract.

These servers are registered in `.codex/config.toml`. See
[Limitations under Codex](#limitations-under-codex) — they load only once you
have trusted the project.

## Verification commands

```powershell
./scripts/run-roslyn-analyzers.ps1          # CA/IDE/VSTHRD + the security families
./scripts/run-cyclomatic-complexity.ps1     # tightened at the refactor gate
./scripts/run-jetbrains-inspectcode.ps1     # a different engine; catches duplication
./scripts/run-property-tests.ps1
./scripts/run-vulnerable-packages.ps1
dotnet test
pwsh -NoProfile -File ./scripts/run-mutation.ps1            # minutes-expensive; pre-PR only (Stryker's --since is unusable from worktrees)
```

The three analyzer gates — `run-roslyn-analyzers.ps1`,
`run-cyclomatic-complexity.ps1`, `run-jetbrains-inspectcode.ps1` — take
`-BaseRef`, `-Files "a.cs","b.cs"`, and `-All`; with no args they analyse the
files changed against the base branch. The rest take their own parameters
(`run-vulnerable-packages.ps1`: `-Severity`, `-IncludeTransitive`;
`run-property-tests.ps1`: `-Project`, `-Category`) and **error out on `-All`**.
Every script accepts `-Help`; ask it rather than assuming a flag.

**Exit 0 = pass, 1 = fail, 2 = SKIPPED or OPT-OUT.**
SKIPPED (scope-empty) is blocking and never green; OPT-OUT (gate disabled in harness.yml) is non-blocking `SKIP`, reported as `SKIP` not PASS. `run-mutation.ps1` also returns 2 as **NOT APPLICABLE** when every changed project is listed in `harness.yml` `gates.mutation.exclusions`; that is non-blocking too, reported as N/A and never as PASS.

**A gate that could not run has not passed.** The scripts enforce this themselves:
if the analyzer they depend on is not wired, they exit 1 with remediation rather
than reporting a pass they did not earn. Report an unrunnable gate as `Could not
run`; reserve `SKIPPED`/`SKIP` on exit 2 — `SKIPPED` is blocking and never green; `SKIP` is a non-blocking opt-out. Never fold `SKIPPED`, `SKIP`, or `Could not run` into a green verdict, and
never substitute plain `dotnet build`.

### Running the gates under `codex exec`

The gate scripts are plain PowerShell with no editor coupling, so they run
unchanged non-interactively. This invocation is verified:

```powershell
codex exec --sandbox danger-full-access -C <repo> "Run exactly: pwsh -NoProfile -File ./scripts/run-roslyn-analyzers.ps1 ; then report ONLY the numeric exit code. Change nothing."
```

Ask for the **numeric exit code** explicitly. Left to its own phrasing the agent
narrates a verdict, and on one observed run it reported a Windows error number as
though it were the script's exit code. The contract above is 0/1/2 — trust that,
not the prose.

#### Windows: the sandbox cannot spawn a Store-installed pwsh

`--sandbox read-only` and `workspace-write` use a Windows restricted-token
sandbox that **cannot launch `pwsh.exe` when PowerShell 7 came from the Microsoft
Store**, which is where `winget install Microsoft.PowerShell` puts it by default.
It fails before the script runs, with `CreateProcessAsUserW failed: 5` (access
denied) or `: 2` (not found) — never a gate result.

The sandbox itself is fine; it is the WindowsApps package that cannot be spawned.
Verified with `codex sandbox` (which runs a command with no agent turn):

```powershell
codex sandbox git --version                              # works
codex sandbox powershell -NoProfile -Command "exit 3"    # works, exit code 3 propagates
codex sandbox pwsh -NoProfile -Command "exit 3"          # CreateProcessAsUserW failed
```

Two ways out, best first:

1. **Install PowerShell 7 from the MSI** rather than the Store, so `pwsh.exe`
   lands in `C:\Program Files\PowerShell\7` as an ordinary executable. Ordinary
   executables spawn fine under the sandbox, as `git` and `powershell` above show.
   This is the inference the evidence supports; it has not been tested here.
2. **`--sandbox danger-full-access`**, which is what the verified invocation uses.
   It runs the command with **no sandbox at all** — acceptable for a read-only
   gate run in a repo you trust, and not something to leave as your default.

Do not fall back to Windows PowerShell 5 (`powershell.exe`) to dodge this. It
spawns, but the gate scripts target PowerShell 7 and a green result from the
wrong interpreter is worse than a failure to launch.

Anything that must write (`dotnet test`, `dotnet stryker`) needs at least
`workspace-write`.

## Workflow

The harness pipeline runs in fixed order. In Codex, use the matching harness skill when
available (`$name`, or implicit activation from a matching request); otherwise carry out
the phase directly — see [Limitations](#limitations-under-codex).

0. **Task intake** — tracker-neutral `$task <id>`: read the configured tracker task (`github`, `youtrack`, or `none`) and create the branch
1. **Alignment (MANDATORY)** (`/grill-with-docs`) — settle vocabulary and assumptions in `CONTEXT.md` + ADRs before any
   spec. Non-negotiable on M and L tickets; a spec written before the grill encodes the wrong nouns. A `size:S` ticket
   skips stages 2 to 5 and the grill: it gets a short `specs/<feature>/brief.md` (at most 40 lines) and the PR description only
2. **Formal spec** — `/speckit-specify` through `/speckit-analyze`
3. **Human gate 1** — approve spec, plan, tasks
4. **Gherkin** *(OPTIONAL — opt-in)* — `/gherkin` → `acceptance/*.feature`. Skip Gherkin and Human gate 2 unless the user asks for them or `specs/<feature>/acceptance/*.feature` already exists; unit and integration tests remain required regardless
5. **Human gate 2** *(only if Gherkin ran)* — spot-check Gherkin before implementation
6. **Implement** — TDD optional; unit + integration tests must pass
7. **Refactor** — `/refactor`
8. **Architect** — `/architect`
9. **Code review** *(gated)* — `/code-review`; above-bar findings → `/remediate` → re-review (later rounds pass `Explicit diff range: ROUND_BASE...HEAD` three-dot, merge-base). The common `Explicit diff range:` transport rejects two-dot ranges so a dropped-dot typo fails closed. A no-C# refusal is **out of scope for this skill**, not a failed review, and does not route to `/remediate`
10. **Ship** — rebase → `/ship-review` (stage-10 post-rebase correctness lane uses the discriminated `Explicit ship-review rebase-delta range: <stage-9-cleared>..HEAD` two-dot filtered delta — patch-id / `git range-diff` between `old_base..stage-9-cleared` and `new_base..HEAD`, excluding already-cleared feature work and upstream churn; empty delta is a named confirmation, not a skipped lane) → open the PR
11. **Address PR review** *(conditional)* — `/address-pr-review` when external feedback arrives
12. **Merge** — *human gate 3*

Never skip the grill on an M or L ticket, and never route a failing gate to lowering its threshold.

`/code-review` is C#-evidence only. A diff with no `.cs` files is **out of scope for this skill** — a normal outcome, not a failed review — and does not fall back to a generic reviewer. Prose, markdown, scripts, and config use this repo's deterministic gates (`./scripts/run-*.ps1`) plus human reading. Axis reviewers **Report findings meeting the evidence threshold, up to 15** and say so if any evidence-backed findings were cut.

Callers transport ordinary scoped reviews as the single-line field `Explicit diff range: <fixed-point>...HEAD` (three-dot, merge-base). The right side is always `HEAD`. That common field rejects two-dot ranges so a dropped-dot `ROUND_BASE..HEAD` typo fails closed (**Could not run** / **NEEDS FIXES**) before fan-out. Stage-10 `/ship-review` after rebase uses the discriminated ship-review-only field `Explicit ship-review rebase-delta range: <stage-9-cleared>..HEAD` (two-dot, patch-id-filtered / `git range-diff` between `old_base..stage-9-cleared` and `new_base..HEAD`, excluding already-cleared feature work and upstream churn). Empty and non-empty ship-review deltas use the same filtered comparison; an empty delta is a named confirmation, not a skipped lane. Malformed, unresolved, empty, or head-mismatched ranges fail closed before fan-out.

`/code-review` and `/ship-review` have no numeric gate, unlike Implement/Refactor/Architect — they must be given a stop condition explicitly, in `brief.md`, before Stage 6 (Implement):

1. **A closing bar.** Which severities block — e.g. Critical/High *with a concrete failure scenario*.
2. **A frozen, countable scope**, ending with "anything else is a follow-up issue, not a finding in this round."
3. **A round cap** (two, by default) — two rounds (initial pass + one fix-and-re-run).

The closing bar and frozen scope decide which findings get a fix commit on the open loop; below-bar or out-of-scope items become follow-up issues, never a fix commit on this loop. Past the cap, unresolved findings become follow-up issues instead of more fix commits. A Critical or High finding deferred to a follow-up still keeps the stage at **NEEDS FIXES** and prevents READY or a PR suggestion — deferral stops further fix commits, it does not make the diff READY. Amendments to the closing bar or scope after a loop starts are a new issue, not a widening of the current one — the loop closes against what it opened with.

## Configuration

`harness.yml` at the repo root is the entire configuration surface — thresholds,
base branch, tracker, agent model tiers. It is the **single source of truth**:
`CodeMetricsConfig.txt`, `stryker-config.json`, and the `.editorconfig` gate
severities are all rendered from it by `install.ps1` on every run.

Task intake is **tracker-neutral**: `tracker` is `github` (default), `youtrack`,
or `none`. `$task <id>` dispatches through `scripts/get-task.ps1`. There is no
CLI tracker override. GitHub remains the code host for remotes, commits, and PRs.

`.specify/memory/constitution.md` is rendered **only when absent**. Once it exists
it is the project's own law and no install touches it again — so if it quotes a
threshold, that number is yours to keep in step with `harness.yml`.

## Limitations under Codex

These are current gaps in the **harness's** Codex support, not defects in Codex.
They are listed because each one is silent, and a safety net you believe in but
do not have is worse than one you know is missing.

### Lifecycle hooks require trust, and cannot scan file reads

The harness installs `.codex/hooks.json` with four protections:

- `secret-scan.ps1` warns when a submitted prompt contains a credential shape;
- `guard.ps1` blocks the narrow set of destructive shell commands, writes outside
  the session worktree boundary (for listed file-write tools when CWD is available), and protected file writes listed under [Non-negotiables](#non-negotiables);
- `format-on-edit.ps1` applies whitespace formatting to edited C# files (style fixes stay with the `dotnet format --verify-no-changes` gate); and
- `gate-nudge.ps1` reminds the agent that analyzer gates remain pending.

Claude Code only: `quick-allow.sh` is sourced in front of the `guard`,
`format-on-edit` and `gate-nudge` commands there and answers plainly harmless
payloads in the shell, without starting PowerShell. Codex does not use it.

Project-local hooks run only after the project is trusted **and each exact hook
definition has been reviewed and trusted**. Open `/hooks` when Codex reports
unreviewed hooks. A changed hook is skipped until its new definition is reviewed,
so do not assume these protections are active merely because the files exist.

Codex currently exposes no file-read lifecycle event. The prompt scanner can warn
before submitted text leaves the machine, but it cannot inspect a credential that
Codex reads from a file. **Never ask Codex to read a file containing a live
credential.** If one reaches a model provider, rotate it; no later commit hook can
recall it. `gitleaks` in CI covers only the commit-time half.
On all hosts, the file-read scanner skips files larger than 512 KB; when it
skips for size, it writes a diagnostic to stderr (not stdout, so JSON output
contracts stay valid) and still allows the read. It does not cover shell-based
reads (`cat`, `Get-Content`) or content-mode grep output.

Hooks are guardrails, not a complete enforcement boundary. Keep Codex's sandbox
enabled and read approval prompts rather than approving reflexively.

### Skills and named agents are available

The harness installs its canonical `skills/` source to `.agents/skills/`, which Codex
discovers; Cursor and Claude Code receive the same source under `.claude/skills/`.
Invoke a harness skill as `$name`, or let Codex activate it implicitly when the request
matches its description.
For Spec Kit `0.8.14`, initialize Codex with `specify init --integration codex`; that
provides the `$speckit-*` commands.

The harness generates seven named profiles under `.codex/agents/`: `gate-runner`,
`code-scout`, `edit-applier`, `test-writer`, `mutation-analyst`, `code-reviewer`,
and `security-reviewer`. Their model and reasoning effort come from the profile's
tier in `harness.yml`; inherited fields fall back to Codex's configured default.
`code-scout` overlaps `explorer`. Remove it if preferred.

### MCP servers need the project trusted

`.codex/config.toml` is project-scoped, and Codex loads project config **only for
a trusted project**. Until you open the repo with `codex` and trust it, the two
documentation servers are not registered and the agent will answer API questions
from memory instead. `codex mcp` lists what is actually registered when in doubt.
