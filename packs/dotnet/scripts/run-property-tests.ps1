#!/usr/bin/env pwsh
# Runs xUnit tests tagged with Category=Property (FsCheck property tests).
# Exits 1 when any property test fails or the run could not be interpreted;
# 0 when all pass; 2 (SKIPPED) when none are tagged, or all matched ones skipped.
#
# When there are two or more targets the BUILD is shared: the target projects
# are built once through a temporary MSBuild project, then each runs its own
# `dotnet test --no-build` and is classified separately. One target, or a shared
# build that fails, keeps the serial per-project `dotnet test` path.
#
# Usage:
#   ./scripts/run-property-tests.ps1
#   ./scripts/run-property-tests.ps1 -Project tests/My.UnitTests/My.UnitTests.csproj

[CmdletBinding()]
param(
    [string]$Project = '',
    [string]$Category = 'Property',
    [switch]$NoBuild,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_gate-common.ps1')

if ($Help) {
    Write-Output @"
Usage: run-property-tests.ps1 [OPTIONS]

Runs dotnet test with filter Category=Property, ONE RUN AND ONE RESULT PER
TEST PROJECT. Every discovered test project is covered without naming them.

When there are two or more targets the build is shared and the test runs
overlap: the target projects are built exactly once through a temporary
MSBuild project, then each runs `dotnet test --no-build` in parallel (at most
four at once). One target, or a shared build that fails, uses the serial path
that builds and runs each project through `dotnet test` as before.

Per project on purpose: a whole-solution run interleaves each assembly's
output, and the signals that classify a run are per assembly while the exit
code is not - which made "this assembly had no matching tests" and "that
assembly died before reporting" indistinguishable. Only the build is shared;
the runs and results stay per project.

OPTIONS:
  -Project <path>   A single test .csproj (default: every discovered one).
                    A solution is rejected - omit -Project instead.
  -Category <name>  Trait category to filter on (default: Property)
  -NoBuild          Skip the build. Only right after a build of the current code,
                    such as in /verify; a stale or missing binary would test old code.
  -Help             Show this help

EXAMPLES:
  ./scripts/run-property-tests.ps1
  ./scripts/run-property-tests.ps1 -Project tests/My.UnitTests/My.UnitTests.csproj
"@
    exit 0
}

$repoRoot = Get-RepoRoot

$propertyTestsEnabled = Get-HarnessValue 'gates.propertyTests.enabled' -RepoRoot $repoRoot

if (-not $propertyTestsEnabled) {
    Write-Host 'Property tests: SKIPPED - disabled in harness.yml (gates.propertyTests.enabled: false).'
    exit 2
}

# One run per project, deliberately.
#
# Running the whole solution in a single `dotnet test` interleaves every
# assembly's output, and the signals that classify a run - the no-match message,
# the counts - are per assembly while the exit code is not. That made "this
# assembly had no matching tests" indistinguishable from "that assembly died
# before reporting", which produced a SKIPPED verdict over a solution whose
# property tests had passed, and later a SKIPPED verdict over a failed run.
#
# Enumerating projects gives every project its own `dotnet test` and its own
# result, so there is no interleaving to untangle. When there are two or more
# targets, only the BUILD is shared: the target projects are built once through
# a temporary MSBuild project, then each runs with `--no-build` in parallel.
# A single target, or a shared build that fails, keeps the serial path.
# @() at every assignment, not inside Get-TestProjects: PowerShell unwraps a
# one-element array on return, and `.Count` on the resulting string throws under
# Set-StrictMode. A repo with exactly one test project - the common shape - would
# crash before running anything, and the fixture's two projects hid it.
#                    vvv wraps the WHOLE conditional, not each branch: a branch
# emitting a one-element array still unwraps to a string on its way out of the
# if-expression, which is how this same trap survived being "fixed" once already.
$targets = @(if ($Project) {
    # A solution is rejected rather than silently reinterpreted. Expanding it to
    # every test project in the repo would run projects outside the named
    # solution, so a scoped request could fail on something it never asked about.
    # A single .csproj, nothing else. Resolve-BuildTarget accepts any path that
    # exists, so a solution OR a directory would otherwise become one dotnet test
    # spanning several projects - the interleaved run this design exists to avoid,
    # re-entered through the one argument that looks like it narrows scope.
    if ($Project -notmatch '\.csproj$') {
        Write-Host 'GATE COULD NOT RUN: -Project takes a single test .csproj.' -ForegroundColor Red
        Write-Host "  Got: $Project"
        Write-Host '  A solution or a directory would run several projects in one pass, and'
        Write-Host '  their output cannot be told apart afterwards. Name one .csproj, or omit'
        Write-Host '  -Project to run every discovered test project - each is run separately.'
        exit 1
    }
    Resolve-BuildTarget -RepoRoot $repoRoot -Explicit $Project
}
else {
    # Resolve-Solution throws when multiple candidates have no unique root.
    # Surfaced as a gate verdict rather than a raw PowerShell error.
    try {
        Get-TestProjects -RepoRoot $repoRoot
    }
    catch {
        Write-Host 'GATE COULD NOT RUN: could not determine what to run.' -ForegroundColor Red
        Write-Host "  $($_.Exception.Message)"
        exit 1
    }
})

# No fallback to running the solution: that is the interleaved path this design
# exists to avoid, and it would be re-entered exactly when discovery is already
# known to be unreliable. Discovery reads each .csproj for the test SDK or
# IsTestProject, so a repo declaring either only in Directory.Build.props finds
# nothing - which is a configuration problem to report, not to paper over.
if ($targets.Count -eq 0) {
    Write-Host 'GATE COULD NOT RUN: no test projects found.' -ForegroundColor Red
    Write-Host '  Looked for .csproj files referencing Microsoft.NET.Test.Sdk or setting'
    Write-Host '  <IsTestProject>true</IsTestProject>. Both are inherited if they live only'
    Write-Host '  in Directory.Build.props, where this cannot see them.'
    Write-Host '  Fix: set <IsTestProject>true</IsTestProject> in each test .csproj, or pass'
    Write-Host '  -Project <path-to-test.csproj>.'
    exit 1
}

function ConvertTo-MsBuildIncludePath {
    param([Parameter(Mandatory)][string]$Path)

    # MSBuild unescapes %XX before evaluating the item, so every MSBuild special
    # character in a path has to be encoded. XML escaping follows so the value is
    # also valid inside the attribute.
    $escaped = $Path
    foreach ($ch in @('%', ';', '$', '@', "'", '(', ')', '*', '?')) {
        $escaped = $escaped.Replace($ch, ('%{0:X2}' -f [int][char]$ch))
    }
    return $escaped.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;')
}

function Write-TestProjectResult {
    # Shared by the serial and parallel paths: prints the project header and its
    # captured output, classifies that project's run, and folds it into the run
    # totals. One project, one result; no two projects share a classification.
    param(
        [Parameter(Mandatory)][string]$Target,
        [string[]]$Output = @(),
        [int]$ExitCode = 0
    )

    $name = Split-Path $Target -Leaf
    Write-Host "Property tests: $name (Category=$Category)..."

    $Output | ForEach-Object { Write-Host $_ }

    $outcome = Get-TestRunOutcome -Output $Output -ExitCode $ExitCode
    $script:skippedTotal += $outcome.Skipped

    switch ($outcome.Outcome) {
        'Ran' {
            $script:ran += $outcome.Executed
            if ($ExitCode -ne 0) { $script:failed += $name }
        }
        'NothingMatched' { }
        default { $script:unreadable += "$name ($($outcome.Outcome), exit $ExitCode)" }
    }
}

$tempBuildDir = $null
Push-Location $repoRoot
try {
    $ran = 0
    $skippedTotal = 0
    $failed = @()
    $unreadable = @()

    $sharedBuildOk = $false

    # With -NoBuild the caller has already built this code, so skip the build
    # here and pass --no-build to every run below, parallel or serial.
    $noBuildArgs = [string[]]@()
    if ($NoBuild) {
        $noBuildArgs = [string[]]@('--no-build')
        $sharedBuildOk = $true
    }
    elseif ($targets.Count -ge 2) {
        # Build exactly the target projects once, not the solution: a solution
        # configuration can leave a project out and --no-build would then test a
        # stale dll. Restore and Build are two calls on purpose because restore
        # writes files the build must evaluate afresh.
        $tempBuildDir = Join-Path ([System.IO.Path]::GetTempPath()) ("property-gate-build-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tempBuildDir -Force | Out-Null
        $tempBuildProject = Join-Path $tempBuildDir 'property-gate.proj'

        $targetItems = @(
            foreach ($target in $targets) {
                $include = ConvertTo-MsBuildIncludePath -Path (Resolve-Path -LiteralPath $target).Path
                "    <Target_ Include=`"$include`" />"
            }
        )
        $buildXml = @(
            '<Project DefaultTargets="Build">'
            '  <ItemGroup>'
            $targetItems
            '  </ItemGroup>'
            '  <Target Name="Restore">'
            '    <MSBuild Projects="@(Target_)" Targets="Restore" BuildInParallel="false" />'
            '  </Target>'
            '  <Target Name="Build">'
            '    <MSBuild Projects="@(Target_)" Targets="Build" BuildInParallel="true" />'
            '  </Target>'
            '</Project>'
        ) -join "`n"
        [System.IO.File]::WriteAllText($tempBuildProject, $buildXml + "`n", [System.Text.UTF8Encoding]::new($false))

        $restoreExit = 1
        try {
            $restoreOutput = @(& dotnet msbuild $tempBuildProject -t:Restore -v:minimal -nologo 2>&1 | ForEach-Object { $_.ToString() })
            $restoreExit = $LASTEXITCODE
        }
        catch {
            $restoreExit = 1
        }

        $buildExit = 1
        if ($restoreExit -eq 0) {
            try {
                $buildOutput = @(& dotnet msbuild $tempBuildProject -t:Build -m 2>&1 | ForEach-Object { $_.ToString() })
                $buildExit = $LASTEXITCODE
            }
            catch {
                $buildExit = 1
            }
        }

        if ($restoreExit -eq 0 -and $buildExit -eq 0) {
            $sharedBuildOk = $true
        }
        else {
            Write-Host 'Property tests: shared build failed - falling back to building each project separately.'
        }
    }

    if ($targets.Count -ge 2 -and $sharedBuildOk) {
        # Filter arguments are computed before the parallel block: functions are
        # not visible inside ForEach-Object -Parallel. Each run captures its own
        # output array and exit code, so no project's output is mixed with another's.
        $testJobs = @(
            foreach ($target in $targets) {
                [PSCustomObject]@{
                    Target = $target
                    FilterArgs = @(Get-TestFilterArguments -Project $target -Category $Category)
                }
            }
        )

        $testResults = @(
            $testJobs | ForEach-Object -Parallel {
                Set-Location -LiteralPath $using:repoRoot
                $filterArgs = @($_.FilterArgs)
                $output = @(dotnet test $_.Target --no-build @filterArgs --verbosity minimal 2>&1 | ForEach-Object { $_.ToString() })
                $exitCode = $LASTEXITCODE
                [PSCustomObject]@{
                    Target = $_.Target
                    Output = $output
                    ExitCode = $exitCode
                }
            } -ThrottleLimit 4
        )

        $resultsByTarget = @{}
        foreach ($result in $testResults) {
            if ($null -ne $result -and $result.Target) {
                $resultsByTarget[$result.Target] = $result
            }
        }

        foreach ($target in $targets) {
            if ($resultsByTarget.ContainsKey($target)) {
                $result = $resultsByTarget[$target]
                Write-TestProjectResult -Target $target -Output @($result.Output) -ExitCode $result.ExitCode
            }
            else {
                # A missing result for a target is unreadable, never a pass.
                Write-TestProjectResult -Target $target -Output @() -ExitCode 1
            }
        }
    }
    else {
        foreach ($target in $targets) {
            $filterArgs = Get-TestFilterArguments -Project $target -Category $Category
            $output = dotnet test $target @filterArgs @noBuildArgs --verbosity minimal 2>&1 | ForEach-Object { $_.ToString() }
            $exitCode = $LASTEXITCODE
            Write-TestProjectResult -Target $target -Output @($output) -ExitCode $exitCode
        }
    }

    # An unreadable run is not a skip and not a pass. Reported first: if one
    # project could not be interpreted, no verdict over the rest is trustworthy.
    if ($unreadable.Count -gt 0) {
        Write-Host ''
        Write-Host 'GATE COULD NOT RUN: a test project produced no readable result.' -ForegroundColor Red
        foreach ($u in $unreadable) { Write-Host "  $u" }
        Write-Host '  Nothing accounts for the missing tests - a build error, a crashed test host,'
        Write-Host '  or an assembly that could not be discovered.'
        Write-Host "  Run it directly to see why: dotnet test <project> with the filter the run used (see its line above)."
        exit 1
    }

    if ($failed.Count -gt 0) {
        Write-Host ''
        Write-Host "Property tests: FAILED in $($failed -join ', ') ($ran test(s) executed)."
        exit 1
    }

    if ($ran -gt 0) {
        Write-Host ''
        Write-Host "Property tests: passed ($ran test(s) executed across $($targets.Count) project(s))."
        exit 0
    }

    # Nothing executed anywhere. SKIPPED (exit 2), never passed - a gate that
    # verified nothing has not earned a green verdict.
    Write-Host ''
    if ($skippedTotal -gt 0) {
        # They exist and are tagged; they just never ran. Telling someone to add
        # property tests they already have sends them the wrong way.
        Write-Host "Property tests: SKIPPED - $skippedTotal test(s) matched but every one was skipped."
        Write-Host '  Nothing was verified. Remove the Skip attribute, or set'
        Write-Host '  gates.propertyTests.enabled: false in harness.yml to opt out deliberately.'
        exit 2
    }

    Write-Host "Property tests: SKIPPED - no tests tagged Category=$Category."
    Write-Host '  The refactor gate expects property tests for pure/domain logic.'
    Write-Host "  Add FsCheck properties tagged [Trait(`"Category`",`"$Category`")], or set"
    Write-Host '  gates.propertyTests.enabled: false in harness.yml to opt out deliberately.'
    exit 2
}
finally {
    Pop-Location
    if ($tempBuildDir -and (Test-Path -LiteralPath $tempBuildDir)) {
        Remove-Item -LiteralPath $tempBuildDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
