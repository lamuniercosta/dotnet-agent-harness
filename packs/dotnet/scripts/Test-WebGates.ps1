#!/usr/bin/env pwsh
# Self-test for run-web-gates.ps1.
#
# Each case builds a throwaway git repo with harness.yml, a web/package.json
# and fake step scripts. The fakes print tagged lines and exit with
# the code the case chose, so no real lint, tsc, test runner or build runs.
# Cases run in parallel child pwsh processes, so the whole suite stays fast.
#
# Usage:
#   pwsh -NoProfile -File ./packs/dotnet/scripts/Test-WebGates.ps1 [-KeepWorktree] [-GateScript <path>]

[CmdletBinding()]
param(
    [switch]$KeepWorktree,
    [string]$GateScript = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $GateScript) { $GateScript = Join-Path $PSScriptRoot 'run-web-gates.ps1' }
$GateScript = (Resolve-Path -LiteralPath $GateScript).Path

$checks = 0
$failures = 0

function Assert-That {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')

    $script:checks++
    if ($Condition) {
        Write-Host "  ok    $Name"
    }
    else {
        $suffix = if ($Detail) { " - $Detail" } else { '' }
        Write-Host "  FAIL  $Name$suffix" -ForegroundColor Red
        $script:failures++
    }
}

function Write-FixtureFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Content)

    $parent = Split-Path $Path -Parent
    if ($parent) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

function Get-StepScript {
    param([Parameter(Mandatory)][string]$StepExpression)

    return @"
import fs from 'node:fs';
const step = $StepExpression;
const cfg = JSON.parse(fs.readFileSync(new URL('./case.json', import.meta.url), 'utf8'));
const c = cfg[step] || {};
fs.writeFileSync('ran-' + step + '.txt', step);
if (c.barrier) {
  // Ends only once all four steps have started; one at a time, the first gives up.
  const waiting = () => ['lint', 'tsc', 'test', 'build'].some((s) => !fs.existsSync('ran-' + s + '.txt'));
  const giveUp = Date.now() + 30000;
  while (waiting() && Date.now() < giveUp && !fs.existsSync('gave-up.txt')) {
    await new Promise((r) => setTimeout(r, 50));
  }
  if (waiting()) { fs.writeFileSync('gave-up.txt', step); process.exit(9); }
}
const lines = c.lines || 0;
for (let i = 0; i < lines; i++) {
  console.log('TAG-' + step + '-' + String(i).padStart(3, '0'));
}
if (c.big) {
  for (let i = 0; i < 5000; i++) {
    console.log('BIG-OUT-' + String(i).padStart(5, '0'));
    console.error('BIG-ERR-' + String(i).padStart(5, '0'));
  }
}
process.exit(c.exit || 0);
"@
}

function Step-Cfg {
    param([bool]$Barrier = $false, [int]$Exit = 0, [int]$Lines = 20, [bool]$Big = $false)
    return @{ barrier = $Barrier; exit = $Exit; lines = $Lines; big = $Big }
}

