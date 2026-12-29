#!/usr/bin/env pwsh
# Shared helpers for the static-analysis gate scripts.
# Dot-source from a gate script:  . (Join-Path $PSScriptRoot '_gate-common.ps1')
#
# Provides repo/solution/base-ref discovery (so the gates are portable across
# repos) and "is this gate actually wired?" assertions (so a gate can never
# report PASS when its analyzer is not enabled).

Set-StrictMode -Version Latest

# MSBuild/Roslyn diagnostics are localized to the machine's UI language, and the
# gate parsers match English text ("warning", "error", the CA1502 message body).
# On a non-English machine they would match nothing and every gate would report
# a silent pass. Force English so parsing is deterministic everywhere.
$env:DOTNET_CLI_UI_LANGUAGE = 'en'

# harness.yml reader: Get-HarnessConfig / Get-HarnessValue. Kept in its own file
# because it is the one piece of this pack that is not about running a gate.
. (Join-Path $PSScriptRoot '_harness-config.ps1')

$script:InRepoWorktreeWarningIssued = $false

function Write-InRepoWorktreeWarning {
    <#
      Warn once per process when a git worktree lives inside the repo. Discovery
      excludes them (see Test-HarnessExcludedPath), but a checkout sitting in the
      tree is still a problem the user should know about: other recursive tools do
      not share this exclusion. Never throws - a gate must not fail over this.
    #>
    param([Parameter(Mandatory)][string]$RepoRoot)

    if ($script:InRepoWorktreeWarningIssued) { return }
    $script:InRepoWorktreeWarningIssued = $true

    try {
        $lines = @(git -C $RepoRoot worktree list --porcelain 2>$null)
        if ($LASTEXITCODE -ne 0) { return }
    }
    catch { return }

    $rootFull = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/')
    $inside = foreach ($line in $lines) {
        if ($line -notmatch '^worktree\s+(.+)$') { continue }
        $candidate = [System.IO.Path]::GetFullPath($Matches[1].Trim()).TrimEnd('\', '/')
        if ($candidate -eq $rootFull) { continue }
        if ($candidate.StartsWith($rootFull + [System.IO.Path]::DirectorySeparatorChar,
                [System.StringComparison]::OrdinalIgnoreCase) -or
            $candidate.StartsWith($rootFull + '/', [System.StringComparison]::OrdinalIgnoreCase)) {
            $candidate
        }
    }

    if ($inside) {
        Write-Warning ("Git worktree(s) live INSIDE this repo and are excluded from gate discovery, " +
            "but other recursive tools still walk them: $($inside -join ', '). " +
            "Move them outside the repo (see new-task-branch.ps1 -WorktreeRoot) or remove them with 'git worktree remove'.")
    }
}

function Get-RepoRoot {
    <#
      Where the gates look for CodeMetricsConfig.txt, .config/dotnet-tools.json,
      .editorconfig, and harness.yml.

      Resolution order:
        1. $env:HARNESS_REPO_ROOT - an explicit override.
        2. The git toplevel.
        3. The parent of scripts/, so the gates still work outside git
           (-All and -Files need no change detection).

      The override exists because rule 2 walks UP. When the project being gated
      is nested inside a larger repository - a monorepo package, or this
      harness's own fixtures/BadCode - git reports the OUTER root, and every
      gate then looks for its config in a directory that does not have it. The
      gates correctly refuse to run at that point ("GATE NOT WIRED"), which is
      the right behaviour and a confusing one to debug. Setting
      HARNESS_REPO_ROOT pins them to the project you actually mean.
    #>
    if ($env:HARNESS_REPO_ROOT) {
        $resolved = (Resolve-Path -LiteralPath $env:HARNESS_REPO_ROOT).Path
        Write-InRepoWorktreeWarning -RepoRoot $resolved
        return $resolved
    }

    $root = git -C $PSScriptRoot rev-parse --show-toplevel 2>$null
    if ($root) {
        $resolved = $root.Trim()
        Write-InRepoWorktreeWarning -RepoRoot $resolved
        return $resolved
    }

    $resolved = (Split-Path $PSScriptRoot -Parent)
    Write-InRepoWorktreeWarning -RepoRoot $resolved
    return $resolved
}

function Test-IsGitRepo {
    param([string]$RepoRoot)

    git -C $RepoRoot rev-parse --show-toplevel *> $null
    return ($LASTEXITCODE -eq 0)
}

function Resolve-AnalysisScope {
    <#
      Decides whether a gate should analyse the whole solution.
      Without git there is no "changed since" to compute, so rather than
      checking nothing we widen to the full solution and say so.
      Returns $true when the caller should treat the run as -All.
    #>
    param(
        [string]$RepoRoot,
        [bool]$All,
        [string[]]$Files
    )

    if ($All) { return $true }
    if ($Files.Count -gt 0) { return $false }

    if (-not (Test-IsGitRepo -RepoRoot $RepoRoot)) {
        Write-Warning 'Not a git repository - cannot detect changed files. Analysing the full solution instead.'
        return $true
    }

    return $false
}

function Resolve-BuildTarget {
    <#
      Finds the thing to hand to `dotnet build` / `jb inspectcode`.
      Delegates to Resolve-Solution; when no solution exists, falls back to a
      lone *.csproj. Throws with an actionable message when ambiguous or absent.
    #>
    param(
        [string]$RepoRoot,
        [string]$Explicit
    )

    $solution = Resolve-Solution -RepoRoot $RepoRoot -Explicit $Explicit
    if ($solution) { return $solution }

    $projects = @(
        Get-ChildItem -Path $RepoRoot -Include '*.csproj' -File -Depth 2 -Recurse -ErrorAction SilentlyContinue |
            Where-Object { -not (Test-HarnessExcludedPath -Path $_.FullName -RepoRoot $RepoRoot) }
    )

    if ($projects.Count -eq 0) {
        $projects = @(
            Get-ChildItem -Path $RepoRoot -Include '*.csproj' -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object { -not (Test-HarnessExcludedPath -Path $_.FullName -RepoRoot $RepoRoot) }
        )
    }

    if ($projects.Count -eq 1) {
        return $projects[0].FullName
    }

    if ($projects.Count -gt 1) {
        throw "No solution file found and $($projects.Count) projects present. Pass -Solution <path/to.sln|csproj>."
    }

    throw 'No .sln, .slnx, or .csproj found in this repository.'
}

function Get-TestFilterArguments {
    <#
      The dotnet test switch that selects a trait category, for this project's runner.

      --filter-trait is the Microsoft.Testing.Platform switch (xUnit v3). VSTest
      (xUnit v2 and most other frameworks) rejects it with MSB1001, and --filter is
      the reverse: VSTest's switch, which MTP rejects with exit 5. The project file
      decides which runner it uses, so the flag follows the project, not the repo.
    #>
    param(
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Category
    )

    $text = Get-Content -LiteralPath $Project -Raw
    $usesMtp = $text -match '<UseMicrosoftTestingPlatformRunner>\s*true\s*</UseMicrosoftTestingPlatformRunner>' `
        -or $text -match 'PackageReference\s+Include="xunit\.v3'

    if ($usesMtp) { return @('--filter-trait', "Category=$Category") }
    return @('--filter', "Category=$Category")
}

function Get-TestProjects {
    <#
      Every test project in the repo, so a gate can run them ONE AT A TIME.

      Running a whole solution in one `dotnet test` interleaves the output of
      every assembly, and no amount of parsing reliably separates "this assembly
      had no matching tests" from "that assembly died before reporting". Four
      rounds of review on this gate were all variations of that one confusion.
      Running per project removes it by construction: one project, one result.
    #>
    param([string]$RepoRoot)

    # Resolve-Solution handles declared → sole candidate → unique root candidate
    # → throw on ambiguity → $null when none exist. The sweep is reserved for
    # $null: a repo that genuinely has no solution file.
    $solution = Resolve-Solution -RepoRoot $RepoRoot

    $candidates = @()
    if ($solution -and $solution -match '\.slnx?$') {
        $listed = & dotnet sln $solution list 2>&1 | ForEach-Object { $_.ToString() }
        if ($LASTEXITCODE -ne 0) {
            throw ("Could not list the projects in $solution - dotnet sln list failed. " +
                   "Fix the solution, or pass -Project <test.csproj>.")
        }
        $solutionDir = Split-Path $solution -Parent
        $candidates = @(
            $listed |
                Where-Object { $_.Trim() -match '\.csproj$' } |
                ForEach-Object {
                    $rel = $_.Trim()
                    $full = if ([System.IO.Path]::IsPathRooted($rel)) { $rel } else { Join-Path $solutionDir $rel }
                    if (Test-Path $full) { (Resolve-Path $full).Path }
                }
        )
    }
    elseif ($solution) {
        $candidates = @($solution)
    }
    else {
        $candidates = @(
            Get-ChildItem -Path $RepoRoot -Filter '*.csproj' -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object { -not (Test-HarnessExcludedPath -Path $_.FullName -RepoRoot $RepoRoot) } |
                Select-Object -ExpandProperty FullName
        )
    }

    $found = @(
        $candidates |
            Where-Object {
                $text = Get-Content -LiteralPath $_ -Raw -ErrorAction SilentlyContinue
                $text -match 'Microsoft\.NET\.Test\.Sdk' -or $text -match '<IsTestProject>\s*true'
            } |
            Sort-Object
    )

    # Returned plain, and callers wrap the WHOLE expression in @().
    #
    # The two must be paired that way round. Verified directly:
    #   @(f) where f returns `, $arr`  -> 1 element, and that element is Object[]
    #   @(f) where f returns $arr      -> flat, correct at one element and many
    #
    # So the comma idiom fixes the unwrap only for a caller that assigns without
    # wrapping; combined with @() it nests instead. A one-element return unwraps
    # to a bare string, and .Count on a string throws under Set-StrictMode, which
    # is why the wrap belongs at the call site and has to enclose the whole
    # expression - a branch of an if still unwraps on its way out.
    return $found
}

function Get-TestRunOutcome {
    <#
      Classifies ONE `dotnet test` run of ONE project, so a gate can tell
      "nothing to verify" from "verified something".

      Single-project by contract. Handed the interleaved output of a whole
      solution it cannot be correct, because the signals it reads are per
      assembly and the exit code is not. Callers enumerate projects with
      Get-TestProjects and classify each separately.

        Ran            - at least one test executed; judge it on the exit code
        NothingMatched - nothing ran: either the filter matched nothing, or every
                         match was skipped. Skipped says which.
        Inconclusive   - nothing ran, nothing explains why, and the run FAILED

      Skipped tests are never counted as executed. A suite where every property
      test carries [Fact(Skip = "...")] verified nothing, and reporting that as a
      pass is the vacuous green this whole gate exists to prevent.

      A no-match line only means SKIPPED when the process SUCCEEDED. One project
      is still several runs when it multi-targets, so a no-match on one framework
      can sit beside a crashed host on another - and per-project scheduling does
      not separate those. Failing closed is the only reading that cannot hide a
      failure behind "nothing to verify".

      Microsoft.Testing.Platform exits 8 when a filter matches nothing
      (https://learn.microsoft.com/en-us/dotnet/core/testing/microsoft-testing-platform-exit-codes).
      That is "nothing to verify", not a crashed host, so exit 8 with zero
      executed tests is NothingMatched. Any other non-zero exit with zero
      executed tests stays Inconclusive.

      Counting executed tests, rather than trusting a no-match line, is what
      makes this correct on a solution with more than one test assembly. With
      two test projects, the one without matching tests prints that line while
      the other runs its tests normally - and matching the line alone reported
      SKIPPED while property tests had demonstrably passed. Two or more test
      assemblies is the ordinary shape of a .NET solution, so that read the
      gate as permanently skipped for most consumers.

      A VSTest run that matched nothing prints no summary line at all, which is
      why zero executed is not by itself enough to conclude either way. MTP
      always prints a summary (`succeeded` / `failed` / `skipped`) plus
      "Zero tests ran", and uses exit 8 for the same case.

      Counts executed (Passed/Failed or succeeded/failed) rather than Total,
      for two reasons:

      Total includes SKIPPED tests, so a suite where every property test carries
      [Fact(Skip = "...")] would report "2 tests executed" having run no test
      body at all - the same vacuous pass this function exists to prevent.

      And it reads both summary formats. VSTest is a single line
      ("Failed: 0, Passed: 2, Skipped: 0, Total: 2") or the older layout that
      breaks the counts across lines under a "Total tests: N" heading. MTP
      prints lowercase labels on separate lines (`failed: 0` / `succeeded: 2`
      / `skipped: 0`). A Passed/Failed-only match misses MTP entirely -
      turning a healthy run into Unknown, and a healthy repo into exit 1.
    #>
    param(
        [string[]]$Output,
        # Defaults to 0 so a caller reasoning purely about output still gets the
        # clean-run classification; the gate always passes the real one.
        [int]$ExitCode = 0
    )

    $executed = 0
    $skipped = 0
    $noMatch = $false

    foreach ($line in $Output) {
        # `Passed!` / `Failed!` are the run-level verdict prefixes and carry no
        # count; requiring the colon skips them. Both labels are summed so the
        # legacy VSTest layout, which spreads them over separate lines under a
        # "Total tests:" heading, reads the same as the current one-line summary.
        # MTP uses lowercase `succeeded` / `failed` on their own lines.
        foreach ($m in [regex]::Matches($line, '(?i)\b(?:Passed|Failed|succeeded):\s*(\d+)')) {
            $executed += [int]$m.Groups[1].Value
        }
        foreach ($m in [regex]::Matches($line, '(?i)\bSkipped:\s*(\d+)')) {
            $skipped += [int]$m.Groups[1].Value
        }
        if ($line -match 'No test matches the given testcase filter') { $noMatch = $true }
        if ($line -match 'Zero tests ran') { $noMatch = $true }
    }

    if ($executed -gt 0) {
        return [PSCustomObject]@{ Outcome = 'Ran'; Executed = $executed; Skipped = $skipped }
    }

    # MTP: filter matched nothing. Documented as exit 8, not a host crash.
    if ($ExitCode -eq 8) {
        return [PSCustomObject]@{ Outcome = 'NothingMatched'; Executed = 0; Skipped = $skipped }
    }

    # Fail closed. Zero tests executed and a failed process is unexplained no
    # matter what else the output says: a no-match line accounts for one target,
    # not for the failure, and a multi-targeted project produces several targets
    # per run.
    if ($ExitCode -ne 0) {
        return [PSCustomObject]@{ Outcome = 'Inconclusive'; Executed = 0; Skipped = $skipped }
    }

    # Matched but never ran, or never matched. Either way nothing was verified,
    # so it is a skip and not a pass; Skipped tells the caller which remediation
    # to print, because "add property tests" is the wrong advice for someone who
    # has them and skipped them.
    if ($skipped -gt 0 -or $noMatch) {
        return [PSCustomObject]@{ Outcome = 'NothingMatched'; Executed = 0; Skipped = $skipped }
    }

    return [PSCustomObject]@{ Outcome = 'Unknown'; Executed = 0; Skipped = $skipped }
}

function Resolve-TestProject {
    <#
      Finds a test project by name pattern (e.g. '*AcceptanceTests*').
      Returns $null when none match, so the caller decides whether that is a
      graceful skip or a failure.
    #>
    param(
        [string]$RepoRoot,
        [string]$Explicit,
        [string[]]$NamePatterns
    )

    if ($Explicit) {
        $path = if ([System.IO.Path]::IsPathRooted($Explicit)) { $Explicit } else { Join-Path $RepoRoot $Explicit }
        if (-not (Test-Path $path)) {
            throw "Test project not found: $Explicit"
        }
        return (Resolve-Path $path).Path
    }

    $candidates = @(
        Get-ChildItem -Path $RepoRoot -Include '*.csproj' -File -Depth 3 -Recurse -ErrorAction SilentlyContinue |
            Where-Object { -not (Test-HarnessExcludedPath -Path $_.FullName -RepoRoot $RepoRoot) } |
            Where-Object {
                $name = $_.BaseName
                foreach ($pattern in $NamePatterns) {
                    if ($name -like $pattern) { return $true }
                }
                return $false
            }
    )

    if ($candidates.Count -eq 0) {
        return $null
    }

    if ($candidates.Count -gt 1) {
        $list = ($candidates | ForEach-Object { '  ' + [System.IO.Path]::GetRelativePath($RepoRoot, $_.FullName) }) -join "`n"
        throw "Multiple matching test projects; pass -Project <path> to pick one:`n$list"
    }

    return $candidates[0].FullName
}

