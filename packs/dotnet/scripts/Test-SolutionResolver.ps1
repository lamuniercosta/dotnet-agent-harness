#!/usr/bin/env pwsh
# Self-test for Resolve-Solution: the single policy that decides which solution
# a command operates on. Covers the full decision matrix in throwaway temp dirs.
#
#   pwsh ./packs/dotnet/scripts/Test-SolutionResolver.ps1

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '_gate-common.ps1')

$failures = 0
$checks = 0

function Assert-Equal {
    param([string]$Name, $Expected, $Actual)
    $script:checks++
    if ($Expected -eq $Actual) {
        Write-Host "  ok    $Name"
    }
    else {
        Write-Host "  FAIL  $Name - expected '$Expected', got '$Actual'" -ForegroundColor Red
        $script:failures++
    }
}

function Assert-Null {
    param([string]$Name, $Actual)
    $script:checks++
    if ($null -eq $Actual) {
        Write-Host "  ok    $Name"
    }
    else {
        Write-Host "  FAIL  $Name - expected null, got '$Actual'" -ForegroundColor Red
        $script:failures++
    }
}

function Assert-Throws {
    param([string]$Name, [scriptblock]$Block, [string]$Fragment)
    $script:checks++
    try {
        & $Block | Out-Null
        Write-Host "  FAIL  $Name - expected an error, got none" -ForegroundColor Red
        $script:failures++
    }
    catch {
        $msg = $_.Exception.Message
        if ($Fragment -and $msg -notmatch [regex]::Escape($Fragment)) {
            Write-Host "  FAIL  $Name - threw, but message lacks '$Fragment': $msg" -ForegroundColor Red
            $script:failures++
        }
        else {
            Write-Host "  ok    $Name"
        }
    }
}

$repos = [System.Collections.ArrayList]::new()

