#!/usr/bin/env pwsh
# Mutates Then clauses in acceptance .feature files and verifies Reqnroll tests fail.
# Exits 1 when mutation survivors are found (tests still pass after mutation); exits 0 when all killed.
#
# "Killed" is only meaningful against a baseline: every scenario is first run
# UNMUTATED and must pass, because a scenario that fails anyway - or a filter
# that matched zero tests - makes the mutated run's failure uninformative.
# Reqnroll compiles .feature files into code-behind at build time, so the
# mutated run rebuilds before testing; without that rebuild the mutation never
# executes and every mutant "survives".
#
# Scenarios are batched: one baseline run and one mutated run for all of them
# (filters joined by '|', chunked; TRX results matched back per scenario).
# A batch result can only ever say "killed", and only with proof - a Failed
# result where that scenario's own sentinel step line is directly followed by
# Reqnroll's undefined trace line for that step AND the failure message says
# 'No matching step definition found' (see Test-TrxKilled).
# Every other verdict comes from the original one-by-one path below, unchanged:
# unclear baselines, and anything the batch could not prove killed.

[CmdletBinding()]
param(
    [string]$Project = '',
    [string]$SpecsPath = 'specs',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_gate-common.ps1')
. (Join-Path $PSScriptRoot '_gherkin-mutation-lib.ps1')

if ($Help) {
    Write-Output @"
Usage: run-gherkin-mutation.ps1 [OPTIONS]

For each scenario in <SpecsPath>/**/*.feature: run it unmutated (baseline must
pass), then temporarily mutate the first Then step, rebuild, and re-run. Tests
MUST fail after mutation.

OPTIONS:
  -Project <path>     Acceptance test project (default: auto-discovered by name)
  -SpecsPath <dir>    Directory to scan for .feature files (default: specs)
  -Help               Show this help

EXAMPLES:
  ./scripts/run-gherkin-mutation.ps1
  ./scripts/run-gherkin-mutation.ps1 -Project tests/My.AcceptanceTests/My.AcceptanceTests.csproj
"@
    exit 0
}

$repoRoot = Get-RepoRoot
$acceptanceProject = Resolve-TestProject -RepoRoot $repoRoot -Explicit $Project -NamePatterns @('*AcceptanceTests', '*.Acceptance', '*AcceptanceTest')

$featureFiles = @(Get-ChildItem -Path (Join-Path $repoRoot $SpecsPath) -Recurse -Filter '*.feature' -ErrorAction SilentlyContinue |
    Where-Object { -not (Test-HarnessExcludedPath -Path $_.FullName -RepoRoot $repoRoot) })

if ($featureFiles.Count -eq 0) {
    # SKIPPED (exit 2), not passed (exit 0). Acceptance tests are opt-in, so
    # having none is legitimate - but "not applicable" and "verified clean" are
    # different results, and collapsing them into exit 0 would let this gate
    # report success having examined nothing.
    Write-Host "Gherkin mutation: SKIPPED - no .feature files under $SpecsPath/."
    Write-Host '  Acceptance tests are opt-in; this is expected unless the repo has adopted them.'
    exit 2
}

# Feature files exist but there is no project to run them: that is a real gap,
# not a clean pass. Fail rather than reporting a vacuous success.
if (-not $acceptanceProject) {
    Write-Host "Gherkin mutation: FAILED - found $($featureFiles.Count) .feature file(s) but no acceptance test project."
    Write-Host '  The scenarios are unverified. Create an acceptance test project, or pass -Project <path>.'
    exit 1
}

$scenarios = @()
foreach ($featureFile in $featureFiles) {
    $lines = @(Get-Content -Path $featureFile.FullName)
    foreach ($range in @(Get-ScenarioLineRanges -Lines $lines)) {
        $scenarios += [PSCustomObject]@{
            File  = $featureFile
            Lines = $lines
            Name  = $range.Name
            Start = $range.Start
            End   = $range.End
        }
    }
}

if ($scenarios.Count -eq 0) {
    Write-Host "Gherkin mutation: GATE COULD NOT RUN - no scenarios found in $($featureFiles.Count) .feature file(s)."
    Write-Host '  Nothing was verified - this gate recognises only Scenario: and Scenario Outline: headings.'
    exit 1
}

# A leftover backup from an interrupted run is the only good copy of its file:
# overwriting it would destroy the original beyond recovery. Stop instead.
foreach ($featureFile in $featureFiles) {
    $backupPath = "$($featureFile.FullName).mutation.bak"
    if (Test-Path -LiteralPath $backupPath) {
        Write-Host "Gherkin mutation: GATE COULD NOT RUN - backup file '$backupPath' already exists."
        Write-Host '  It may hold the only unmutated copy of its feature file. Restore it or remove it by hand, then re-run; this gate will not overwrite it.'
        exit 1
    }
}

$index = 0
foreach ($s in $scenarios) {
    $index++
    $s | Add-Member -NotePropertyName SentinelText -NotePropertyValue (Get-MutationSentinelText -Index $index)
    $s | Add-Member -NotePropertyName RelativeFeature -NotePropertyValue ($s.File.FullName.Replace($repoRoot, '').TrimStart('\', '/'))
    $s | Add-Member -NotePropertyName BaselineClear -NotePropertyValue $false
    $s | Add-Member -NotePropertyName BatchChunkUnclear -NotePropertyValue $false
    $s | Add-Member -NotePropertyName BatchKilled -NotePropertyValue $false
}

$nameCounts = Get-ScenarioNameCounts -Names @($scenarios | ForEach-Object { $_.Name })

$survivors = @()
$trxDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ("gherkin-mutation-" + [guid]::NewGuid().ToString('N'))

Write-Host 'Gherkin mutation: building acceptance tests...'
Push-Location $repoRoot
try {
    New-Item -ItemType Directory -Force -Path $trxDirectory | Out-Null

    dotnet build $acceptanceProject --verbosity quiet | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'Gherkin mutation: build failed.'
        exit 1
    }

    # ---- Batched baseline -------------------------------------------------
    # Same per-scenario DisplayName~ filters as the one-by-one run, joined by
    # '|' and chunked so the command line stays bounded. Chunk results are
    # pooled; if any chunk's TRX is missing or unreadable every scenario is
    # unclear and falls back to the one-by-one baseline below.
    $baselineFilters = @($scenarios | ForEach-Object { "DisplayName~$(ConvertTo-VsTestFilterValue -Value $_.Name)" })
    $baselineResults = @()
    $baselineTrxReadable = $true
    $chunkNumber = 0
    foreach ($chunkGroup in @(Get-FilterChunkGroups -Filters $baselineFilters -Items @($scenarios))) {
        $chunkNumber++
        $trxName = "baseline-$chunkNumber.trx"
        $chunkOutput = @(dotnet test $acceptanceProject --no-build --verbosity quiet --filter $chunkGroup.Filter --logger "trx;LogFileName=$trxName" --results-directory $trxDirectory 2>&1 | ForEach-Object { $_.ToString() })
        $chunkExitCode = $LASTEXITCODE
        # A chunk that ended non-zero or matched nothing proves nothing about
        # its scenarios: with two target frameworks the second overwrites the
        # first's TRX under the same file name, so a pooled Passed result
        # could hide a first-framework failure. Every scenario in such a
        # chunk is unclear, is not pooled, and goes to the one-by-one baseline.
        $chunkNoMatch = @($chunkOutput | Where-Object { $_ -match 'No test matches the given testcase filter' })
        $chunkUnclear = ($chunkExitCode -ne 0) -or ($chunkNoMatch.Count -gt 0)
        if ($chunkUnclear) {
            foreach ($chunkScenario in @($chunkGroup.Items)) {
                $chunkScenario.BatchChunkUnclear = $true
            }
            continue
        }
        $chunkResults = Read-TrxResults -Path (Join-Path $trxDirectory $trxName)
        if ($null -eq $chunkResults) {
            $baselineTrxReadable = $false
        }
        elseif ($baselineTrxReadable) {
            $baselineResults += @($chunkResults)
        }
    }

    foreach ($s in $scenarios) {
        $s.BaselineClear = $baselineTrxReadable -and (-not $s.BatchChunkUnclear) -and $nameCounts[$s.Name] -eq 1 -and
            (Test-TrxBaselinePassed -Results $baselineResults -Name $s.Name)
    }

    # ---- Unclear baselines: today's one-by-one baseline, unchanged --------
    # Non-zero from `dotnet test` can mean the filter matched nothing rather
    # than a failing test, and on some SDKs a zero-match run exits 0 - so the
    # message is checked on both paths, the same trap run-property-tests.ps1
    # documents. Either way the gate cannot conclude anything: say so and
    # exit 1 rather than reporting a pass it did not earn.
    $baselineFailure = $null
    foreach ($s in @($scenarios | Where-Object { -not $_.BaselineClear })) {
        $filter = "DisplayName~$(ConvertTo-VsTestFilterValue -Value $s.Name)"
        $baseline = dotnet test $acceptanceProject --no-build --verbosity quiet --filter $filter 2>&1 | ForEach-Object { $_.ToString() }
        $noMatch = @($baseline | Where-Object { $_ -match 'No test matches the given testcase filter' })
        if ($LASTEXITCODE -ne 0 -or $noMatch.Count -gt 0) {
            $baselineFailure = $s
            break
        }
    }

    if ($baselineFailure) {
        Write-Host "Gherkin mutation: GATE COULD NOT RUN - baseline for scenario '$($baselineFailure.Name)' did not pass unmutated."
        Write-Host '  A scenario that fails before mutation - or a filter matching no test - makes the mutated run uninformative.'
        Write-Host '  Fix the scenario or the DisplayName filter first; the gate asserts kills against a green baseline only.'
        exit 1
    }

    # ---- Batched mutation -------------------------------------------------
    # All clear scenarios mutated at once (each with its own sentinel), one
    # build, one test run. Only a scenario proven killed by its own sentinel
    # in a Failed result is decided here; the rest fall through to the
    # one-by-one path after the files are restored.
    $clearScenarios = @($scenarios | Where-Object { $_.BaselineClear })
    if ($clearScenarios.Count -gt 0) {
        $mutatedFiles = @($clearScenarios.File | Sort-Object FullName -Unique)
        $backedUpFiles = @()
        try {
            foreach ($file in $mutatedFiles) {
                Copy-Item -LiteralPath $file.FullName -Destination "$($file.FullName).mutation.bak"
                $backedUpFiles += $file
            }

            foreach ($file in $mutatedFiles) {
                $fileScenarios = @($clearScenarios | Where-Object { $_.File.FullName -eq $file.FullName })
                $mutations = @($fileScenarios | ForEach-Object {
                    [PSCustomObject]@{
                        Start            = $_.Start
                        End              = $_.End
                        MutatedScenario  = @(Get-MutatedLines -Lines $_.Lines[$_.Start..$_.End] -SentinelText $_.SentinelText)
                    }
                })
                $mutatedFile = Get-BatchMutatedFileLines -Lines $fileScenarios[0].Lines -Mutations $mutations
                Set-Content -Path $file.FullName -Value $mutatedFile -Encoding UTF8
            }

            foreach ($s in $clearScenarios) {
                Write-Host "Gherkin mutation: mutating '$($s.Name)' in $($s.RelativeFeature)..."
            }

            dotnet build $acceptanceProject --verbosity quiet | Out-Null
            $batchBuildExit = $LASTEXITCODE

            if ($batchBuildExit -eq 0) {
                $mutatedFilters = @($clearScenarios | ForEach-Object { "DisplayName~$(ConvertTo-VsTestFilterValue -Value $_.Name)" })
                $chunkNumber = 0
                $batchResults = @()
                $batchTrxReadable = $true
                foreach ($chunk in @(Get-FilterChunks -Filters $mutatedFilters)) {
                    $chunkNumber++
                    $trxName = "mutated-$chunkNumber.trx"
                    $null = dotnet test $acceptanceProject --no-build --verbosity quiet --filter $chunk --logger "trx;LogFileName=$trxName" --results-directory $trxDirectory 2>&1
                    $chunkResults = Read-TrxResults -Path (Join-Path $trxDirectory $trxName)
                    if ($null -eq $chunkResults) {
                        $batchTrxReadable = $false
                    }
                    elseif ($batchTrxReadable) {
                        $batchResults += @($chunkResults)
                    }
                }

                if ($batchTrxReadable) {
                    foreach ($s in $clearScenarios) {
                        $s.BatchKilled = Test-TrxKilled -Results $batchResults -Name $s.Name -SentinelText $s.SentinelText
                    }
                }
            }
            # A failed batch build decides nothing: every clear scenario stays
            # undecided and is settled by the one-by-one path below.
        }
        finally {
            # Byte-for-byte restore from the backups (encoding, BOM and line
            # endings intact), also on error or Ctrl+C. Fresh timestamp so
            # the final rebuild regenerates code-behind from the restored
            # files instead of skipping it as up-to-date.
            foreach ($file in $backedUpFiles) {
                $backupPath = "$($file.FullName).mutation.bak"
                if (Test-Path -LiteralPath $backupPath) {
                    Move-Item -Path $backupPath -Destination $file.FullName -Force
                    (Get-Item -LiteralPath $file.FullName).LastWriteTime = Get-Date
                }
            }
        }
    }

    # ---- One-by-one mutation for everything the batch did not prove killed -
    foreach ($s in $scenarios) {
        if ($s.BatchKilled) { continue }

        $mutatedScenario = Get-MutatedLines -Lines $s.Lines[$s.Start..$s.End]
        $mutatedFile = Get-MutatedFileLines -Lines $s.Lines -Start $s.Start -End $s.End -MutatedScenario $mutatedScenario

        $backupPath = "$($s.File.FullName).mutation.bak"
        Copy-Item -Path $s.File.FullName -Destination $backupPath -Force

        $rebuildFailed = $false
        try {
            Set-Content -Path $s.File.FullName -Value $mutatedFile -Encoding UTF8

            Write-Host "Gherkin mutation: mutating '$($s.Name)' in $($s.RelativeFeature)..."

            # The mutation only exists in the .feature file until it is
            # compiled into new code-behind. Testing without rebuilding was the
            # original bug: the mutated scenario still passed, because the
            # binary still held the unmutated scenario.
            dotnet build $acceptanceProject --verbosity quiet | Out-Null
            if ($LASTEXITCODE -ne 0) {
                $rebuildFailed = $true
            }
            else {
                $filter = "DisplayName~$(ConvertTo-VsTestFilterValue -Value $s.Name)"
                dotnet test $acceptanceProject --no-build --verbosity quiet --filter $filter 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    $survivors += [PSCustomObject]@{
                        Feature  = $s.RelativeFeature
                        Scenario = $s.Name
                    }
                }
            }
        }
        finally {
            Move-Item -Path $backupPath -Destination $s.File.FullName -Force
            # The restore preserves the ORIGINAL timestamp, which is now older
            # than the code-behind generated from the mutated file - so an
            # up-to-date check would skip regeneration and leave the mutation
            # compiled into the binary. Touch it so the final rebuild below
            # actually regenerates.
            (Get-Item -LiteralPath $s.File.FullName).LastWriteTime = Get-Date
        }

        if ($rebuildFailed) {
            Write-Host "Gherkin mutation: GATE COULD NOT RUN - the rebuild after mutating '$($s.Name)' failed."
            Write-Host '  The sentinel step compiles in a healthy project; a build break here means the mutation machinery, not the tests.'
            exit 1
        }
    }

    # Every mutated run rebuilt the project, so the binary no longer matches
    # the restored sources. Leave the tree clean for whatever runs next.
    dotnet build $acceptanceProject --verbosity quiet | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'Gherkin mutation: GATE COULD NOT RUN - the final rebuild after restoring the feature files failed.'
        exit 1
    }
}
finally {
    Pop-Location
    if (Test-Path -LiteralPath $trxDirectory) {
        Remove-Item -LiteralPath $trxDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($survivors.Count -gt 0) {
    Write-Host "Gherkin mutation: FAILED - $($survivors.Count) survivor(s):"
    foreach ($s in $survivors) {
        Write-Host "  $($s.Feature) :: $($s.Scenario)"
    }

    Write-Host ''
    Write-Host 'Survivors indicate tests still passed after Then mutation - the bindings do not actually assert the outcome.'
    exit 1
}

Write-Host 'Gherkin mutation: passed (no survivors).'
exit 0