function New-CaseRepo {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][bool]$Enabled,
        [Parameter(Mandatory)][hashtable]$Steps
    )

    $repo = Join-Path (Join-Path $script:Root $Name) 'repo'
    $web = Join-Path $repo 'web'
    $scriptsDir = Join-Path $repo 'scripts'
    $binDir = Join-Path $web 'node_modules\.bin'
    New-Item -ItemType Directory -Force -Path $binDir, $scriptsDir | Out-Null

    $enabledText = if ($Enabled) { 'true' } else { 'false' }
    Write-FixtureFile (Join-Path $repo 'harness.yml') "gates:`n  web:`n    enabled: $enabledText`n"

    $packageJson = @{
        name = 'fake-web'; private = $true
        scripts = @{
            lint = 'node step.mjs lint'
            'test:run' = 'node step.mjs test'
            build = 'node step.mjs build'
        }
    } | ConvertTo-Json -Depth 5
    Write-FixtureFile (Join-Path $web 'package.json') $packageJson

    Write-FixtureFile (Join-Path $web 'step.mjs') (Get-StepScript "process.argv[2]")
    Write-FixtureFile (Join-Path $web 'tsc.mjs') (Get-StepScript "'tsc'")
    Write-FixtureFile (Join-Path $web 'case.json') ($Steps | ConvertTo-Json -Depth 5)

    # A local tsc shim, so `npx tsc --noEmit` runs the fake and never downloads.
    Write-FixtureFile (Join-Path $binDir 'tsc.cmd') "@echo off`r`nnode `"%~dp0..\..\tsc.mjs`" %*`r`n"
    $shim = Join-Path $binDir 'tsc'
    Write-FixtureFile $shim ('#!/bin/sh' + "`n" + 'exec node "$(dirname "$0")/../../tsc.mjs" "$@"' + "`n")
    if (-not $IsWindows) {
        try { & chmod +x $shim 2>$null } catch { }
    }

    Copy-Item -LiteralPath $GateScript -Destination (Join-Path $scriptsDir 'run-web-gates.ps1')
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '_gate-common.ps1') -Destination $scriptsDir
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '_harness-config.ps1') -Destination $scriptsDir

    & git init -q $repo
    if ($LASTEXITCODE -ne 0) { throw "git init failed for case $Name" }

    return $repo
}

$script:Root = Join-Path ([System.IO.Path]::GetTempPath()) ("webgates-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $script:Root | Out-Null

$allPass = @{ lint = (Step-Cfg); tsc = (Step-Cfg); test = (Step-Cfg); build = (Step-Cfg) }

$cases = @(
    @{ Name = 'overlap'; Enabled = $true; Serial = $false
       Steps = @{ lint = (Step-Cfg -Barrier $true); tsc = (Step-Cfg -Barrier $true); test = (Step-Cfg -Barrier $true); build = (Step-Cfg -Barrier $true) } }
    @{ Name = 'pass'; Enabled = $true; Serial = $false; Steps = $allPass }
    @{ Name = 'lint-fails'; Enabled = $true; Serial = $false
       Steps = @{ lint = (Step-Cfg -Exit 3); tsc = (Step-Cfg); test = (Step-Cfg); build = (Step-Cfg) } }
    @{ Name = 'two-fail'; Enabled = $true; Serial = $false
       Steps = @{ lint = (Step-Cfg -Exit 2); tsc = (Step-Cfg); test = (Step-Cfg); build = (Step-Cfg -Exit 4) } }
    @{ Name = 'big-output'; Enabled = $true; Serial = $false
       Steps = @{ lint = (Step-Cfg -Lines 0 -Big $true); tsc = (Step-Cfg); test = (Step-Cfg); build = (Step-Cfg) } }
    @{ Name = 'serial'; Enabled = $true; Serial = $true
       Steps = @{ lint = (Step-Cfg -Exit 1); tsc = (Step-Cfg); test = (Step-Cfg); build = (Step-Cfg) } }
    @{ Name = 'disabled'; Enabled = $false; Serial = $false; Steps = $allPass }
    # Callers redirect or pipe the gate inside PowerShell, not only at process level.
    @{ Name = 'redirected'; Enabled = $true; Serial = $false; Redirect = $true; Steps = $allPass }
)

$pwshCmd = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
if (-not $pwshCmd) { $pwshCmd = (Get-Process -Id $PID).Path }

$launched = @()
foreach ($case in $cases) {
    $repo = New-CaseRepo -Name $case.Name -Enabled $case.Enabled -Steps $case.Steps
    $caseDir = Join-Path $script:Root $case.Name
    $outFile = Join-Path $caseDir 'stdout.txt'
    $errFile = Join-Path $caseDir 'stderr.txt'
    $gatePath = Join-Path (Join-Path $repo 'scripts') 'run-web-gates.ps1'

    $argList = @('-NoProfile', '-File', $gatePath, '-All')
    if ($case.Serial) { $argList += '-Serial' }
    if ($case['Redirect']) {
        $argList = @('-NoProfile', '-Command', "`"& '$gatePath' -All *> '$caseDir/redirected.txt'; exit `$LASTEXITCODE`"")
    }

    $startArgs = @{
        FilePath = $pwshCmd; ArgumentList = $argList
        RedirectStandardOutput = $outFile; RedirectStandardError = $errFile
        PassThru = $true
    }
    if ($IsWindows) { $startArgs.WindowStyle = 'Hidden' }
    $proc = Start-Process @startArgs
    $launched += @{
        Case = $case; Repo = $repo; Proc = $proc
        OutFile = $outFile; ErrFile = $errFile
        Started = [DateTime]::UtcNow; Ended = $null; TimedOut = $false
    }
}

