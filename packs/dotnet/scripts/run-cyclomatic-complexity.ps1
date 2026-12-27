#!/usr/bin/env pwsh
# Runs CA1502 cyclomatic complexity analysis on changed or specified C# files.
# Exits 1 when any method exceeds the threshold in CodeMetricsConfig.txt; 0 when clean; 2 (SKIPPED) when no files changed.
# Exits 1 (without analyzing) when CA1502 is not actually enabled - see Assert-GateWired.
#
# Usage:
#   ./scripts/run-cyclomatic-complexity.ps1
#   ./scripts/run-cyclomatic-complexity.ps1 -BaseRef development
#   ./scripts/run-cyclomatic-complexity.ps1 -Files "src/Foo.cs","tests/Bar.cs"
#   ./scripts/run-cyclomatic-complexity.ps1 -Threshold 6
#   ./scripts/run-cyclomatic-complexity.ps1 -All

[CmdletBinding()]
param(
    [string]$BaseRef = '',
    [string[]]$Files = @(),
    [int]$Threshold = 0,
    [string]$Solution = '',
    [switch]$All,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_gate-common.ps1')

if ($Help) {
    Write-Output @"
Usage: run-cyclomatic-complexity.ps1 [OPTIONS]

Runs CA1502 cyclomatic complexity analysis on new or modified C# files.

Threshold is configured in CodeMetricsConfig.txt at the repository root (default: 15).
Implementation gate is 15; the refactor gate is stricter - pass -Threshold 6.

OPTIONS:
  -BaseRef <branch>   Git ref to diff against (default: the repo's default branch)
  -Files <paths...>   Explicit repo-relative .cs file paths to check
  -Threshold <n>      Override CA1502 threshold (default: CodeMetricsConfig.txt)
  -Solution <path>    Solution/project to build (default: auto-discovered)
  -All                Check the full solution (no file filter)
  -Help               Show this help

EXAMPLES:
  ./scripts/run-cyclomatic-complexity.ps1
  ./scripts/run-cyclomatic-complexity.ps1 -Threshold 6
  ./scripts/run-cyclomatic-complexity.ps1 -Files tests/MyTest.cs
"@
    exit 0
}

function Get-ConfiguredThreshold {
    param([string]$RepoRoot)

    $configPath = Join-Path $RepoRoot 'CodeMetricsConfig.txt'
    if (-not (Test-Path $configPath)) {
        return 15
    }

    $match = Select-String -Path $configPath -Pattern '^\s*CA1502\s*:\s*(\d+)\s*$' |
        Select-Object -First 1

    if ($match) {
        return [int]$match.Matches[0].Groups[1].Value
    }

    return 15
}

function Write-ThresholdSwapStamp {
    param([string]$RepoRoot)

    # A fresh stamp before the swap and before restoring it changes the reuse
    # key of any overlapping normal run, so it stores nothing built against
    # the swapped CodeMetricsConfig.txt. Same file _gate-common.ps1 reads.
    # Outside a git work tree no reuse ever happens, so there is no stamp
    # to write; only a failed write inside a git tree is an error.
    $insideOut = @(& git -C $RepoRoot rev-parse --is-inside-work-tree 2>$null)
    $insideExit = $LASTEXITCODE
    if ($insideExit -ne 0 -or -not $insideOut) { return }
    if (($insideOut | Select-Object -First 1).ToString().Trim() -ne 'true') { return }
    try {
        $gitDirOut = @(& git -C $RepoRoot rev-parse --absolute-git-dir 2>$null)
        if ($LASTEXITCODE -ne 0 -or -not $gitDirOut) { throw 'could not resolve the git directory' }
        $gitDir = ($gitDirOut | Select-Object -First 1).ToString().Trim()
        $cacheDir = Join-Path $gitDir 'harness-cache'
        [System.IO.Directory]::CreateDirectory($cacheDir) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $cacheDir 'threshold-swap-stamp.txt'), [guid]::NewGuid().ToString('N'))
    }
    catch {
        throw "could not write the threshold-swap stamp in $RepoRoot ($($_.Exception.Message)); refusing to swap CodeMetricsConfig.txt without it."
    }
}

