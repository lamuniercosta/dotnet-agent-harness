#!/usr/bin/env pwsh
# Runs the web/ frontend gates (ESLint, tsc --noEmit, Vitest, Vite build).
# Exits 1 when any step fails; 0 when all pass; 2 (SKIPPED) when disabled in harness.yml
# or no web/ file changed.

[CmdletBinding()]
param(
    [string]$BaseRef = '',
    [switch]$All,
    [switch]$Serial,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_gate-common.ps1')

if ($Help) {
    Write-Output @"
Usage: run-web-gates.ps1 [OPTIONS]

Runs the web/ frontend gates: ESLint, TypeScript type checking, Vitest,
and Vite build. Exits 0 when all pass, 1 on any failure, 2 when disabled
in harness.yml or no web/ files changed.

OPTIONS:
  -BaseRef <ref>    Base branch/commit for diff check (default: resolved from git)
  -All              Run gates regardless of diff (useful for checking whole frontend)
  -Serial           Run steps one at a time and stop at the first failure
  -Help             Show this help

EXAMPLES:
  ./scripts/run-web-gates.ps1
  ./scripts/run-web-gates.ps1 -All
  ./scripts/run-web-gates.ps1 -BaseRef origin/main
"@
    exit 0
}

$repoRoot = Get-RepoRoot

# Check if web gates are enabled in harness.yml
if (-not (Get-HarnessValue 'gates.web.enabled' -RepoRoot $repoRoot)) {
    Write-Host 'Web gates: SKIPPED - disabled in harness.yml (gates.web.enabled: false).'
    exit 2
}

$webDir = Join-Path $repoRoot 'web'

# Check if web/package.json exists
if (-not (Test-Path (Join-Path $webDir 'package.json'))) {
    Write-Host 'Web gates: FAIL - gates.web.enabled is true but web/package.json is missing.'
    exit 1
}

# Check if web/ files have changed (unless -All is specified)
if (-not $All) {
    $ref = Resolve-BaseRef -RepoRoot $repoRoot -Explicit $BaseRef

    # Compute merge base exactly as Get-ChangedCsFiles does
    $mergeBase = git -C $repoRoot merge-base HEAD $ref 2>$null
    if (-not $mergeBase) {
        $mergeBase = git -C $repoRoot merge-base HEAD origin/$ref 2>$null
    }
    if (-not $mergeBase) {
        Write-Warning "Could not resolve merge base; falling back to diff vs HEAD"
        $mergeBase = 'HEAD'
    }

    # Get changed files in web/ directory
    $changedFiles = @(
        git -C $repoRoot diff --name-only --diff-filter=ACMRT $mergeBase |
            ForEach-Object { $_.Replace('\', '/') } |
            Where-Object { $_ -match '^web/' }
    )

    # Also include untracked files under web/
    $untrackedFiles = @(
        git -C $repoRoot ls-files --others --exclude-standard -- web |
            ForEach-Object { $_.Replace('\', '/') } |
            Where-Object { $_ -match '^web/' }
    )

    $allWebFiles = @($changedFiles) + @($untrackedFiles)

    if ($allWebFiles.Count -eq 0) {
        Write-Host 'Web gates: SKIPPED - no web/ files changed (re-run with -All to check the whole frontend).'
        exit 2
    }
}

function Resolve-NativeCommand {
    param([Parameter(Mandatory)][string]$Name)

    $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    return $Name
}

# Processes this script started. The finally block kills only these.
$script:StartedProcesses = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
$script:PreviousEncoding = $null

# Run gates inside the web directory
Push-Location $webDir
try {
    # If node_modules is missing, run npm ci first
    if (-not (Test-Path 'node_modules')) {
        Write-Host 'Web gates: running npm ci'
        npm ci
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Web gates: FAIL - npm ci exited $LASTEXITCODE."
            exit 1
        }
    }

    if ($Serial) {
        # Run lint
        Write-Host 'Web gates: running lint'
        npm run lint
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Web gates: FAIL - lint exited $LASTEXITCODE."
            exit 1
        }

        # Run TypeScript type check
        Write-Host 'Web gates: running tsc --noEmit'
        npx tsc --noEmit
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Web gates: FAIL - tsc --noEmit exited $LASTEXITCODE."
            exit 1
        }

        # Run tests
        Write-Host 'Web gates: running test:run'
        npm run test:run
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Web gates: FAIL - test:run exited $LASTEXITCODE."
            exit 1
        }

        # Run build
        Write-Host 'Web gates: running build'
        npm run build
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Web gates: FAIL - build exited $LASTEXITCODE."
            exit 1
        }

        # All passed
        Write-Host 'Web gates: PASS (lint, tsc, vitest, build).'
        exit 0
    }

    # Parallel path. Start all four steps at once and capture each one.
    # Nothing is printed until every step has ended.
    $npmCmd = Resolve-NativeCommand 'npm'
    $npxCmd = Resolve-NativeCommand 'npx'
    $stepDefs = @(
        @{ Name = 'lint';         File = $npmCmd; Args = @('run', 'lint') }
        @{ Name = 'tsc --noEmit'; File = $npxCmd; Args = @('tsc', '--noEmit') }
        @{ Name = 'test:run';     File = $npmCmd; Args = @('run', 'test:run') }
        @{ Name = 'build';        File = $npmCmd; Args = @('run', 'build') }
    )

    $runs = @()
    foreach ($def in $stepDefs) {
        $run = [PSCustomObject]@{
            Name       = $def.Name
            Process    = $null
            OutTask    = $null
            ErrTask    = $null
            Output     = ''
            ExitCode   = $null
            StartError = $null
        }
        $runs += $run

        try {
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $def.File
            foreach ($arg in $def.Args) { $psi.ArgumentList.Add($arg) }
            $psi.WorkingDirectory = $webDir
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
            $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)

            $proc = [System.Diagnostics.Process]::new()
            $proc.StartInfo = $psi
            [void]$proc.Start()
            $script:StartedProcesses.Add($proc)
            $run.Process = $proc
            # Drain both streams at once, so a chatty step cannot block on a full pipe.
            $run.OutTask = $proc.StandardOutput.ReadToEndAsync()
            $run.ErrTask = $proc.StandardError.ReadToEndAsync()
        }
        catch {
            $run.StartError = $_.Exception.Message
        }
    }

    foreach ($run in $runs) {
        if (-not $run.Process) { continue }
        # Short waits, so a stop request (Ctrl+C) reaches the finally block.
        try { while (-not $run.Process.WaitForExit(200)) { } }
        catch { $run.StartError = $_.Exception.Message }
    }

    foreach ($run in $runs) {
        $outText = ''
        $errText = ''
        if ($run.OutTask) {
            try { $outText = $run.OutTask.GetAwaiter().GetResult() }
            catch { if (-not $run.StartError) { $run.StartError = $_.Exception.Message } }
        }
        if ($run.ErrTask) {
            try { $errText = $run.ErrTask.GetAwaiter().GetResult() }
            catch { if (-not $run.StartError) { $run.StartError = $_.Exception.Message } }
        }
        if ($outText -and $errText -and -not $outText.EndsWith("`n")) { $outText += "`n" }
        $run.Output = $outText + $errText

        if ($run.Process) {
            try { $run.ExitCode = $run.Process.ExitCode }
            catch { $run.ExitCode = $null }
        }
    }

    # The steps print UTF-8 (check marks, box drawing); restored in the finally block.
    try {
        $script:PreviousEncoding = [Console]::OutputEncoding
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    }
    catch { $script:PreviousEncoding = $null }

    $failedLines = @()
    foreach ($run in $runs) {
        Write-Host "Web gates: running $($run.Name)"
        $text = $run.Output
        if (-not $text -and $run.StartError) { $text = "$($run.StartError)`n" }
        # Write-Output, as a native command would: callers pipe or redirect this gate.
        if ($text) { Write-Output ($text.TrimEnd("`r", "`n") -split "`r?`n") }
        if ($run.StartError -or $run.ExitCode -ne 0) {
            $code = 1
            if ($null -ne $run.ExitCode) { $code = $run.ExitCode }
            $failedLines += "Web gates: FAIL - $($run.Name) exited $code."
        }
    }

    foreach ($line in $failedLines) { Write-Host $line }
    if ($failedLines.Count -gt 0) { exit 1 }

    Write-Host 'Web gates: PASS (lint, tsc, vitest, build).'
    exit 0
}
finally {
    foreach ($proc in $script:StartedProcesses) {
        try {
            if (-not $proc.HasExited) { $proc.Kill($true) }
        }
        catch { }
    }
    if ($script:PreviousEncoding) {
        try { [Console]::OutputEncoding = $script:PreviousEncoding } catch { }
    }
    Pop-Location
}