# Poll so each case gets its own elapsed time, and no case can hang forever.
$deadline = [DateTime]::UtcNow.AddSeconds(90)
while (@($launched | Where-Object { $null -eq $_.Ended }).Count -gt 0) {
    foreach ($entry in $launched) {
        if ($null -ne $entry.Ended) { continue }
        if ($entry.Proc.HasExited) { $entry.Ended = [DateTime]::UtcNow }
    }
    if ([DateTime]::UtcNow -gt $deadline) {
        foreach ($entry in $launched) {
            if ($null -eq $entry.Ended) {
                try { $entry.Proc.Kill($true); [void]$entry.Proc.WaitForExit(5000) } catch { }
                $entry.Ended = [DateTime]::UtcNow
                $entry.TimedOut = $true
            }
        }
        break
    }
    Start-Sleep -Milliseconds 100
}

function Get-CaseOutput {
    param([hashtable]$Entry)
    $out = if (Test-Path $Entry.OutFile) { [System.IO.File]::ReadAllText($Entry.OutFile) } else { '' }
    $err = if (Test-Path $Entry.ErrFile) { [System.IO.File]::ReadAllText($Entry.ErrFile) } else { '' }
    return $out + $err
}

function Get-Case {
    param([string]$Name)
    return $launched | Where-Object { $_.Case.Name -eq $Name } | Select-Object -First 1
}

foreach ($entry in $launched) {
    $entry.Output = Get-CaseOutput $entry
    $entry.ExitCode = $null
    try { $entry.ExitCode = $entry.Proc.ExitCode } catch { }
    $entry.Elapsed = ($entry.Ended - $entry.Started).TotalSeconds
    $entry.TimedOut = [bool]$entry.TimedOut
}

$pass = Get-Case 'pass'
Assert-That 'pass: exit 0' ($pass.ExitCode -eq 0) "exit=$($pass.ExitCode)"
Assert-That 'pass: PASS line' ($pass.Output -match [regex]::Escape('Web gates: PASS (lint, tsc, vitest, build).'))

# Output is printed one step at a time, in order, never interleaved.
$headings = @(
    @{ Text = 'Web gates: running lint'; Tag = 'lint' }
    @{ Text = 'Web gates: running tsc --noEmit'; Tag = 'tsc' }
    @{ Text = 'Web gates: running test:run'; Tag = 'test' }
    @{ Text = 'Web gates: running build'; Tag = 'build' }
)
$positions = @()
foreach ($h in $headings) { $positions += $pass.Output.IndexOf($h.Text) }
Assert-That 'pass: headings in the serial order' (
    @($positions | Where-Object { $_ -lt 0 }).Count -eq 0 -and
    $positions[0] -lt $positions[1] -and $positions[1] -lt $positions[2] -and $positions[2] -lt $positions[3])

$sectionsClean = $true
for ($i = 0; $i -lt $headings.Count; $i++) {
    if ($positions[$i] -lt 0) { $sectionsClean = $false; continue }
    $end = if ($i + 1 -lt $positions.Count) { $positions[$i + 1] } else { $pass.Output.Length }
    $section = $pass.Output.Substring($positions[$i], $end - $positions[$i])
    $tags = [regex]::Matches($section, 'TAG-([a-z]+)-\d+') | ForEach-Object { $_.Groups[1].Value }
    if (@($tags | Where-Object { $_ -ne $headings[$i].Tag }).Count -gt 0) { $sectionsClean = $false }
    if (@($tags | Where-Object { $_ -eq $headings[$i].Tag }).Count -ne 20) { $sectionsClean = $false }
}
Assert-That 'pass: output not interleaved' $sectionsClean