function New-TempRepo {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("sln-resolver-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    [void]$script:repos.Add($path)
    return $path
}

try {
    # ── Explicit -Explicit always wins ─────────────────────────────────────
    Write-Host 'Explicit parameter:'
    $repo = New-TempRepo
    Set-Content -LiteralPath (Join-Path $repo 'App.sln') -Value 'sln'
    Set-Content -LiteralPath (Join-Path $repo 'Other.sln') -Value 'sln'

    Assert-Equal 'explicit path wins over ambiguous candidates' `
        (Join-Path $repo 'App.sln') `
        (Resolve-Solution -RepoRoot $repo -Explicit 'App.sln')

    Assert-Throws 'explicit path that does not exist throws' `
        { Resolve-Solution -RepoRoot $repo -Explicit 'Missing.sln' } `
        'not found'

    # ── Declared solution: in harness.yml ──────────────────────────────────
    Write-Host 'Declared solution (harness.yml):'
    $repo = New-TempRepo
    Set-Content -LiteralPath (Join-Path $repo 'App.sln') -Value 'sln'
    Set-Content -LiteralPath (Join-Path $repo 'Other.sln') -Value 'sln'
    Set-Content -LiteralPath (Join-Path $repo 'harness.yml') -Encoding UTF8 -Value 'solution: App.sln'

    # Clear the config cache so the new harness.yml is read.
    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }

    Assert-Equal 'harness.yml solution: wins over ambiguous candidates' `
        (Join-Path $repo 'App.sln') `
        (Resolve-Solution -RepoRoot $repo)

    # ── Declared solution: missing file ────────────────────────────────────
    Write-Host 'Declared solution that does not exist:'
    $repo = New-TempRepo
    Set-Content -LiteralPath (Join-Path $repo 'harness.yml') -Encoding UTF8 -Value 'solution: Gone.sln'
    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }

    Assert-Throws 'harness.yml naming a missing solution throws' `
        { Resolve-Solution -RepoRoot $repo } `
        'does not exist'

    # ── Sole candidate ─────────────────────────────────────────────────────
    Write-Host 'Sole candidate:'
    $repo = New-TempRepo
    New-Item -ItemType Directory -Path (Join-Path $repo 'src') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $repo 'src/App.sln') -Value 'sln'

    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Equal 'one candidate anywhere wins' `
        (Join-Path $repo 'src/App.sln') `
        (Resolve-Solution -RepoRoot $repo)

    # ── Unique repo-root candidate ─────────────────────────────────────────
    Write-Host 'Unique root candidate (the issue repro):'
    $repo = New-TempRepo
    Set-Content -LiteralPath (Join-Path $repo 'App.sln') -Value 'sln'
    New-Item -ItemType Directory -Path (Join-Path $repo 'tools') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $repo 'tools/Other.sln') -Value 'sln'

    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Equal 'root solution wins over nested tool solution' `
        (Join-Path $repo 'App.sln') `
        (Resolve-Solution -RepoRoot $repo)

    # ── Two at repo root ───────────────────────────────────────────────────
    Write-Host 'Two solutions at repo root:'
    $repo = New-TempRepo
    Set-Content -LiteralPath (Join-Path $repo 'One.sln') -Value 'sln'
    Set-Content -LiteralPath (Join-Path $repo 'Two.sln') -Value 'sln'

    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Throws 'two at root throws' `
        { Resolve-Solution -RepoRoot $repo } `
        "Set 'solution:'"

    # ── Two nested, no root ────────────────────────────────────────────────
    Write-Host 'Two nested, no root:'
    $repo = New-TempRepo
    New-Item -ItemType Directory -Path (Join-Path $repo 'src') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $repo 'tools') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $repo 'src/App.sln') -Value 'sln'
    Set-Content -LiteralPath (Join-Path $repo 'tools/Other.sln') -Value 'sln'

    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Throws 'two nested with no root throws' `
        { Resolve-Solution -RepoRoot $repo } `
        "Set 'solution:'"

    # ── Same-basename .sln/.slnx pair at root ──────────────────────────────
    Write-Host 'Same-basename .sln/.slnx pair at root:'
    $repo = New-TempRepo
    Set-Content -LiteralPath (Join-Path $repo 'App.sln') -Value 'sln'
    Set-Content -LiteralPath (Join-Path $repo 'App.slnx') -Value 'slnx'

    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Throws 'sln/slnx pair at root throws' `
        { Resolve-Solution -RepoRoot $repo } `
        "Set 'solution:'"

    # ── No solution at all ─────────────────────────────────────────────────
    Write-Host 'No solution:'
    $repo = New-TempRepo
    Set-Content -LiteralPath (Join-Path $repo 'App.csproj') -Value 'proj'

    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Null 'no solution returns null' `
        (Resolve-Solution -RepoRoot $repo)

    # ── Decoy under artifacts/ is excluded ─────────────────────────────────
    Write-Host 'Decoy under artifacts/:'
    $repo = New-TempRepo
    Set-Content -LiteralPath (Join-Path $repo 'App.sln') -Value 'sln'
    New-Item -ItemType Directory -Path (Join-Path $repo 'artifacts') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $repo 'artifacts/Stale.sln') -Value 'sln'

    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Equal 'artifacts/ decoy is excluded' `
        (Join-Path $repo 'App.sln') `
        (Resolve-Solution -RepoRoot $repo)

    # ── Refusal messages list candidates ───────────────────────────────────
    Write-Host 'Refusal messages:'
    $repo = New-TempRepo
    New-Item -ItemType Directory -Path (Join-Path $repo 'src') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $repo 'tools') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $repo 'src/A.sln') -Value 'sln'
    Set-Content -LiteralPath (Join-Path $repo 'tools/B.sln') -Value 'sln'

    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    $threw = $false; $msg = ''
    try { Resolve-Solution -RepoRoot $repo | Out-Null } catch { $threw = $true; $msg = $_.Exception.Message }
    $script:checks++
    if ($threw -and $msg -match 'A\.sln' -and $msg -match 'B\.sln') {
        Write-Host "  ok    refusal lists both candidates"
    }
    else {
        Write-Host "  FAIL  refusal lists both candidates - threw=$threw msg=$msg" -ForegroundColor Red
        $script:failures++
    }

    # ── #79: nested checkouts are not part of the repo under analysis ────────────
    Write-Host 'Nested checkouts (#79):'
    $repo = New-TempRepo
    New-Item -ItemType Directory -Path (Join-Path $repo 'src') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $repo 'src/App.csproj') -Value '<Project />'

    # A .csproj inside an in-repo agent worktree must be invisible to discovery.
    $nested = Join-Path $repo '.claude/worktrees/agent-x/src'
    New-Item -ItemType Directory -Path $nested -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $nested 'Nested.csproj') -Value '<Project />'
    Set-Content -LiteralPath (Join-Path (Join-Path $repo '.claude/worktrees/agent-x') 'Directory.Build.props') -Value '<Project />'
    Set-Content -LiteralPath (Join-Path (Join-Path $repo '.claude/worktrees/agent-x') '.editorconfig') -Value 'root = true'

    Assert-Equal 'an in-repo .claude/worktrees path is excluded' `
        $true (Test-HarnessExcludedPath -Path (Join-Path $nested 'Nested.csproj') -RepoRoot $repo)
    Assert-Equal 'a normal source path is NOT excluded' `
        $false (Test-HarnessExcludedPath -Path (Join-Path $repo 'src/App.csproj') -RepoRoot $repo)
    Assert-Equal 'build output is still excluded' `
        $true (Test-HarnessExcludedPath -Path (Join-Path $repo 'src/bin/Debug/App.csproj') -RepoRoot $repo)

    # Discovery helpers must agree with the predicate.
    $discoveredConfigs = @(Get-BuildConfigFiles -RepoRoot $repo | ForEach-Object { $_.FullName })
    Assert-Equal 'Get-BuildConfigFiles skips the nested worktree' `
        $false ([bool]($discoveredConfigs -match 'worktrees'))
    $discoveredEditorConfigs = @(Get-EditorConfigFiles -RepoRoot $repo | ForEach-Object { $_.FullName })
    Assert-Equal 'Get-EditorConfigFiles skips the nested worktree' `
        $false ([bool]($discoveredEditorConfigs -match 'worktrees'))

    # ── #79 round 2: a RepoRoot that is itself <repo>.worktrees/<task> ───────────
    # The harness's default task layout. The checkout's own files must stay
    # discoverable; only nested checkouts BELOW it are excluded.
    Write-Host 'Task worktree as RepoRoot (#79 round 2):'
    $wtParent = Join-Path ([System.IO.Path]::GetTempPath()) ("gate-excl-{0}" -f [guid]::NewGuid())
    $taskRoot = Join-Path $wtParent 'myrepo.worktrees/bug-1-fix'
    New-Item -ItemType Directory -Path (Join-Path $taskRoot 'src') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $taskRoot 'src/App.csproj') -Value '<Project />'
    Set-Content -LiteralPath (Join-Path $taskRoot 'Directory.Build.props') -Value '<Project />'
    Set-Content -LiteralPath (Join-Path $taskRoot '.editorconfig') -Value 'root = true'

    try {
        Assert-Equal 'a task worktree does not exclude its own source' `
            $false (Test-HarnessExcludedPath -Path (Join-Path $taskRoot 'src/App.csproj') -RepoRoot $taskRoot)
        Assert-Equal 'a task worktree does not exclude its own build props' `
            $false (Test-HarnessExcludedPath -Path (Join-Path $taskRoot 'Directory.Build.props') -RepoRoot $taskRoot)

        $wtConfigs = @(Get-BuildConfigFiles -RepoRoot $taskRoot | ForEach-Object { $_.FullName })
        Assert-Equal 'Get-BuildConfigFiles finds the task worktree own files' `
            $true ($wtConfigs.Count -gt 0)
        $wtEditor = @(Get-EditorConfigFiles -RepoRoot $taskRoot | ForEach-Object { $_.FullName })
        Assert-Equal 'Get-EditorConfigFiles finds the task worktree own .editorconfig' `
            $true ($wtEditor.Count -gt 0)

        # Nested checkouts BELOW the task worktree are still excluded.
        $deepClaude = Join-Path $taskRoot '.claude/worktrees/agent-y/src'
        New-Item -ItemType Directory -Path $deepClaude -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $deepClaude 'Deep.csproj') -Value '<Project />'
        Assert-Equal 'a nested .claude/worktrees below a task worktree is excluded' `
            $true (Test-HarnessExcludedPath -Path (Join-Path $deepClaude 'Deep.csproj') -RepoRoot $taskRoot)

        $deepWt = Join-Path $taskRoot 'inner.worktrees/other/src'
        New-Item -ItemType Directory -Path $deepWt -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $deepWt 'Other.csproj') -Value '<Project />'
        Assert-Equal 'a nested *.worktrees below a task worktree is excluded' `
            $true (Test-HarnessExcludedPath -Path (Join-Path $deepWt 'Other.csproj') -RepoRoot $taskRoot)

        $wtConfigsAfter = @(Get-BuildConfigFiles -RepoRoot $taskRoot | ForEach-Object { $_.FullName })
        Assert-Equal 'nested checkout files do not leak into task worktree discovery' `
            $false ([bool]($wtConfigsAfter -match 'worktrees[\\/](agent-y|other)'))
    }
    finally {
        Remove-Item -LiteralPath $wtParent -Recurse -Force -ErrorAction SilentlyContinue
    }

    # ── #79 round 3: a nested checkout's solution must not become the gate target ─
    # Resolve-BuildTarget prefers a resolved solution over project candidates, so an
    # unfiltered Resolve-Solution would hand it a nested worktree's .sln.
    Write-Host 'Nested solution must not become the gate target (#79 round 3):'
    $repo = New-TempRepo
    New-Item -ItemType Directory -Path (Join-Path $repo 'src') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $repo 'src/App.csproj') -Value '<Project />'
    $nestedWt = Join-Path $repo 'inner.worktrees/task-x'
    New-Item -ItemType Directory -Path $nestedWt -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $nestedWt 'Nested.sln') -Value 'Microsoft Visual Studio Solution File, Format Version 12.00'

    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Null 'a nested worktree solution is not discovered' `
        (Resolve-Solution -RepoRoot $repo)
    Assert-Equal 'Resolve-BuildTarget falls back to the outer project' `
        (Join-Path $repo 'src/App.csproj') (Resolve-BuildTarget -RepoRoot $repo)

    # Same for a nested .claude/worktrees solution.
    $nestedClaude = Join-Path $repo '.claude/worktrees/agent-z'
    New-Item -ItemType Directory -Path $nestedClaude -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $nestedClaude 'Agent.sln') -Value 'Microsoft Visual Studio Solution File, Format Version 12.00'
    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Null 'a nested .claude/worktrees solution is not discovered' `
        (Resolve-Solution -RepoRoot $repo)

    Write-Host 'Build target fallback depth:'
    $repo = New-TempRepo
    $deepDir = Join-Path $repo 'src/tools/nested'
    New-Item -ItemType Directory -Path $deepDir -Force | Out-Null
    $deepProject = Join-Path $deepDir 'Deep.csproj'
    Set-Content -LiteralPath $deepProject -Value '<Project />'
    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Equal 'Resolve-BuildTarget falls back below depth 2 when no shallow project exists' `
        $deepProject (Resolve-BuildTarget -RepoRoot $repo)

    $repo = New-TempRepo
    New-Item -ItemType Directory -Path (Join-Path $repo 'src') -Force | Out-Null
    $shallowProject = Join-Path $repo 'src/Shallow.csproj'
    Set-Content -LiteralPath $shallowProject -Value '<Project />'
    $deeperDir = Join-Path $repo 'src/deep/nested'
    New-Item -ItemType Directory -Path $deeperDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $deeperDir 'Deeper.csproj') -Value '<Project />'
    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Equal 'Resolve-BuildTarget keeps the shallow project when one resolves' `
        $shallowProject (Resolve-BuildTarget -RepoRoot $repo)

    $repo = New-TempRepo
    $excludedDeepDir = Join-Path $repo 'src/obj/deep'
    New-Item -ItemType Directory -Path $excludedDeepDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $excludedDeepDir 'Hidden.csproj') -Value '<Project />'
    if (Test-Path variable:script:HarnessConfigCache) { Remove-Variable -Scope script -Name HarnessConfigCache }
    Assert-Throws 'Resolve-BuildTarget deep fallback still excludes obj' `
        { Resolve-BuildTarget -RepoRoot $repo } `
        'No .sln, .slnx, or .csproj found'

    Write-Host 'Target path boundary matching:'
    $targetRepo = New-TempRepo
    Assert-Equal 'exact relative target matches' $true (Test-TargetsFile -IssuePath 'src/Foo.cs' -TargetFiles @('src/Foo.cs') -RepoRoot $targetRepo)
    Assert-Equal 'path with separator boundary matches suffix target' $true (Test-TargetsFile -IssuePath 'src/Foo.cs' -TargetFiles @('Foo.cs') -RepoRoot $targetRepo)
    Assert-Equal 'path without separator boundary does not match suffix target' $false (Test-TargetsFile -IssuePath 'src/BarFoo.cs' -TargetFiles @('Foo.cs') -RepoRoot $targetRepo)

    Write-Host 'Resolve-BaseRef remote handling:'
    $gitRepo = New-TempRepo
    git -C $gitRepo init --quiet --initial-branch=main | Out-Null
    git -C $gitRepo config user.email 'test@example.invalid' | Out-Null
    git -C $gitRepo config user.name 'Test' | Out-Null
    Set-Content -LiteralPath (Join-Path $gitRepo 'a.txt') -Value 'a'
    git -C $gitRepo add a.txt | Out-Null
    git -C $gitRepo commit --quiet -m 'init' | Out-Null
    $headSha = (git -C $gitRepo rev-parse HEAD).Trim()
    git -C $gitRepo update-ref refs/remotes/origin/main $headSha | Out-Null
    git -C $gitRepo symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main | Out-Null
    git -C $gitRepo update-ref refs/remotes/upstream/develop $headSha | Out-Null
    git -C $gitRepo symbolic-ref refs/remotes/upstream/HEAD refs/remotes/upstream/develop | Out-Null
    Assert-Equal 'default remote resolves origin/HEAD' 'origin/main' (Resolve-BaseRef -RepoRoot $gitRepo -Explicit '')
    Assert-Equal 'explicit remote resolves upstream/HEAD' 'upstream/develop' (Resolve-BaseRef -RepoRoot $gitRepo -Explicit '' -Remote 'upstream')
}
finally {
    foreach ($r in $repos) {
        Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
if ($failures -gt 0) {
    Write-Host "$failures of $checks checks FAILED." -ForegroundColor Red
    exit 1
}

Write-Host "All $checks checks passed."
exit 0