function Resolve-BaseRef {
    <#
      Picks the ref to diff against when the caller did not supply one.
      Prefers the remote's default branch, then common local branch names.
    #>
    param(
        [string]$RepoRoot,
        [string]$Explicit,
        [string]$Remote = 'origin'
    )

    if ($Explicit) {
        return $Explicit
    }

    $head = git -C $RepoRoot symbolic-ref --quiet --short "refs/remotes/$Remote/HEAD" 2>$null
    if ($head) {
        return $head.Trim()
    }

    foreach ($candidate in 'main', 'master', 'development', 'develop') {
        git -C $RepoRoot rev-parse --verify --quiet $candidate *> $null
        if ($LASTEXITCODE -eq 0) {
            return $candidate
        }
    }

    return 'HEAD'
}

function Get-ChangedCsFiles {
    param(
        [string]$RepoRoot,
        [string]$Ref
    )

    $mergeBase = git -C $RepoRoot merge-base HEAD $Ref 2>$null
    if (-not $mergeBase) {
        $mergeBase = git -C $RepoRoot merge-base HEAD "origin/$Ref" 2>$null
    }

    if (-not $mergeBase) {
        Write-Warning "Could not resolve merge base with '$Ref'. Checking staged and unstaged .cs changes only."
        $diffArgs = @('--name-only', '--diff-filter=ACMRT', 'HEAD')
    }
    else {
        $diffArgs = @('--name-only', '--diff-filter=ACMRT', $mergeBase.Trim())
    }

    git -C $RepoRoot diff @diffArgs |
        Where-Object { $_ -match '\.cs$' } |
        ForEach-Object { $_.Replace('\', '/') } |
        Select-Object -Unique
}

function Get-TargetCsFiles {
    <#
      Resolves the file set a gate should act on: explicit -Files, or the
      changed-since-base-ref set plus untracked .cs files.
    #>
    param(
        [string]$RepoRoot,
        [string]$BaseRef,
        [string[]]$Files
    )

    if ($Files.Count -gt 0) {
        return @($Files | ForEach-Object { $_.Replace('\', '/') })
    }

    $changed = @(Get-ChangedCsFiles -RepoRoot $RepoRoot -Ref $BaseRef)
    $untracked = @(
        git -C $RepoRoot ls-files --others --exclude-standard |
            Where-Object { $_ -match '\.cs$' } |
            ForEach-Object { $_.Replace('\', '/') }
    )

    return @($changed + $untracked | Select-Object -Unique)
}

function Test-TargetsFile {
    param(
        [string]$IssuePath,
        [string[]]$TargetFiles,
        [string]$RepoRoot
    )

    $normalizedIssue = $IssuePath.Replace('\', '/')
    $relativeIssue = if ([System.IO.Path]::IsPathRooted($normalizedIssue)) {
        [System.IO.Path]::GetRelativePath($RepoRoot, $normalizedIssue).Replace('\', '/')
    }
    else {
        $normalizedIssue
    }

    foreach ($target in $TargetFiles) {
        $normalizedTarget = $target.Replace('\', '/')
        if ($relativeIssue -eq $normalizedTarget -or $relativeIssue.EndsWith("/$normalizedTarget")) {
            return $true
        }
    }

    return $false
}

function Get-EditorConfigFiles {
    param([string]$RepoRoot)

    return @(
        # -Force is required, not cosmetic. On Linux and macOS PowerShell treats
        # a dot-prefixed file as hidden, and Get-ChildItem omits hidden files
        # unless -Force is passed - so .editorconfig was invisible on every
        # non-Windows machine. The gates then reported GATE NOT WIRED and
        # refused to run, which is the correct failure for a missing config but
        # the wrong answer for a config that is right there.
        Get-ChildItem -Path $RepoRoot -Include '.editorconfig' -File -Force -Depth 3 -Recurse -ErrorAction SilentlyContinue |
            Where-Object { -not (Test-HarnessExcludedPath -Path $_.FullName -RepoRoot $RepoRoot) }
    )
}

function Get-BuildConfigFiles {
    param([string]$RepoRoot)

    return @(
        Get-ChildItem -Path $RepoRoot -Include 'Directory.Build.props', 'Directory.Packages.props', '*.csproj' -File -Depth 3 -Recurse -ErrorAction SilentlyContinue |
            Where-Object { -not (Test-HarnessExcludedPath -Path $_.FullName -RepoRoot $RepoRoot) }
    )
}

function Invoke-AnalyzerBuild {
    <#
      Builds what the Roslyn and complexity gates read, without rebuilding the
      whole solution when only a few files are in scope.

      Full path (used for -All, a non-solution target, indeterminate owners, or
      any scoped-path failure) runs the same restore + --no-incremental solution
      build the gates always ran, so a failing build is always reported from
      that same build. If only analyzer findings failed it, a second pass with
      findings as warnings covers the projects the first one skipped. Scoped path runs an incremental solution build (which
      keeps compile errors anywhere visible and refreshes references), then a
      forced compile of each owning project one after another; only the
      owning-project output is returned so a clean result comes from a project
      that really recompiled. An owner without proof that it compiled sends the
      run to the full path.

      When the inputs are unchanged since the last successful build in this
      worktree, the previous build output is reused instead of compiling again.
      The key covers the gate common file, solution, targets, configuration,
      working tree, untracked files and ignored MSBuild files; any failure to
      compute it, a threshold swap, or an edit during the build prevents reuse
      or storage. HARNESS_ANALYZER_REUSE=0 disables reuse.
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$SolutionPath,
        [string[]]$TargetFiles = @(),
        [switch]$All,
        [scriptblock]$BeforeAnalysis = $null
    )

    $gateCommonPath = $MyInvocation.MyCommand.ScriptBlock.File
    if ([string]::IsNullOrWhiteSpace($gateCommonPath)) {
        $gateCommonPath = Join-Path $PSScriptRoot '_gate-common.ps1'
    }

    $repoFull = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/')
    $solutionFull = if ([System.IO.Path]::IsPathRooted($SolutionPath)) {
        [System.IO.Path]::GetFullPath($SolutionPath)
    }
    else {
        [System.IO.Path]::GetFullPath((Join-Path $RepoRoot $SolutionPath))
    }

    $script:beforeAnalysisRan = $false
    $buildState = @{ ModeLine = $null }
    $runBeforeAnalysis = {
        if ($null -ne $BeforeAnalysis -and -not $script:beforeAnalysisRan) {
            & $BeforeAnalysis
            $script:beforeAnalysisRan = $true
        }
    }

    $fullReason = $null

    # Used only for the builds whose findings are read, never for the build that
    # decides whether the code compiles. As warnings, findings are all reported
    # and the project still produces the output its dependents need.
    $findingsAsWarnings = '-p:TreatWarningsAsErrors=false'

    $writeModeLine = {
        param([string]$Mode, [string[]]$Projects, [string]$Reason = '')
        $line = if ($Mode -eq 'scoped') {
            $relative = @($Projects | ForEach-Object {
                $p = if ([System.IO.Path]::IsPathRooted($_)) { $_ } else { Join-Path $repoFull $_ }
                [System.IO.Path]::GetRelativePath($repoFull, $p).Replace('\', '/')
            })
            "Analyzer build: mode=scoped; rebuilt: $($relative -join ', ')"
        }
        else {
            $why = ($Reason -replace '\r?\n', ' ').Trim()
            if ([string]::IsNullOrWhiteSpace($why)) { $why = 'unspecified' }
            "Analyzer build: mode=full ($why); rebuilt: all solution projects"
        }
        $buildState.ModeLine = $line
        Write-Host $line
    }

    $testAnalyzerOnly = {
        param([string[]]$Lines, [int]$Exit)
        if ($Exit -eq 0) { return $false }
        $hasAnalyzer = $false
        foreach ($line in @($Lines)) {
            if ($null -eq $line) { continue }
            $remaining = [regex]::Replace($line, '(?i)\berror\s+(?:CA|IDE)\d{4}\b', '')
            if ($remaining -ne $line) { $hasAnalyzer = $true }
            if ($remaining -match '(?i):\s*error\s+[A-Z]+\d+' -or $remaining -match '(?i)\berror\s*:') { return $false }
        }
        return $hasAnalyzer
    }

    # The key is every input MSBuild and the gates read: relevant environment
    # variables (hashed, never stored), the git tree and diff, untracked files,
    # hashed ignored files, config files in parent folders up to the drive
    # root, and the threshold-swap stamp. Any failure to read one of them, a
    # submodule (mode 160000) or a tracked symlink (mode 120000), or a
    # symlinked hashed file returns $null: no key
    # means no reuse and no store. Restore output (obj/project.assets.json) is
    # deliberately not fingerprinted: both build paths restore between the
    # before and after keys, so its content is not stable enough to trust.
    $computeKey = {
        try {
            $inside = @(& git -C $repoFull rev-parse --is-inside-work-tree 2>$null)
            if ($LASTEXITCODE -ne 0 -or ($inside | Select-Object -First 1) -ne 'true') { return $null }
            $topOut = @(& git -C $repoFull rev-parse --show-toplevel 2>$null)
            if ($LASTEXITCODE -ne 0 -or -not $topOut) { return $null }
            $top = [System.IO.Path]::GetFullPath((($topOut | Select-Object -First 1).ToString().Trim())).TrimEnd('\', '/')
            if (-not [string]::Equals($top, $repoFull, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }

            $lsV = @(& git -C $repoFull ls-files -v 2>$null)
            if ($LASTEXITCODE -ne 0) { return $null }
            # Case matters: "H" is a normal file, "h" and "S" hide edits from git diff.
            foreach ($line in $lsV) {
                if ($line -cmatch '^([a-z]|S) ') { return $null }
            }

            $lsS = @(& git -C $repoFull ls-files -s 2>$null)
            if ($LASTEXITCODE -ne 0) { return $null }
            foreach ($line in $lsS) {
                if ($line -cmatch '^(160000|120000) ') { return $null }
            }

            $treeOut = @(& git -C $repoFull rev-parse 'HEAD^{tree}' 2>$null)
            if ($LASTEXITCODE -ne 0 -or -not $treeOut) { return $null }
            $tree = ($treeOut | Select-Object -First 1).ToString().Trim()

            $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('analyzer-build-key-' + [guid]::NewGuid().ToString('N'))
            [System.IO.Directory]::CreateDirectory($tempDir) | Out-Null
            try {
                $diffFile = Join-Path $tempDir 'diff.bin'
                & git -C $repoFull diff HEAD --binary --no-ext-diff --no-textconv "--output=$diffFile" 2>$null | Out-Null
                if ($LASTEXITCODE -ne 0) { return $null }
                # Assigned directly: an empty array returned from an "if" expression becomes $null,
                # and an unchanged tree has an empty diff.
                [byte[]]$diffBytes = @()
                if (Test-Path -LiteralPath $diffFile) { $diffBytes = [System.IO.File]::ReadAllBytes($diffFile) }
                $diffHash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($diffBytes)).ToLowerInvariant()
            }
            finally {
                Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }

            $splitZ = {
                param($Raw)
                if ($null -eq $Raw) { return @() }
                return @(((@($Raw) -join "`n") -split "`0") | Where-Object { $_ -ne '' })
            }

            $testNotReparse = {
                param([string]$NormRel)
                $info = [System.IO.FileInfo]::new((Join-Path $repoFull $NormRel))
                if ($null -ne $info.LinkTarget) { return $false }
                return (-not ($info.Attributes -band [System.IO.FileAttributes]::ReparsePoint))
            }

            $hashObjectBatch = {
                param([string[]]$Paths)
                if ($null -eq $Paths -or $Paths.Count -eq 0) { return @() }
                foreach ($norm in $Paths) {
                    if ($norm.Contains("`n") -or $norm.Contains("`r") -or $norm.StartsWith('"')) { return $null }
                    if (-not (& $testNotReparse $norm)) { return $null }
                }
                $previousOutputEncoding = $OutputEncoding
                try {
                    $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
                    $hashOut = @($Paths | & git -C $repoFull hash-object --stdin-paths 2>$null)
                    $hashExit = $LASTEXITCODE
                }
                finally {
                    $OutputEncoding = $previousOutputEncoding
                }
                if ($hashExit -ne 0 -or $hashOut.Count -ne $Paths.Count) { return $null }
                $lines = [System.Collections.Generic.List[string]]::new($Paths.Count)
                for ($i = 0; $i -lt $Paths.Count; $i++) {
                    $value = if ($null -eq $hashOut[$i]) { '' } else { $hashOut[$i].ToString().Trim() }
                    if ([string]::IsNullOrWhiteSpace($value)) { return $null }
                    if ($value -notmatch '^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$') { return $null }
                    $lines.Add("$($Paths[$i])`t$value")
                }
                return $lines.ToArray()
            }

            $untrackedRaw = & git -C $repoFull ls-files --others --exclude-standard -z 2>$null
            if ($LASTEXITCODE -ne 0) { return $null }
            $untrackedPaths = @(& $splitZ $untrackedRaw | Sort-Object | ForEach-Object { $_.Replace('\', '/') })
            $untrackedLines = @()
            if ($untrackedPaths.Count -gt 0) {
                $untrackedLines = & $hashObjectBatch $untrackedPaths
                if ($null -eq $untrackedLines) { return $null }
                $untrackedLines = @($untrackedLines)
            }

            $ignoredRaw = & git -C $repoFull ls-files --others --ignored --exclude-standard -z 2>$null
            if ($LASTEXITCODE -ne 0) { return $null }
            $ignoredPaths = @(
                & $splitZ $ignoredRaw | Sort-Object | ForEach-Object {
                    $norm = $_.Replace('\', '/')
                    if ($norm -match '(^|/)(bin|obj|node_modules)(/|$)') { return }
                    $leaf = [System.IO.Path]::GetFileName($norm)
                    $isHashedName = $leaf -ieq '.editorconfig' -or $leaf -ieq 'NuGet.config' -or
                        $leaf -ieq 'global.json' -or $leaf -ieq 'packages.lock.json' -or
                        $leaf -ieq 'stylecop.json' -or $leaf -ieq 'CodeMetricsConfig.txt' -or
                        $leaf -imatch '^BannedSymbols.*\.txt$'
                    if (-not ($isHashedName -or $leaf -imatch '\.(props|targets|user|globalconfig|rsp|cs|razor|cshtml|resx|csproj|sln|slnx|ruleset)$')) { return }
                    $norm
                }
            )
            $ignoredLines = @()
            if ($ignoredPaths.Count -gt 0) {
                $ignoredLines = & $hashObjectBatch $ignoredPaths
                if ($null -eq $ignoredLines) { return $null }
                $ignoredLines = @($ignoredLines)
            }

            $parentLines = @()
            $parentConfigNames = @('.editorconfig', '.globalconfig', 'Directory.Build.props',
                'Directory.Build.targets', 'Directory.Packages.props', 'Directory.Build.rsp',
                'NuGet.config', 'global.json')
            $parentDir = Split-Path $repoFull -Parent
            while (-not [string]::IsNullOrEmpty($parentDir)) {
                foreach ($configName in $parentConfigNames) {
                    $candidate = Join-Path $parentDir $configName
                    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
                    try {
                        $candidateInfo = [System.IO.FileInfo]::new($candidate)
                        if ($null -ne $candidateInfo.LinkTarget -or
                            ($candidateInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { return $null }
                        [byte[]]$candidateBytes = [System.IO.File]::ReadAllBytes($candidate)
                    }
                    catch { return $null }
                    $candidateHash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($candidateBytes)).ToLowerInvariant()
                    $parentLines += "$candidate`t$candidateHash"
                }
                $nextParent = Split-Path $parentDir -Parent
                if ([string]::IsNullOrEmpty($nextParent) -or $nextParent -eq $parentDir) { break }
                $parentDir = $nextParent
            }

            $stampLines = @()
            $gitDirOut = @(& git -C $repoFull rev-parse --absolute-git-dir 2>$null)
            if ($LASTEXITCODE -ne 0 -or -not $gitDirOut) { return $null }
            $stampGitDir = ($gitDirOut | Select-Object -First 1).ToString().Trim()
            $stampPath = Join-Path (Join-Path $stampGitDir 'harness-cache') 'threshold-swap-stamp.txt'
            $stampContent = ''
            if (Test-Path -LiteralPath $stampPath -PathType Leaf) {
                $stampContent = (Get-Content -LiteralPath $stampPath -Raw -ErrorAction Stop).Trim()
            }
            $stampLines += "threshold_swap_stamp=$stampContent"

            Push-Location $repoFull
            try {
                $versionOut = @(& dotnet --version 2>&1 | ForEach-Object { $_.ToString() })
                $versionExit = $LASTEXITCODE
            }
            finally { Pop-Location }
            if ($versionExit -ne 0 -or -not $versionOut) { return $null }
            $dotnetVersion = ($versionOut -join ' ').Trim()

            $commonBytes = [System.IO.File]::ReadAllBytes($gateCommonPath)
            $commonHash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($commonBytes)).ToLowerInvariant()
            $sortedTargets = @($TargetFiles | ForEach-Object { $_.Replace('\', '/') } | Sort-Object)
            $config = if ($null -eq $env:Configuration) { '<unset>' } else { $env:Configuration }
            $platform = if ($null -eq $env:Platform) { '<unset>' } else { $env:Platform }

            # Only a hash of the matching variables reaches the key, so no value
            # is stored on disk. DOTNET_CLI_UI_LANGUAGE is set by this file
            # itself (line 15) to a constant, so it is left out.
            $exactEnvNames = @('Configuration', 'Platform', 'TargetFramework', 'RuntimeIdentifier',
                'LangVersion', 'Nullable', 'DefineConstants', 'NoWarn', 'WarningLevel')
            $prefixEnvNames = @('RunAnalyzers', 'Analysis', 'EnforceCodeStyle', 'TreatWarnings', 'Warnings', 'CodeAnalysis')
            $envLines = @(
                [Environment]::GetEnvironmentVariables().GetEnumerator() |
                    Where-Object {
                        $envName = [string]$_.Key
                        if ($envName -ieq 'DOTNET_CLI_UI_LANGUAGE') { return $false }
                        if ($envName -imatch '^(MSBUILD|DOTNET_|NUGET_|COMPLUS_)') { return $true }
                        if ($exactEnvNames -icontains $envName) { return $true }
                        foreach ($prefix in $prefixEnvNames) {
                            if ($envName.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
                        }
                        return $false
                    } |
                    Sort-Object { [string]$_.Key } |
                    ForEach-Object { '{0}={1}' -f [string]$_.Key, [string]$_.Value }
            )
            $envBytes = [System.Text.Encoding]::UTF8.GetBytes(($envLines -join "`n"))
            $envHash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($envBytes)).ToLowerInvariant()

            $parts = [System.Collections.Generic.List[string]]::new()
            $parts.Add('schema=2')
            $parts.Add("gate_common_sha256=$commonHash")
            $parts.Add("solution=$solutionFull")
            foreach ($t in $sortedTargets) { $parts.Add("target=$t") }
            $parts.Add("all=$([bool]$All)")
            $parts.Add("dotnet_version=$dotnetVersion")
            $parts.Add("configuration=$config")
            $parts.Add("platform=$platform")
            $parts.Add("head_tree=$tree")
            $parts.Add("diff_sha256=$diffHash")
            foreach ($line in $untrackedLines) { $parts.Add("untracked=$line") }
            foreach ($line in $ignoredLines) { $parts.Add("ignored_build_file=$line") }
            foreach ($line in $parentLines) { $parts.Add("parent_config=$line") }
            foreach ($line in $stampLines) { $parts.Add($line) }
            $parts.Add("env_sha256=$envHash")

            $payloadBytes = [System.Text.Encoding]::UTF8.GetBytes(($parts -join "`n"))
            return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($payloadBytes)).ToLowerInvariant()
        }
        catch {
            return $null
        }
    }

    $key = & $computeKey
    if ($key -and $null -eq $BeforeAnalysis -and $env:HARNESS_ANALYZER_REUSE -ne '0') {
        try {
            $gitDirOut = @(& git -C $repoFull rev-parse --absolute-git-dir 2>$null)
            if ($LASTEXITCODE -eq 0 -and $gitDirOut) {
                $gitDir = ($gitDirOut | Select-Object -First 1).ToString().Trim()
                $candidateCache = Join-Path (Join-Path $gitDir 'harness-cache') 'analyzer-build.json'
                if (Test-Path -LiteralPath $candidateCache -PathType Leaf) {
                    $raw = Get-Content -LiteralPath $candidateCache -Raw -ErrorAction Stop
                    if (-not [string]::IsNullOrWhiteSpace($raw)) {
                        $entry = $raw | ConvertFrom-Json -ErrorAction Stop
                        if ($entry.key -is [string] -and $entry.key -eq $key -and
                            $entry.ModeLine -is [string] -and $entry.Mode -is [string] -and
                            ($entry.ExitCode -is [int] -or $entry.ExitCode -is [long]) -and
                            $null -ne $entry.Output) {
                            # ConvertFrom-Json has already made this a UTC DateTime. Parsing it again
                            # would lose the kind and shift it by the local UTC offset.
                            $created = if ($entry.createdUtc -is [DateTime]) { $entry.createdUtc.ToUniversalTime() }
                            else {
                                [DateTime]::Parse($entry.createdUtc, [System.Globalization.CultureInfo]::InvariantCulture,
                                    [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                            }
                            $now = [DateTime]::UtcNow
                            if ($created -le $now -and ($now - $created) -lt [TimeSpan]::FromMinutes(60)) {
                                $outputLines = [string[]]@($entry.Output | ForEach-Object { [string]$_ })
                                $localTime = $created.ToLocalTime().ToString('HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
                                Write-Host "Analyzer build: reused the build from $localTime, nothing changed since (was: $($entry.ModeLine))"
                                return [PSCustomObject]@{
                                    Output   = [string[]]$outputLines
                                    ExitCode = [int]$entry.ExitCode
                                    Mode     = [string]$entry.Mode
                                }
                            }
                        }
                    }
                }
            }
        }
        catch {
            # An unreadable cache entry is ignored; the gate builds as usual.
        }
    }

    $runFullBuild = {
        dotnet restore $solutionFull | Out-Null

        # --no-incremental is mandatory: analyzer diagnostics are emitted only when a
        # project actually recompiles. Without it every run after the first skips
        # compilation and the gate reports a pass having analysed nothing.
        $fullOutput = @(dotnet build $solutionFull --no-restore --no-incremental 2>&1 | ForEach-Object { $_.ToString() })
        $fullExit = $LASTEXITCODE

        # With TreatWarningsAsErrors on, a finding in one project fails it, and
        # every project that references it is skipped - so a target further up
        # would pass without ever being compiled. When findings are the only
        # thing that stopped the build, compile it all once more with them as
        # warnings. The strict exit code is kept.
        if (& $testAnalyzerOnly $fullOutput $fullExit) {
            $fullOutput += @(dotnet build $solutionFull --no-restore --no-incremental $findingsAsWarnings 2>&1 | ForEach-Object { $_.ToString() })
        }
        & $writeModeLine 'full' @() $fullReason
        return [PSCustomObject]@{ Output = [string[]]$fullOutput; ExitCode = [int]$fullExit; Mode = 'full' }
    }

    $owners = @()
    $canScope = $false
    $result = $null

    if ($All) {
        $fullReason = '-All requested'
    }
    elseif ($TargetFiles.Count -eq 0) {
        $fullReason = 'no target files'
    }
    elseif ($solutionFull -notmatch '\.slnx?$') {
        $fullReason = 'build target is not a .sln/.slnx solution'
    }
    else {
        try {
            # Every .props/.targets/.projitems in the repo that compiles source
            # makes ownership a repository-wide question, not a per-file one.
            $gitProps = @(& git -C $repoFull ls-files --cached --others --exclude-standard -- '*.props' '*.targets' '*.projitems' 2>&1 | ForEach-Object { $_.ToString() })
            $gitPropsExit = $LASTEXITCODE
            if ($gitPropsExit -ne 0) {
                throw "git ls-files for repo import files failed (exit $gitPropsExit): $($gitProps -join ' ')"
            }
            $repoImportFiles = @(
                $gitProps |
                    ForEach-Object { $_.Trim() } |
                    Where-Object { $_ } |
                    ForEach-Object { Join-Path $repoFull $_ } |
                    Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
                    Where-Object {
                        $rel = [System.IO.Path]::GetRelativePath($repoFull, $_).Replace('\', '/')
                        if ($rel -match '(^|/)(bin|obj|node_modules)(/|$)') { return $false }
                        -not (Test-HarnessExcludedPath -Path $_ -RepoRoot $repoFull)
                    }
            )
            $compileElementPattern = '<Compile\b[^>]*?\bInclude\s*=\s*["'']([^"'']+)["'']'
            foreach ($importFile in $repoImportFiles) {
                $text = Get-Content -LiteralPath $importFile -Raw -ErrorAction SilentlyContinue
                if ($text -and [regex]::IsMatch($text, $compileElementPattern, 'IgnoreCase')) {
                    $rel = [System.IO.Path]::GetRelativePath($repoFull, $importFile).Replace('\', '/')
                    throw "repo import file contains <Compile Include=...>: $rel"
                }
            }

            $listed = @(& dotnet sln $solutionFull list 2>&1 | ForEach-Object { $_.ToString() })
            if ($LASTEXITCODE -ne 0) { throw 'dotnet sln list failed' }

            $solutionDir = Split-Path $solutionFull -Parent
            $solutionProjects = @()
            foreach ($line in $listed) {
                $trimmed = $line.Trim()
                if ($trimmed -notmatch '\.csproj$') { continue }
                $normalized = $trimmed.Replace('\', [System.IO.Path]::DirectorySeparatorChar).Replace('/', [System.IO.Path]::DirectorySeparatorChar)
                $full = if ([System.IO.Path]::IsPathRooted($normalized)) { $normalized } else { Join-Path $solutionDir $normalized }
                if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "solution project missing: $trimmed" }
                $solutionProjects += [System.IO.Path]::GetFullPath($full)
            }
            $solutionProjects = @($solutionProjects | Select-Object -Unique)
            if ($solutionProjects.Count -eq 0) { throw 'no solution projects' }

            $projectSet = @{}
            foreach ($sp in $solutionProjects) { $projectSet[$sp.ToLowerInvariant()] = $sp }

            $resolveTarget = {
                param([string]$Target)
                $normalized = $Target.Replace('\', '/')
                $candidate = if ([System.IO.Path]::IsPathRooted($Target)) {
                    [System.IO.Path]::GetFullPath($Target)
                }
                else {
                    [System.IO.Path]::GetFullPath((Join-Path $repoFull $Target))
                }
                if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }

                $listedCs = @(& git -C $repoFull ls-files --cached --others --exclude-standard -- '*.cs' 2>&1 | ForEach-Object { $_.ToString() })
                $listedCsExit = $LASTEXITCODE
                if ($listedCsExit -ne 0) {
                    throw "git ls-files for .cs fallback failed (exit $listedCsExit): $($listedCs -join ' ')"
                }
                $foundFiles = @(
                    $listedCs |
                        ForEach-Object { $_.Trim() } |
                        Where-Object { $_ } |
                        ForEach-Object {
                            $rel = $_.Replace('\', '/')
                            $full = Join-Path $repoFull $rel
                            if (Test-Path -LiteralPath $full -PathType Leaf) {
                                [PSCustomObject]@{ Rel = $rel; Full = $full }
                            }
                        } |
                        Where-Object { $_.Rel -notmatch '(^|/)(bin|obj|node_modules)(/|$)' } |
                        Where-Object { -not (Test-HarnessExcludedPath -Path $_.Full -RepoRoot $repoFull) } |
                        Where-Object { $_.Rel -eq $normalized -or $_.Rel.EndsWith("/$normalized") } |
                        ForEach-Object { $_.Full }
                )
                if ($foundFiles.Count -eq 1) { return [System.IO.Path]::GetFullPath($foundFiles[0]) }
                return $null
            }

            # Cache each project's resolvable Compile Include values that point
            # up a directory, and reject values text cannot resolve.
            $compileIncludes = @{}
            $importTagPattern = '<Import\b[^>]*>'
            foreach ($sp in $solutionProjects) {
                $text = Get-Content -LiteralPath $sp -Raw -ErrorAction SilentlyContinue
                $relProject = [System.IO.Path]::GetRelativePath($repoFull, $sp).Replace('\', '/')

                if ($text) {
                    foreach ($tagMatch in [regex]::Matches($text, $importTagPattern, 'IgnoreCase')) {
                        $tag = $tagMatch.Value
                        if ($tag -match '\bSdk\s*=') { continue }
                        $projectMatch = [regex]::Match($tag, '\bProject\s*=\s*["'']([^"'']+)["'']', 'IgnoreCase')
                        if (-not $projectMatch.Success) { continue }
                        $projectValue = $projectMatch.Groups[1].Value.Trim()
                        if ($projectValue -match '[$@%]\(') {
                            throw "csproj <Import Project=> cannot be resolved by text ($relProject): $projectValue"
                        }
                        $normalizedImport = $projectValue.Replace('\', [System.IO.Path]::DirectorySeparatorChar).Replace('/', [System.IO.Path]::DirectorySeparatorChar)
                        $importFull = if ([System.IO.Path]::IsPathRooted($normalizedImport)) {
                            [System.IO.Path]::GetFullPath($normalizedImport)
                        }
                        else {
                            [System.IO.Path]::GetFullPath((Join-Path (Split-Path $sp -Parent) $normalizedImport))
                        }
                        $relImport = [System.IO.Path]::GetRelativePath($repoFull, $importFull)
                        $underRoot = -not [System.IO.Path]::IsPathRooted($relImport) -and
                            $relImport -ne '..' -and
                            -not $relImport.StartsWith('..' + [System.IO.Path]::DirectorySeparatorChar)
                        if (-not $underRoot) {
                            throw "csproj <Import Project=> points outside the repo root ($relProject): $projectValue"
                        }
                        if (-not (Test-Path -LiteralPath $importFull -PathType Leaf)) {
                            throw "csproj <Import Project=> file not found ($relProject): $projectValue"
                        }
                    }
                }

                $includes = @()
                if ($text) {
                    foreach ($m in [regex]::Matches($text, $compileElementPattern, 'IgnoreCase')) {
                        $value = $m.Groups[1].Value
                        if ($value -match '[$@%]\(') {
                            throw "csproj <Compile Include=> cannot be resolved by text ($relProject): $value"
                        }
                        foreach ($rawPart in $value -split ';') {
                            $part = $rawPart.Trim()
                            if (-not $part) { continue }
                            $partNorm = $part.Replace('\\', '/').Replace('\', '/')
                            if ([System.IO.Path]::IsPathRooted($part) -or [System.IO.Path]::IsPathRooted($partNorm)) {
                                throw "csproj <Compile Include=> has a rooted path ($relProject): $part"
                            }
                            if ($partNorm -match '\.\.') { $includes += $partNorm }
                        }
                    }
                }
                $compileIncludes[$sp.ToLowerInvariant()] = $includes
            }

            foreach ($target in $TargetFiles) {
                $targetFull = & $resolveTarget $target
                if ($null -eq $targetFull) { throw "target does not resolve to an existing file: $target" }

                $targetDir = Split-Path $targetFull -Parent
                $relTargetDir = [System.IO.Path]::GetRelativePath($repoFull, $targetDir)
                $targetUnderRoot = -not [System.IO.Path]::IsPathRooted($relTargetDir) -and
                    $relTargetDir -ne '..' -and
                    -not $relTargetDir.StartsWith('..' + [System.IO.Path]::DirectorySeparatorChar)
                if (-not $targetUnderRoot) { throw "target is outside the repo root: $target" }

                $nearestProjects = @()
                $dir = $targetDir
                while ($true) {
                    $found = @(Get-ChildItem -LiteralPath $dir -Filter '*.csproj' -File -ErrorAction SilentlyContinue)
                    if ($found.Count -gt 0) {
                        $nearestProjects = @($found | ForEach-Object { [System.IO.Path]::GetFullPath($_.FullName) })
                        break
                    }
                    if ([string]::Equals($dir, $repoFull, [System.StringComparison]::OrdinalIgnoreCase)) { break }
                    $parent = Split-Path $dir -Parent
                    if (-not $parent -or $parent -eq $dir) { break }
                    $dir = $parent
                }

                if ($nearestProjects.Count -eq 0) { throw "target has no nearest csproj: $target" }
                foreach ($np in $nearestProjects) {
                    if (-not $projectSet.ContainsKey($np.ToLowerInvariant())) { throw "nearest csproj is not in the solution: $np" }
                    $owners += $projectSet[$np.ToLowerInvariant()]
                }

                # SDK globs pull a nested project folder into every solution
                # project in its folder and every parent folder up to the root.
                $dir = $targetDir
                while ($true) {
                    $found = @(Get-ChildItem -LiteralPath $dir -Filter '*.csproj' -File -ErrorAction SilentlyContinue)
                    foreach ($f in $found) {
                        $fp = [System.IO.Path]::GetFullPath($f.FullName)
                        if ($projectSet.ContainsKey($fp.ToLowerInvariant())) {
                            $owners += $projectSet[$fp.ToLowerInvariant()]
                        }
                    }
                    if ([string]::Equals($dir, $repoFull, [System.StringComparison]::OrdinalIgnoreCase)) { break }
                    $parent = Split-Path $dir -Parent
                    if (-not $parent -or $parent -eq $dir) { break }
                    $dir = $parent
                }

                $leaf = [System.IO.Path]::GetFileName($targetFull)
                foreach ($sp in $solutionProjects) {
                    foreach ($include in $compileIncludes[$sp.ToLowerInvariant()]) {
                        $isWildcard = $include -match '[*?]'
                        $namesLeaf = $include -match ('(^|/)' + [regex]::Escape($leaf) + '$')
                        if ($isWildcard -or $namesLeaf) { $owners += $sp }
                    }
                }
            }

            $owners = @($owners | Select-Object -Unique)
            if ($owners.Count -eq 0) { throw 'no owning projects in the solution' }
            $canScope = $true
        }
        catch {
            $fullReason = $_.Exception.Message
            if ([string]::IsNullOrWhiteSpace($fullReason)) { $fullReason = 'ownership could not be determined' }
            $canScope = $false
        }
    }

    if ($canScope) {
        dotnet restore $solutionFull | Out-Null
        $restoreExit = $LASTEXITCODE
        if ($restoreExit -ne 0) {
            $fullReason = "dotnet restore failed (exit $restoreExit)"
            $canScope = $false
        }
    }

    $incrementalOutput = @()
    $incrementalExit = 0
    $keepIncremental = $false
    if ($canScope) {
        # (a) Incremental solution build: surfaces compile errors anywhere and
        # brings project references up to date, but its output is NOT reported
        # as a clean analysis because nothing may have recompiled.
        $incrementalOutput = @(dotnet build $solutionFull --no-restore 2>&1 | ForEach-Object { $_.ToString() })
        $incrementalExit = $LASTEXITCODE
        if ($incrementalExit -ne 0) {
            if (& $testAnalyzerOnly $incrementalOutput $incrementalExit) {
                $keepIncremental = $true
            }
            else {
                $fullReason = "incremental solution build failed (exit $incrementalExit)"
                $canScope = $false
            }
        }
    }

    if ($canScope) {
        & $runBeforeAnalysis

        $collected = @()
        if ($keepIncremental) { $collected += $incrementalOutput }
        $scopedExit = if ($keepIncremental) { [int]$incrementalExit } else { 0 }
        $ownerFallback = $false

        # Not --no-incremental: that cleans the project first, and the new
        # reference assembly makes the next incremental build recompile every
        # dependent. Deleting only the compiled file right before CoreCompile
        # forces the same compile, and the marker written after it proves the
        # compiler ran.
        $forceDir = Join-Path ([System.IO.Path]::GetTempPath()) ('analyzer-gate-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $forceDir -Force | Out-Null
        $forceTargets = Join-Path $forceDir 'force-compile.targets'
        $compileMarker = Join-Path $forceDir 'compiled.txt'
        [System.IO.File]::WriteAllText($forceTargets, @'
<Project>
  <Target Name="HarnessForceCompile" BeforeTargets="CoreCompile">
    <Delete Files="@(IntermediateAssembly)" />
  </Target>
  <Target Name="HarnessConfirmCompile" AfterTargets="CoreCompile" Condition="Exists('@(IntermediateAssembly->'%(FullPath)')')">
    <WriteLinesToFile File="$(HarnessCompileMarker)" Lines="$(MSBuildProjectFullPath)" />
  </Target>
</Project>
'@)

        try {
            foreach ($owner in $owners) {
                Remove-Item -LiteralPath $compileMarker -Force -ErrorAction SilentlyContinue
                $projectOutput = @(dotnet build $owner --no-restore --no-dependencies $findingsAsWarnings "-p:CustomAfterMicrosoftCommonTargets=$forceTargets" "-p:HarnessCompileMarker=$compileMarker" 2>&1 | ForEach-Object { $_.ToString() })
                $projectExit = $LASTEXITCODE
                $collected += $projectOutput
                $relOwner = [System.IO.Path]::GetRelativePath($repoFull, $owner).Replace('\', '/')
                if ($projectExit -ne 0) {
                    # Rules set to error in .editorconfig still fail the build.
                    if (& $testAnalyzerOnly $projectOutput $projectExit) {
                        if ($scopedExit -eq 0) { $scopedExit = [int]$projectExit }
                        continue
                    }
                    $fullReason = "owner rebuild failed (exit $projectExit): $relOwner"
                }
                elseif (-not (Test-Path -LiteralPath $compileMarker)) {
                    $fullReason = "owner rebuild did not recompile: $relOwner"
                }
                else { continue }

                $ownerFallback = $true
                break
            }
        }
        finally {
            Remove-Item -LiteralPath $forceDir -Recurse -Force -ErrorAction SilentlyContinue
        }

        if (-not $ownerFallback) {
            & $writeModeLine 'scoped' $owners
            $result = [PSCustomObject]@{
                Output   = [string[]]$collected
                ExitCode = [int]$scopedExit
                Mode     = 'scoped'
            }
        }
    }

    if ($null -eq $result) {
        # Full path: the restore + --no-incremental solution build.
        & $runBeforeAnalysis
        $result = & $runFullBuild
    }

    if ($key -and $null -eq $BeforeAnalysis -and $env:HARNESS_ANALYZER_REUSE -ne '0' -and
        ($result.ExitCode -eq 0 -or (& $testAnalyzerOnly $result.Output $result.ExitCode))) {
        try {
            $afterKey = & $computeKey
            if ($afterKey -and $afterKey -eq $key) {
                $gitDirOut = @(& git -C $repoFull rev-parse --absolute-git-dir 2>$null)
                if ($LASTEXITCODE -ne 0 -or -not $gitDirOut) { throw 'could not resolve git dir for the cache' }
                $gitDir = ($gitDirOut | Select-Object -First 1).ToString().Trim()
                $cacheDir = Join-Path $gitDir 'harness-cache'
                [System.IO.Directory]::CreateDirectory($cacheDir) | Out-Null
                $cacheFile = Join-Path $cacheDir 'analyzer-build.json'
                $tempFile = Join-Path $cacheDir ('analyzer-build.' + [guid]::NewGuid().ToString('N') + '.tmp')
                try {
                    $entry = [PSCustomObject]@{
                        key        = $key
                        createdUtc = [DateTime]::UtcNow.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
                        Mode       = [string]$result.Mode
                        ExitCode   = [int]$result.ExitCode
                        Output     = @($result.Output)
                        ModeLine   = [string]$buildState.ModeLine
                    }
                    $json = $entry | ConvertTo-Json -Depth 6
                    [System.IO.File]::WriteAllText($tempFile, $json, [System.Text.UTF8Encoding]::new($false))
                    [System.IO.File]::Move($tempFile, $cacheFile, $true)
                }
                finally {
                    if (Test-Path -LiteralPath $tempFile) {
                        Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        }
        catch {
            Write-Warning "Analyzer build cache: could not store entry: $($_.Exception.Message)"
        }
    }

    return $result
}

function Assert-GateWired {
    <#
      Refuses to let a gate report PASS when the analysis it claims to perform
      is not actually enabled. A silent vacuous pass is worse than no gate at
      all, so every failure here exits 1 with remediation.

      -Gate: 'roslyn' | 'cyclomatic' | 'inspectcode'
    #>
    param(
        [string]$RepoRoot,
        [ValidateSet('roslyn', 'cyclomatic', 'inspectcode')]
        [string]$Gate
    )

    $templateHint = 'Templates: scripts/templates/ in the dotnet-skills pack (Directory.Build.props, .editorconfig, CodeMetricsConfig.txt, dotnet-tools.json).'

    # Wrap in @() at the call site: PowerShell collapses an empty array returned
    # from a function to $null, and .Count on $null throws under StrictMode.
    $editorConfigs = @(Get-EditorConfigFiles -RepoRoot $RepoRoot)
    $editorConfigText = if ($editorConfigs.Count -gt 0) { ($editorConfigs | Get-Content -Raw) -join "`n" } else { '' }

    switch ($Gate) {
        'cyclomatic' {
            if ($editorConfigText -notmatch 'dotnet_diagnostic\.CA1502\.severity\s*=\s*(warning|error)') {
                Write-Host 'GATE NOT WIRED: CA1502 is disabled by default and is not enabled in any .editorconfig.'
                Write-Host '  Without it this gate would build, find nothing, and report a pass it did not earn.'
                Write-Host '  Fix: add  dotnet_diagnostic.CA1502.severity = warning  to .editorconfig.'
                Write-Host "  $templateHint"
                exit 1
            }

            $configPath = Join-Path $RepoRoot 'CodeMetricsConfig.txt'
            if (-not (Test-Path $configPath)) {
                Write-Host 'GATE NOT WIRED: CodeMetricsConfig.txt is missing.'
                Write-Host '  CA1502 would fall back to its built-in threshold of 25, not the configured value.'
                Write-Host "  $templateHint"
                exit 1
            }

            $buildFiles = @(Get-BuildConfigFiles -RepoRoot $RepoRoot)
            $buildText = if ($buildFiles.Count -gt 0) { ($buildFiles | Get-Content -Raw) -join "`n" } else { '' }
            if ($buildText -notmatch 'CodeMetricsConfig\.txt') {
                Write-Host 'GATE NOT WIRED: CodeMetricsConfig.txt exists but is not registered as an AdditionalFiles item.'
                Write-Host '  CA1502 cannot read the threshold, so it falls back to 25.'
                Write-Host '  Fix: add to Directory.Build.props -'
                Write-Host '    <ItemGroup><AdditionalFiles Include="$(MSBuildThisFileDirectory)CodeMetricsConfig.txt" /></ItemGroup>'
                Write-Host "  $templateHint"
                exit 1
            }
        }

        'roslyn' {
            if ($editorConfigText -notmatch 'dotnet_diagnostic\.(CA|IDE)\d+\.severity\s*=\s*(warning|error)') {
                Write-Host 'GATE NOT WIRED: no CA/IDE rule is set to warning or error in any .editorconfig.'
                Write-Host '  Most of the rules this gate looks for are off or informational by default,'
                Write-Host '  so it would report a pass without having checked anything.'
                Write-Host "  $templateHint"
                exit 1
            }
        }

        'inspectcode' {
            $manifest = Join-Path $RepoRoot '.config/dotnet-tools.json'
            if (-not (Test-Path $manifest)) {
                Write-Host 'GATE NOT WIRED: .config/dotnet-tools.json is missing, so `jb` cannot be restored.'
                Write-Host '  Fix: dotnet new tool-manifest && dotnet tool install jetbrains.resharper.globaltools'
                Write-Host "  $templateHint"
                exit 1
            }

            if ((Get-Content $manifest -Raw) -notmatch 'jetbrains\.resharper\.globaltools') {
                Write-Host 'GATE NOT WIRED: jetbrains.resharper.globaltools is not in the tool manifest.'
                Write-Host '  Fix: dotnet tool install jetbrains.resharper.globaltools'
                Write-Host "  $templateHint"
                exit 1
            }

            if ($editorConfigs.Count -eq 0) {
                Write-Warning 'No .editorconfig found - InspectCode will run with default settings rather than repo-tuned ones.'
            }
        }
    }
}