$lintFail = Get-Case 'lint-fails'
Assert-That 'lint fails: exit 1' ($lintFail.ExitCode -eq 1) "exit=$($lintFail.ExitCode)"
Assert-That 'lint fails: FAIL line names lint' ($lintFail.Output -match [regex]::Escape('Web gates: FAIL - lint exited 3.'))
Assert-That 'lint fails: later steps still ran' (Test-Path (Join-Path (Join-Path $lintFail.Repo 'web') 'ran-build.txt'))

$twoFail = Get-Case 'two-fail'
Assert-That 'two fail: exit 1' ($twoFail.ExitCode -eq 1) "exit=$($twoFail.ExitCode)"
Assert-That 'two fail: lint named' ($twoFail.Output -match [regex]::Escape('Web gates: FAIL - lint exited 2.'))
Assert-That 'two fail: build named' ($twoFail.Output -match [regex]::Escape('Web gates: FAIL - build exited 4.'))

$big = Get-Case 'big-output'
Assert-That 'big output: exit 0 and no hang' ($big.ExitCode -eq 0 -and -not $big.TimedOut) "exit=$($big.ExitCode) elapsed=$($big.Elapsed)"
Assert-That 'big output: all 5000 stdout lines appear' (
    [regex]::Matches($big.Output, 'BIG-OUT-\d{5}').Count -eq 5000)
Assert-That 'big output: all 5000 stderr lines appear' (
    [regex]::Matches($big.Output, 'BIG-ERR-\d{5}').Count -eq 5000)

$overlap = Get-Case 'overlap'
Assert-That 'overlap: all four steps are running at the same time' ($overlap.ExitCode -eq 0) "exit=$($overlap.ExitCode)"

$serial = Get-Case 'serial'
Assert-That 'serial: exit 1' ($serial.ExitCode -eq 1) "exit=$($serial.ExitCode)"
Assert-That 'serial: FAIL line names lint' ($serial.Output -match [regex]::Escape('Web gates: FAIL - lint exited 1.'))
Assert-That 'serial: stops at first failure' (
    -not (Test-Path (Join-Path (Join-Path $serial.Repo 'web') 'ran-build.txt')) -and
    -not (Test-Path (Join-Path (Join-Path $serial.Repo 'web') 'ran-tsc.txt')) -and
    $serial.Output -notmatch [regex]::Escape('Web gates: running build'))

$disabled = Get-Case 'disabled'
Assert-That 'disabled: exit 2' ($disabled.ExitCode -eq 2) "exit=$($disabled.ExitCode)"
Assert-That 'disabled: SKIPPED line' ($disabled.Output -match 'Web gates: SKIPPED - disabled in harness\.yml')

$redirected = Get-Case 'redirected'
$redirectedFile = Join-Path (Join-Path $script:Root 'redirected') 'redirected.txt'
$redirectedText = if (Test-Path $redirectedFile) { [System.IO.File]::ReadAllText($redirectedFile) } else { '' }
Assert-That 'redirected: exit 0' ($redirected.ExitCode -eq 0) "exit=$($redirected.ExitCode)"
Assert-That 'redirected: every step line is in the log' ([regex]::Matches($redirectedText, 'TAG-[a-z]+-\d+').Count -eq 80)
Assert-That 'redirected: nothing leaks past the redirect' ($redirected.Output -notmatch 'TAG-')

Write-Host ''
if ($failures -gt 0) {
    Write-Host "$failures of $checks checks FAILED." -ForegroundColor Red
    if (-not $KeepWorktree) { Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue }
    else { Write-Host "Kept fixture at $script:Root" }
    exit 1
}

Write-Host "All $checks checks passed." -ForegroundColor Green
if (-not $KeepWorktree) { Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue }
else { Write-Host "Kept fixture at $script:Root" }
exit 0