function Parse-Ca1502Issue {
    <#
      Locale-tolerant. The CA1502 message body is translated, so rather than
      matching English prose we take the quoted tokens: the first is the member
      name, the first purely-numeric one is the complexity.
    #>
    param([string]$Line)

    if ($Line -notmatch '^(?<path>.+?)\((?<line>\d+),\d+\):\s+(?<level>warning|error)\s+CA1502:\s+(?<rest>.+)$') {
        return $null
    }

    # Capture every field now: the -match inside the loop below resets $Matches.
    # Strip any MSBuild node prefix ("2>C:\path\File.cs") off the path.
    $rest = $Matches.rest
    $path = $Matches.path -replace '^\d+>', ''
    $lineNumber = [int]$Matches.line
    $level = $Matches.level.ToUpperInvariant()

    $quoted = [regex]::Matches($rest, "'([^']*)'")
    if ($quoted.Count -lt 2) {
        return $null
    }

    $member = $quoted[0].Groups[1].Value
    $complexity = $null
    for ($i = 1; $i -lt $quoted.Count; $i++) {
        $value = $quoted[$i].Groups[1].Value
        if ($value -match '^\d+$') {
            $complexity = [int]$value
            break
        }
    }

    if ($null -eq $complexity) {
        return $null
    }

    return [PSCustomObject]@{
        Path       = $path.Replace('\', '/')
        Line       = $lineNumber
        Level      = $level
        Member     = $member
        Complexity = $complexity
    }
}

$repoRoot = Get-RepoRoot

# Refuse to run at all if CA1502 is not enabled - a pass here would be a lie.
Assert-GateWired -RepoRoot $repoRoot -Gate 'cyclomatic'

$solutionPath = Resolve-BuildTarget -RepoRoot $repoRoot -Explicit $Solution
$baseRef = Resolve-BaseRef -RepoRoot $repoRoot -Explicit $BaseRef
$threshold = if ($Threshold -gt 0) { $Threshold } else { Get-ConfiguredThreshold -RepoRoot $repoRoot }

$analyzeAll = Resolve-AnalysisScope -RepoRoot $repoRoot -All ([bool]$All) -Files $Files

$targetFiles = @()
if ($analyzeAll) {
    Write-Host 'Cyclomatic complexity: analyzing full solution.'
}
else {
    $targetFiles = @(Get-TargetCsFiles -RepoRoot $repoRoot -BaseRef $baseRef -Files $Files)
}
$All = $analyzeAll

# SKIPPED (exit 2), not passed (exit 0). See run-roslyn-analyzers.ps1 - the same
# reasoning applies: nothing changed means nothing was measured.
if (-not $All -and $targetFiles.Count -eq 0) {
    Write-Host "Cyclomatic complexity: SKIPPED - no .cs files changed against $baseRef."
    Write-Host '  Nothing was verified. Run with -All to check the whole solution.'
    exit 2
}

# CA1502 decides what to EMIT from CodeMetricsConfig.txt - the analyzer never
# sees -Threshold. Filtering parsed output is not enough: at the configured 15,
# a -Threshold 6 run would never see anything between 7 and 15. So swap the
# config for the duration of the build (after the incremental solution build,
# before the owning-project rebuilds or full fallback) and restore it afterwards.
$configPath = Join-Path $repoRoot 'CodeMetricsConfig.txt'
$swapState = @{ Needed = ($threshold -ne (Get-ConfiguredThreshold -RepoRoot $repoRoot)); Done = $false; Backup = $null; WriteTime = $null }
$beforeAnalysis = {
    if (-not $swapState.Needed -or $swapState.Done) { return }
    $backup = Get-Content $configPath -Raw
    $swapped = $backup -replace '(?m)^\s*CA1502\s*:\s*\d+\s*$', "CA1502: $threshold"
    if ($swapped -eq $backup) {
        $swapped = $backup.TrimEnd() + "`nCA1502: $threshold`n"
    }
    Write-ThresholdSwapStamp -RepoRoot $repoRoot
    $swapState.WriteTime = (Get-Item -LiteralPath $configPath).LastWriteTimeUtc
    $swapState.Backup = $backup
    Set-Content -Path $configPath -Value $swapped -NoNewline
    $swapState.Done = $true
}

Push-Location $repoRoot
try {
    if (-not $All) {
        Write-Host "Cyclomatic complexity: checking $($targetFiles.Count) file(s) (threshold > $threshold, base $baseRef):"
        $targetFiles | ForEach-Object { Write-Host "  $_" }
    }
    else {
        Write-Host "Cyclomatic complexity: checking full solution (threshold > $threshold)."
    }

    Write-Host 'Cyclomatic complexity: checking analyzer build output (compiles if inputs changed; this may take a minute)...'
    $buildArgs = @{
        RepoRoot = $repoRoot
        SolutionPath = $solutionPath
        TargetFiles = $targetFiles
        All = [bool]$All
    }
    if ($swapState.Needed) {
        $buildArgs.BeforeAnalysis = $beforeAnalysis
    }
    $build = Invoke-AnalyzerBuild @buildArgs
    $buildOutput = $build.Output
    $buildExit = $build.ExitCode

    if ($buildExit -ne 0) {
        $nonCaErrors = $buildOutput | Where-Object {
            $_ -match ':\s+error\s+' -and $_ -notmatch 'CA1502'
        }

        if ($nonCaErrors) {
            Write-Host 'Cyclomatic complexity: build failed with compiler errors. Fix build errors and retry.'
            $nonCaErrors | Select-Object -First 10 | ForEach-Object { Write-Host "  $_" }
            exit 1
        }
    }

    # MSBuild reports the same diagnostic once per build node / target framework,
    # so the same method can appear several times. Collapse to one per site.
    $issues = @(
        $buildOutput |
            ForEach-Object { Parse-Ca1502Issue -Line $_ } |
            Where-Object { $_ -ne $null -and $_.Complexity -gt $threshold } |
            Sort-Object Path, Line, Member -Unique
    )

    if (-not $All) {
        $issues = @($issues | Where-Object { Test-TargetsFile -IssuePath $_.Path -TargetFiles $targetFiles -RepoRoot $repoRoot })
    }

    if ($issues.Count -eq 0) {
        Write-Host "Cyclomatic complexity: passed (no methods exceed threshold of $threshold)."
        exit 0
    }

    Write-Host "Cyclomatic complexity: FAILED - $($issues.Count) method(s) exceed threshold of ${threshold}:"
    foreach ($issue in $issues) {
        $relativePath = if ([System.IO.Path]::IsPathRooted($issue.Path)) {
            [System.IO.Path]::GetRelativePath($repoRoot, $issue.Path).Replace('\', '/')
        }
        else {
            $issue.Path
        }

        Write-Host "  ${relativePath}:$($issue.Line) [$($issue.Level)] $($issue.Member) - complexity $($issue.Complexity) (max $threshold)"
    }

    Write-Host ''
    Write-Host "Threshold is configured in CodeMetricsConfig.txt (CA1502: $threshold)."
    Write-Host 'Fix by extracting helpers / early returns / guard clauses - not by suppressing.'
    exit 1
}
finally {
    Pop-Location
    if ($null -ne $swapState.Backup) {
        $stampError = $null
        try { Write-ThresholdSwapStamp -RepoRoot $repoRoot }
        catch { $stampError = $_.Exception.Message }
        Set-Content -Path $configPath -Value $swapState.Backup -NoNewline
        # Every project lists this file as an input. A new timestamp on unchanged
        # content would make the next incremental build recompile the solution.
        (Get-Item -LiteralPath $configPath).LastWriteTimeUtc = $swapState.WriteTime
        if ($null -ne $stampError) {
            throw "CodeMetricsConfig.txt was restored, but the threshold-swap stamp could not be written before restoring it: $stampError"
        }
    }
}
