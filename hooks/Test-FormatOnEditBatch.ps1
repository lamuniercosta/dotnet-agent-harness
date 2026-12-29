#!/usr/bin/env pwsh
#
# Batch behavior self-test for format-on-edit.
#
#   pwsh ./hooks/Test-FormatOnEditBatch.ps1

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$hookPath = Join-Path $PSScriptRoot 'format-on-edit.ps1'

if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
    Write-Host 'SKIP: dotnet SDK not installed'
    exit 0
}

function Invoke-FormatOnEditHook {
    param(
        [Parameter(Mandatory = $true)] [string] $Cwd,
        [string] $CommandText,
        [Parameter(Mandatory = $true)] [string] $StderrPath
    )
    if ($null -eq $CommandText) { throw 'CommandText cannot be null' }

    $payload = @{
        cwd       = $Cwd
        tool_name = 'Bash'
        tool_input = @{
            command = $CommandText
        }
    }
    $json = $payload | ConvertTo-Json -Compress -Depth 8

    $stdout = @($json | & pwsh -NoProfile -ExecutionPolicy Bypass -File $hookPath 2>$StderrPath)
    $exitCode = $LASTEXITCODE

    $stderrText = ''
    if (Test-Path -LiteralPath $StderrPath) {
        $stderrText = (Get-Content -LiteralPath $StderrPath -Raw -ErrorAction SilentlyContinue)
    }

    if (Test-Path -LiteralPath $StderrPath) {
        Remove-Item -LiteralPath $StderrPath -Force -ErrorAction SilentlyContinue
    }

    if ($null -eq $stderrText) { $stderrText = '' }

    return [PSCustomObject]@{
        ExitCode = $exitCode
        StdOut   = ($stdout -join [Environment]::NewLine).Trim()
        StdErr   = $stderrText.Trim()
    }
}

function Read-DotnetSpyLog {
    param([Parameter(Mandatory = $true)] [string] $LogFile)

    if (-not (Test-Path -LiteralPath $LogFile)) { return @() }
    $lines = Get-Content -LiteralPath $LogFile -Encoding UTF8 -ErrorAction SilentlyContinue
    if (-not $lines) { return @() }

    $entries = @()
    foreach ($line in $lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $entries += ($line | ConvertFrom-Json)
    }
    return $entries
}

function Get-DotnetFormatCalls {
    param([Parameter(Mandatory = $true)] [string] $LogFile)

    $entries = Read-DotnetSpyLog $LogFile
    $format = @()
    foreach ($e in $entries) {
        if (-not $e.argv) { continue }
        if ($e.argv.Count -gt 0 -and $e.argv[0] -eq 'format') {
            $format += $e
        }
    }
    return @($format)
}

function Extract-DotnetFormatProject {
    param(
        [Parameter(Mandatory = $true)] [object] $Call
    )
    $args = $Call.argv
    if ($args.Count -lt 3) { return $null }
    if ($args[1] -eq 'whitespace') { return $args[2] }
    return $args[1]
}

function Extract-IncludesAfterIncludeFlag {
    param(
        [Parameter(Mandatory = $true)] [string[]] $Argv
    )

    $i = 0
    while ($i -lt $Argv.Count -and $Argv[$i] -ne '--include') { $i++ }
    if ($i -ge $Argv.Count) { return @() }

    $includes = [System.Collections.Generic.List[string]]::new()
    $j = $i + 1
    while ($j -lt $Argv.Count -and -not $Argv[$j].StartsWith('--')) {
        $null = $includes.Add($Argv[$j])
        $j++
    }
    return @($includes.ToArray())
}

function Create-DotnetSpyShim {
    param([Parameter(Mandatory = $true)] [string] $LogFile)

    $shimDir = Join-Path ([System.IO.Path]::GetTempPath()) ('format-on-edit-dotnet-spy-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $shimDir | Out-Null

    if ($IsWindows) {
        $shimPath = Join-Path $shimDir 'dotnet.ps1'
        $shimContent = @'
param([Parameter(ValueFromRemainingArguments=$true)] [string[]] $Args)

$argvOut = @($Args)
try {
    $projDir = if ($Args.Count -gt 2 -and $Args[1] -eq 'whitespace') { $Args[2] } else { Split-Path -Parent $Args[1] }
    $incIdx = -1
    for ($k = 0; $k -lt $Args.Count; $k++) {
        if ($Args[$k] -eq '--include') { $incIdx = $k; break }
    }
    if ($incIdx -ge 0 -and ($incIdx + 1) -lt $Args.Count) {
        $k = $incIdx + 1
        while ($k -lt $Args.Count -and -not $Args[$k].StartsWith('--')) {
            if (-not [System.IO.Path]::IsPathRooted($Args[$k])) {
                $argvOut[$k] = [System.IO.Path]::Combine($projDir, $Args[$k])
            }
            $k++
        }
    }
} catch { }
$record = @{ argv = @($argvOut) } | ConvertTo-Json -Compress -Depth 5
Add-Content -LiteralPath '__LOGFILE__' -Value $record

$real = Get-Command -CommandType Application dotnet -ErrorAction SilentlyContinue | Select-Object -Skip 1 -First 1
if (-not $real) {
    $real = Get-Command -CommandType Application dotnet -ErrorAction SilentlyContinue | Select-Object -First 1
}
if (-not $real) { exit 0 }

& $real.Source @Args
exit $LASTEXITCODE
'@
        $shimContent = $shimContent.Replace('__LOGFILE__', $LogFile)
        Set-Content -LiteralPath $shimPath -Value $shimContent -Encoding UTF8 -NoNewline
    } else {
        $shimPath = Join-Path $shimDir 'dotnet'
        $shimContent = @'
#!/usr/bin/env pwsh
param([Parameter(ValueFromRemainingArguments=$true)] [string[]] $Args)

$argvOut = @($Args)
try {
    $projDir = if ($Args.Count -gt 2 -and $Args[1] -eq 'whitespace') { $Args[2] } else { Split-Path -Parent $Args[1] }
    $incIdx = -1
    for ($k = 0; $k -lt $Args.Count; $k++) {
        if ($Args[$k] -eq '--include') { $incIdx = $k; break }
    }
    if ($incIdx -ge 0 -and ($incIdx + 1) -lt $Args.Count) {
        $k = $incIdx + 1
        while ($k -lt $Args.Count -and -not $Args[$k].StartsWith('--')) {
            if (-not [System.IO.Path]::IsPathRooted($Args[$k])) {
                $argvOut[$k] = [System.IO.Path]::Combine($projDir, $Args[$k])
            }
            $k++
        }
    }
} catch { }
$record = @{ argv = @($argvOut) } | ConvertTo-Json -Compress -Depth 5
Add-Content -LiteralPath '__LOGFILE__' -Value $record

$real = Get-Command -CommandType Application dotnet -ErrorAction SilentlyContinue | Select-Object -Skip 1 -First 1
if (-not $real) {
    $real = Get-Command -CommandType Application dotnet -ErrorAction SilentlyContinue | Select-Object -First 1
}
if (-not $real) { exit 0 }

& $real.Source @Args
exit $LASTEXITCODE
'@
        $shimContent = $shimContent.Replace('__LOGFILE__', $LogFile)
        Set-Content -LiteralPath $shimPath -Value $shimContent -Encoding UTF8 -NoNewline
        & chmod +x $shimPath | Out-Null
    }

    return $shimDir
}

function Clear-LogFile {
    param([Parameter(Mandatory = $true)] [string] $LogFile)
    if (Test-Path -LiteralPath $LogFile) {
        Remove-Item -LiteralPath $LogFile -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType File -Force -Path $LogFile | Out-Null
}

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('format-on-edit-batch-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Force -Path $tempRoot

$fixtureBase = Join-Path $tempRoot 'fixture'
$seqRoot = Join-Path $tempRoot 'seq'
$batchRoot = Join-Path $tempRoot 'batch'

$shimDir = $null
$logFile = Join-Path $tempRoot 'dotnet-spy-log.jsonl'
$success = $false

try {
    $null = New-Item -ItemType Directory -Force -Path $fixtureBase

    # Projects (10 .cs each).
    $projARoot = Join-Path $fixtureBase 'ProjectA'
    $projBRoot = Join-Path $fixtureBase 'ProjectB'
    $orphanRoot = Join-Path $fixtureBase 'Orphan'
    $null = New-Item -ItemType Directory -Force -Path $projARoot
    $null = New-Item -ItemType Directory -Force -Path $projBRoot
    $null = New-Item -ItemType Directory -Force -Path $orphanRoot

    Set-Content -LiteralPath (Join-Path $projARoot 'ProjectA.csproj') -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>disable</ImplicitUsings>
    <Nullable>enable</Nullable>
  </PropertyGroup>
</Project>
"@ -Encoding UTF8

    Set-Content -LiteralPath (Join-Path $projBRoot 'ProjectB.csproj') -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>disable</ImplicitUsings>
    <Nullable>enable</Nullable>
  </PropertyGroup>
</Project>
"@ -Encoding UTF8

    # ProjectA cs files: File1..File8 + File With Space + File9 (File10 omitted intentionally).
    for ($i = 1; $i -le 9; $i++) {
        $name = if ($i -eq 9) { 'File9.cs' } else { ('File' + $i + '.cs') }
        $className = if ($i -eq 9) { 'File9' } else { 'File' + $i }
        $path = Join-Path $projARoot $name
        Set-Content -LiteralPath $path -Value @"
namespace ProjectA;public class $className{public int X{get;set;}= $i;public $className(){ }}
"@ -Encoding UTF8
    }
    Set-Content -LiteralPath (Join-Path $projARoot 'File With Space.cs') -Value @"
namespace ProjectA;public class FileWithSpace{public int X{get;set;}= 99;public FileWithSpace(){ }}
"@ -Encoding UTF8

    # ProjectB cs files: File1..File10
    for ($i = 1; $i -le 10; $i++) {
        $path = Join-Path $projBRoot ('File' + $i + '.cs')
        Set-Content -LiteralPath $path -Value @"
namespace ProjectB;public class File$i{public int X{get;set;}= $i;public File$i(){ }}
"@ -Encoding UTF8
    }

    Set-Content -LiteralPath (Join-Path $fixtureBase 'README.md') -Value "readme"
    Set-Content -LiteralPath (Join-Path $orphanRoot 'Orphan.cs') -Value @"
namespace Orphan;public class Orphan{public int X{get;set;}}
"@ -Encoding UTF8

    # Payload: 20-file batch across both projects, includes duplicates and spaces.
    $payloadRel = @(
        (Join-Path 'ProjectA' 'File1.cs'),
        (Join-Path 'ProjectA' 'File1.cs'),
        (Join-Path 'ProjectA' 'File2.cs'),
        (Join-Path 'ProjectA' 'File3.cs'),
        (Join-Path 'ProjectA' 'File4.cs'),
        (Join-Path 'ProjectA' 'File5.cs'),
        (Join-Path 'ProjectA' 'File6.cs'),
        (Join-Path 'ProjectA' 'File7.cs'),
        (Join-Path 'ProjectA' 'File8.cs'),
        (Join-Path 'ProjectA' 'File With Space.cs'),

        (Join-Path 'ProjectB' 'File1.cs'),
        (Join-Path 'ProjectB' 'File2.cs'),
        (Join-Path 'ProjectB' 'File3.cs'),
        (Join-Path 'ProjectB' 'File4.cs'),
        (Join-Path 'ProjectB' 'File5.cs'),
        (Join-Path 'ProjectB' 'File6.cs'),
        (Join-Path 'ProjectB' 'File7.cs'),
        (Join-Path 'ProjectB' 'File8.cs'),
        (Join-Path 'ProjectB' 'File9.cs'),
        (Join-Path 'ProjectB' 'File10.cs')
    )

    # --- capture pre-format hashes for equivalence proof (B1) ---------------
    $preFormatHashes = @{}
    foreach ($rel in ($payloadRel | Select-Object -Unique)) {
        $srcFile = Join-Path $fixtureBase $rel
        $preFormatHashes[$rel] = (Get-FileHash -LiteralPath $srcFile -Algorithm SHA256).Hash
    }

    $null = Clear-LogFile $logFile
    $shimDir = Create-DotnetSpyShim -LogFile $logFile

    $oldPath = $env:PATH
    $sep = if ($IsWindows) { ';' } else { ':' }
    $env:PATH = $shimDir + $sep + $env:PATH
    $env:FORMAT_ON_EDIT_DOTNET_SEAM = '1'

    # --- sequential baseline (20 hook invocations) ------------------------
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile

    # Probe: ensure child pwsh can see the dotnet shim on PATH.
    $probe = & pwsh -NoProfile -ExecutionPolicy Bypass -Command 'dotnet --version' 1>$null 2>$null
    $probeLines = @()
    if (Test-Path -LiteralPath $logFile) { $probeLines = @(Get-Content -LiteralPath $logFile -ErrorAction SilentlyContinue) }
    if ($probeLines.Count -lt 1) { throw 'dotnet spy shim probe failed (no shim log entries)' }
    $null = Clear-LogFile $logFile

    $seqTimer = [System.Diagnostics.Stopwatch]::StartNew()
    $hookInvocationCount = 0
    Copy-Item -Path $fixtureBase -Destination $seqRoot -Recurse -Force

    foreach ($rel in $payloadRel) {
        $abs = Join-Path $seqRoot $rel
        $command = ('*** Update File: ' + $abs)
        $stderrPath = Join-Path $tempRoot ('stderr-seq-' + [guid]::NewGuid().ToString('N') + '.txt')
        $res = Invoke-FormatOnEditHook -Cwd $seqRoot -CommandText $command -StderrPath $stderrPath
        $hookInvocationCount++

        if ($res.ExitCode -ne 0) { throw "hook exit code $($res.ExitCode) on sequential payload" }
        if ($res.StdOut -ne '') { throw "hook wrote stdout during sequential payload" }
    }
    $seqTimer.Stop() | Out-Null

    $seqFormatCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    $seqProcesses = $seqFormatCalls.Count
    if ($seqProcesses -ne 20) { throw "Expected 20 dotnet format processes in sequential baseline, got $seqProcesses" }

    # --- batch (1 hook invocation) --------------------------------------
    Copy-Item -Path $fixtureBase -Destination $batchRoot -Recurse -Force

    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile

    $batchTimer = [System.Diagnostics.Stopwatch]::StartNew()

    $batchCommand = ($payloadRel | ForEach-Object { '*** Update File: ' + (Join-Path $batchRoot $_) }) -join "`n"
    $stderrPath = Join-Path $tempRoot ('stderr-batch-' + [guid]::NewGuid().ToString('N') + '.txt')
    $batchRes = Invoke-FormatOnEditHook -Cwd $batchRoot -CommandText $batchCommand -StderrPath $stderrPath

    if ($batchRes.ExitCode -ne 0) { throw "hook exit code $($batchRes.ExitCode) on batch payload" }
    if ($batchRes.StdOut -ne '') { throw "hook wrote stdout during batch payload" }

    $batchTimer.Stop() | Out-Null

    $batchFormatCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    $batchProcesses = $batchFormatCalls.Count
    if ($batchProcesses -ne 2) { throw "Expected 2 dotnet format processes in batch payload, got $batchProcesses" }

    $projects = @()
    foreach ($c in $batchFormatCalls) { $projects += Extract-DotnetFormatProject -Call $c }
    $uniqueProjects = $projects | Select-Object -Unique
    if ($uniqueProjects.Count -ne 2) { throw "Expected 2 projects formatted in batch payload" }

    # --- A4: assert batch --include values per project ---------------------
    $projACsproj = Join-Path $batchRoot 'ProjectA'
    $projBCsproj = Join-Path $batchRoot 'ProjectB'

    foreach ($call in $batchFormatCalls) {
        $proj = Extract-DotnetFormatProject -Call $call
        $includes = Extract-IncludesAfterIncludeFlag -Argv $call.argv

        if ($proj -eq $projACsproj) {
            $expectedA = @(
                (Join-Path (Join-Path $batchRoot 'ProjectA') 'File1.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectA') 'File2.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectA') 'File3.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectA') 'File4.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectA') 'File5.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectA') 'File6.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectA') 'File7.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectA') 'File8.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectA') 'File With Space.cs')
            ) | Sort-Object
            $actualA = @($includes) | Sort-Object
            $diffA = Compare-Object -ReferenceObject $expectedA -DifferenceObject $actualA
            if ($diffA) { throw "A4: ProjectA --include mismatch" }
        }
        elseif ($proj -eq $projBCsproj) {
            $expectedB = @(
                (Join-Path (Join-Path $batchRoot 'ProjectB') 'File1.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectB') 'File2.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectB') 'File3.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectB') 'File4.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectB') 'File5.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectB') 'File6.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectB') 'File7.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectB') 'File8.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectB') 'File9.cs'),
                (Join-Path (Join-Path $batchRoot 'ProjectB') 'File10.cs')
            ) | Sort-Object
            $actualB = @($includes) | Sort-Object
            $diffB = Compare-Object -ReferenceObject $expectedB -DifferenceObject $actualB
            if ($diffB) { throw "A4: ProjectB --include mismatch" }
        }
    }

    # Assert File9.cs in ProjectA was NOT in batch payload and remains untouched
    $file9Rel = Join-Path 'ProjectA' 'File9.cs'
    $file9Batch = Join-Path $batchRoot $file9Rel
    $file9Fixture = Join-Path $fixtureBase $file9Rel
    $file9BatchHash = (Get-FileHash -LiteralPath $file9Batch -Algorithm SHA256).Hash
    $file9FixtureHash = (Get-FileHash -LiteralPath $file9Fixture -Algorithm SHA256).Hash
    if ($file9BatchHash -ne $file9FixtureHash) {
        throw "A4: ProjectA/File9.cs was modified but was not in payload"
    }

    # --- required stdout literals (frozen-plan exactness) -----------------
    Write-Host ("Sequential: {0} invocations, {1} processes" -f $hookInvocationCount, $seqProcesses)
    Write-Host ("Batch: 1 invocation, {0} processes" -f $batchProcesses)

    Write-Host ("Sequential elapsed: {0:F0} ms" -f $seqTimer.Elapsed.TotalMilliseconds)
    Write-Host ("Batch elapsed: {0:F0} ms" -f $batchTimer.Elapsed.TotalMilliseconds)

    # --- formatting equivalence vs sequential baseline -------------------
    $uniquePayloadRel = $payloadRel | Select-Object -Unique
    foreach ($rel in $uniquePayloadRel) {
        $seqFile = Join-Path $seqRoot $rel
        $batchFile = Join-Path $batchRoot $rel

        $seqHash = (Get-FileHash -LiteralPath $seqFile -Algorithm SHA256).Hash
        $batchHash = (Get-FileHash -LiteralPath $batchFile -Algorithm SHA256).Hash
        if ($seqHash -ne $batchHash) {
            throw "Formatting mismatch for $rel"
        }
    }

    # --- B1: assert formatting actually happened (not vacuous) ---------------
    $formattedCount = 0
    foreach ($rel in ($payloadRel | Select-Object -Unique)) {
        $batchFile = Join-Path $batchRoot $rel
        $postHash = (Get-FileHash -LiteralPath $batchFile -Algorithm SHA256).Hash
        if ($postHash -ne $preFormatHashes[$rel]) {
            $formattedCount++
        }
    }
    if ($formattedCount -eq 0) {
        throw "B1: Formatting vacuity — no fixture file changed. dotnet format may be a no-op."
    }
    Write-Host "B1: Formatting verified — $formattedCount of $($preFormatHashes.Count) files changed by formatter"

    # --- A6: single-project 20-file batch (AC1 literal) --------------------
    $singleProjRoot = Join-Path $tempRoot 'single-proj'
    Copy-Item -Path $fixtureBase -Destination $singleProjRoot -Recurse -Force

    # Build 20-file payload targeting only ProjectA (reuse File1-8, File With Space, File9 = 10 files)
    # For 20 files, add 10 more entries (with duplicates allowed, will dedupe to 10 unique).
    $singleProjPayload = @()
    for ($i = 1; $i -le 10; $i++) {
        $name = switch ($i) {
            9 { 'File9.cs' }
            10 { 'File With Space.cs' }
            default { "File$i.cs" }
        }
        $singleProjPayload += (Join-Path 'ProjectA' $name)
    }
    # Duplicate to reach 20 entries
    $singleProjPayload += $singleProjPayload

    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile

    $singleProjCmd = ($singleProjPayload | ForEach-Object { '*** Update File: ' + (Join-Path $singleProjRoot $_) }) -join "`n"
    $stderrPath = Join-Path $tempRoot ('stderr-single-proj-' + [guid]::NewGuid().ToString('N') + '.txt')
    $singleProjRes = Invoke-FormatOnEditHook -Cwd $singleProjRoot -CommandText $singleProjCmd -StderrPath $stderrPath

    if ($singleProjRes.ExitCode -ne 0) { throw "A6: hook exit code $($singleProjRes.ExitCode) on single-project 20-file payload" }

    $singleProjCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($singleProjCalls.Count -ne 1) {
        throw "A6: Expected exactly 1 dotnet format call for single-project 20-file batch, got $($singleProjCalls.Count)"
    }
    Write-Host "A6: Single-project 20-file batch verified — 1 dotnet format call"

    # --- edge: empty payload ---------------------------------------------
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $stderrPath = Join-Path $tempRoot ('stderr-empty-' + [guid]::NewGuid().ToString('N') + '.txt')
    $emptyRes = Invoke-FormatOnEditHook -Cwd $batchRoot -CommandText '' -StderrPath $stderrPath
    if ($emptyRes.ExitCode -ne 0) { throw "hook exit code $($emptyRes.ExitCode) on empty payload" }
    if ($emptyRes.StdOut -ne '') { throw "hook wrote stdout during empty payload" }
    $emptyCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($emptyCalls.Count -ne 0) { throw "Expected 0 dotnet format calls for empty payload" }

    # --- edge: orphan .cs (no resolvable .csproj) -----------------------
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $orphanAbs = Join-Path (Join-Path $batchRoot 'Orphan') 'Orphan.cs'
    $stderrPath = Join-Path $tempRoot ('stderr-orphan-' + [guid]::NewGuid().ToString('N') + '.txt')
    $orphanRes = Invoke-FormatOnEditHook -Cwd $batchRoot -CommandText ('*** Update File: ' + $orphanAbs) -StderrPath $stderrPath
    if ($orphanRes.ExitCode -ne 0) { throw "hook exit code $($orphanRes.ExitCode) on orphan payload" }
    if ($orphanRes.StdOut -ne '') { throw "hook wrote stdout during orphan payload" }
    $orphanCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($orphanCalls.Count -ne 0) { throw "Expected 0 dotnet format calls for orphan payload" }

    # --- edge: single file includes parsing (with spaces) --------------
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $spaceRel = Join-Path 'ProjectA' 'File With Space.cs'
    $spaceAbs = Join-Path $batchRoot $spaceRel
    $stderrPath = Join-Path $tempRoot ('stderr-single-' + [guid]::NewGuid().ToString('N') + '.txt')
    $singleRes = Invoke-FormatOnEditHook -Cwd $batchRoot -CommandText ('*** Update File: ' + $spaceAbs) -StderrPath $stderrPath
    if ($singleRes.ExitCode -ne 0) { throw "hook exit code $($singleRes.ExitCode) on single-file payload" }
    if ($singleRes.StdOut -ne '') { throw "hook wrote stdout during single-file payload" }

    $singleCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($singleCalls.Count -ne 1) { throw "Expected 1 dotnet format call for single-file payload" }

    $argv = $singleCalls[0].argv
    $includes = Extract-IncludesAfterIncludeFlag -Argv $argv
    $includeArr = @($includes)
    if ($includeArr.Count -ne 1) { throw "Expected exactly 1 --include value, got $($includeArr.Count)" }
    if ($includeArr[0] -ne $spaceAbs) { throw "Single-file include did not match expected path (spaces case)" }

    # --- edge: non-.cs and nonexistent paths are ignored --------------
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $readmeAbs = Join-Path $batchRoot 'README.md'
    $missingAbs = Join-Path (Join-Path $batchRoot 'ProjectA') 'DoesNotExist.cs'
    $stderrPath = Join-Path $tempRoot ('stderr-mixed-' + [guid]::NewGuid().ToString('N') + '.txt')
    $mixedCmd = @(
        ('*** Update File: ' + $readmeAbs),
        ('*** Update File: ' + $missingAbs)
    ) -join "`n"
    $mixedRes = Invoke-FormatOnEditHook -Cwd $batchRoot -CommandText $mixedCmd -StderrPath $stderrPath
    if ($mixedRes.ExitCode -ne 0) { throw "hook exit code $($mixedRes.ExitCode) on mixed payload" }
    if ($mixedRes.StdOut -ne '') { throw "hook wrote stdout during mixed payload" }
    $mixedCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($mixedCalls.Count -ne 0) { throw "Expected 0 dotnet format calls for non-.cs/nonexistent payload" }

    # --- extra cases: .editorconfig whitespace, unused private method, unicode, syntax error ---
    $extraProj = Join-Path $tempRoot 'ExtraProj'
    $null = New-Item -ItemType Directory -Force -Path $extraProj
    Set-Content -LiteralPath (Join-Path $extraProj 'ExtraProj.csproj') -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>disable</ImplicitUsings>
    <Nullable>enable</Nullable>
  </PropertyGroup>
</Project>
"@ -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $extraProj '.editorconfig') -Value @"
root = true

[*.cs]
indent_style = space
indent_size = 2
dotnet_diagnostic.IDE0051.severity = warning
"@ -Encoding UTF8
    $wsFile = Join-Path $extraProj 'Whitespace.cs'
    $unusedFile = Join-Path $extraProj 'Unused.cs'
    $accentFile = Join-Path $extraProj ('Caf' + [char]0x00E9 + ' File.cs')
    $syntaxFile = Join-Path $extraProj 'SyntaxErr.cs'

    Set-Content -LiteralPath $wsFile -Value "namespace ExtraProj;`npublic class Whitespace`n{`n    public int X { get; set; }`n}`n" -Encoding UTF8
    Set-Content -LiteralPath $unusedFile -Value "namespace ExtraProj;`npublic class Unused`n{`n  private void NeverCalled() { }`n}`n" -Encoding UTF8
    Set-Content -LiteralPath $accentFile -Value "namespace ExtraProj;public class Cafe{public int X{get;set;}=1;}" -Encoding UTF8
    Set-Content -LiteralPath $syntaxFile -Value "namespace ExtraProj; public class Broken { public void M( {" -Encoding UTF8

    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $twoCmd = @(
        ('*** Update File: ' + $wsFile),
        ('*** Update File: ' + $unusedFile)
    ) -join "`n"
    $twoRes = Invoke-FormatOnEditHook -Cwd $extraProj -CommandText $twoCmd -StderrPath (Join-Path $tempRoot 'stderr-two.txt')
    if ($twoRes.ExitCode -ne 0) { throw "extra: hook exit code $($twoRes.ExitCode) on two-file payload" }
    $twoCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($twoCalls.Count -ne 1) { throw "extra: expected 1 call for two files in one project, got $($twoCalls.Count)" }
    $wsContent = Get-Content -LiteralPath $wsFile -Raw
    if ($wsContent -notmatch '(?m)^  public int X') { throw "extra: .editorconfig indent_size=2 not applied: $wsContent" }
    $unusedContent = Get-Content -LiteralPath $unusedFile -Raw
    if ($unusedContent -notmatch 'NeverCalled') { throw "extra: unused private method was deleted" }
    Write-Host "EXTRA: .editorconfig whitespace + unused private method + two-file single call verified"

    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $accentRes = Invoke-FormatOnEditHook -Cwd $extraProj -CommandText ('*** Update File: ' + $accentFile) -StderrPath (Join-Path $tempRoot 'stderr-accent.txt')
    if ($accentRes.ExitCode -ne 0) { throw "extra: hook exit code $($accentRes.ExitCode) on accent file" }
    $accentCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($accentCalls.Count -ne 1) { throw "extra: expected 1 call for accent file, got $($accentCalls.Count)" }
    $accentInc = @(Extract-IncludesAfterIncludeFlag -Argv $accentCalls[0].argv)
    if ($accentInc.Count -ne 1 -or $accentInc[0] -ne $accentFile) { throw "extra: accent file include mismatch: $($accentInc -join ',')" }
    $accentContent = Get-Content -LiteralPath $accentFile -Raw
    if ($accentContent -notmatch '\{ get; set; \} = 1;') { throw "extra: accent file content was not formatted: $accentContent" }
    Write-Host "EXTRA: space + accented file name verified"

    $syntaxRes = Invoke-FormatOnEditHook -Cwd $extraProj -CommandText ('*** Update File: ' + $syntaxFile) -StderrPath (Join-Path $tempRoot 'stderr-syntax.txt')
    if ($syntaxRes.ExitCode -ne 0) { throw "extra: hook exit code $($syntaxRes.ExitCode) on syntax error file" }
    $syntaxContent = Get-Content -LiteralPath $syntaxFile -Raw
    if ($syntaxContent -notmatch 'Broken' -or $syntaxContent -notmatch 'M\(') { throw "extra: syntax error file lost original words: $syntaxContent" }
    Write-Host "EXTRA: syntax error file exited 0"

    # --- style problem: hook must NOT fix it, full verify must still report it ---
    $styleProj = Join-Path $tempRoot 'StyleProj'
    $null = New-Item -ItemType Directory -Force -Path $styleProj
    $styleCsproj = Join-Path $styleProj 'StyleProj.csproj'
    Set-Content -LiteralPath $styleCsproj -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>disable</ImplicitUsings>
    <Nullable>enable</Nullable>
  </PropertyGroup>
</Project>
"@ -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $styleProj '.editorconfig') -Value @"
root = true

[*.cs]
indent_style = space
indent_size = 2
dotnet_diagnostic.IDE0005.severity = warning
"@ -Encoding UTF8
    $styleFile = Join-Path $styleProj 'Style.cs'
    Set-Content -LiteralPath $styleFile -Value "using System;`n`nnamespace StyleProj;`npublic class Style`n{`n  public int X { get; set; }`n}`n" -Encoding UTF8
    $styleRes = Invoke-FormatOnEditHook -Cwd $styleProj -CommandText ('*** Update File: ' + $styleFile) -StderrPath (Join-Path $tempRoot 'stderr-style.txt')
    if ($styleRes.ExitCode -ne 0) { throw "style: hook exit code $($styleRes.ExitCode) on style file" }
    $styleContent = Get-Content -LiteralPath $styleFile -Raw
    if ($styleContent -notmatch 'using System;') { throw "style: hook fixed the unused using (whitespace-only hook must not): $styleContent" }
    $savedPath = $env:PATH
    try {
        $env:PATH = $oldPath
        $verifyOut = @(& dotnet format $styleCsproj --verify-no-changes 2>&1)
        $verifyExit = $LASTEXITCODE
    } finally {
        $env:PATH = $savedPath
    }
    if ($verifyExit -eq 0) { throw "style: dotnet format --verify-no-changes did not report the planted unused using (exit 0, still present): $($styleContent)" }
    Write-Host "EXTRA: planted style problem not fixed by hook, reported by --verify-no-changes (exit $verifyExit)"

    # --- fallback cases: #if DEBUG, parent .globalconfig, mixed batch ---
    $extraCsproj = Join-Path $extraProj 'ExtraProj.csproj'
    $ifDebugFile = Join-Path $extraProj 'IfDebug.cs'
    $plainFile = Join-Path $extraProj 'Plain.cs'
    Set-Content -LiteralPath $ifDebugFile -Value "namespace ExtraProj;`npublic class IfDebug`n{`n#if DEBUG`n    public int D{get;set;}=1;`n#endif`n}`n" -Encoding UTF8
    Set-Content -LiteralPath $plainFile -Value "namespace ExtraProj;public class Plain{public int P{get;set;}=1;}" -Encoding UTF8

    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $ifRes = Invoke-FormatOnEditHook -Cwd $extraProj -CommandText ('*** Update File: ' + $ifDebugFile) -StderrPath (Join-Path $tempRoot 'stderr-ifdebug.txt')
    if ($ifRes.ExitCode -ne 0) { throw "fallback: hook exit code $($ifRes.ExitCode) on #if DEBUG file" }
    $ifCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($ifCalls.Count -ne 1 -or ($ifCalls[0].argv -contains '--folder')) { throw "fallback: expected 1 project call (no --folder) for #if DEBUG file, got $($ifCalls.Count)" }
    $ifContent = Get-Content -LiteralPath $ifDebugFile -Raw
    if ($ifContent -notmatch '(?m)^  public int D \{ get; set; \} = 1;') { throw "fallback: #if DEBUG body was not formatted: $ifContent" }
    $savedPath = $env:PATH
    try {
        $env:PATH = $oldPath
        $null = @(& dotnet format whitespace $extraCsproj --include 'IfDebug.cs' --verify-no-changes 2>&1)
        $ifVerifyExit = $LASTEXITCODE
    } finally {
        $env:PATH = $savedPath
    }
    if ($ifVerifyExit -ne 0) { throw "fallback: dotnet format whitespace --verify-no-changes failed for #if DEBUG (exit $ifVerifyExit)" }
    Write-Host "FALLBACK: #if DEBUG formatted via project and passed --verify-no-changes"

    # Mixed batch: plain file + #if file in the same project -> both --folder and project calls.
    Set-Content -LiteralPath $ifDebugFile -Value "namespace ExtraProj;`npublic class IfDebug`n{`n#if DEBUG`n    public int D{get;set;}=2;`n#endif`n}`n" -Encoding UTF8
    Set-Content -LiteralPath $plainFile -Value "namespace ExtraProj;public class Plain{public int P{get;set;}=2;}" -Encoding UTF8
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $mixedBatchCmd = @(
        ('*** Update File: ' + $plainFile),
        ('*** Update File: ' + $ifDebugFile)
    ) -join "`n"
    $mbRes = Invoke-FormatOnEditHook -Cwd $extraProj -CommandText $mixedBatchCmd -StderrPath (Join-Path $tempRoot 'stderr-mixed-batch.txt')
    if ($mbRes.ExitCode -ne 0) { throw "fallback: hook exit code $($mbRes.ExitCode) on mixed batch" }
    $mbCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($mbCalls.Count -ne 2) { throw "fallback: expected 2 calls (folder + project) for mixed batch, got $($mbCalls.Count)" }
    $folderCall = @($mbCalls | Where-Object { $_.argv -contains '--folder' })
    $projectCall = @($mbCalls | Where-Object { -not ($_.argv -contains '--folder') })
    if ($folderCall.Count -ne 1 -or $projectCall.Count -ne 1) { throw "fallback: mixed batch did not split into 1 folder call and 1 project call" }
    $savedPath = $env:PATH
    try {
        $env:PATH = $oldPath
        $null = @(& dotnet format whitespace $extraCsproj --include 'Plain.cs' 'IfDebug.cs' --verify-no-changes 2>&1)
        $mbVerifyExit = $LASTEXITCODE
    } finally {
        $env:PATH = $savedPath
    }
    if ($mbVerifyExit -ne 0) { throw "fallback: dotnet format whitespace --verify-no-changes failed for mixed batch (exit $mbVerifyExit)" }
    Write-Host "FALLBACK: mixed batch (plain + #if) split into folder + project calls and passed --verify-no-changes"

    # Parent .globalconfig with indent_size = 2 -> project call and passes --verify-no-changes.
    $globalCfgRoot = Join-Path $tempRoot 'GlobalCfgRoot'
    $globalCfgProj = Join-Path $globalCfgRoot 'GlobalCfgProj'
    $null = New-Item -ItemType Directory -Force -Path $globalCfgProj
    Set-Content -LiteralPath (Join-Path $globalCfgRoot '.globalconfig') -Value @"
is_global = true
indent_style = space
indent_size = 2
"@ -Encoding UTF8
    $globalCfgCsproj = Join-Path $globalCfgProj 'GlobalCfgProj.csproj'
    Set-Content -LiteralPath $globalCfgCsproj -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>disable</ImplicitUsings>
    <Nullable>enable</Nullable>
  </PropertyGroup>
</Project>
"@ -Encoding UTF8
    $globalCfgFile = Join-Path $globalCfgProj 'GlobalCfg.cs'
    Set-Content -LiteralPath $globalCfgFile -Value "namespace GlobalCfgProj;`npublic class GlobalCfg`n{`n    public int G { get; set; }`n}`n" -Encoding UTF8
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $gcRes = Invoke-FormatOnEditHook -Cwd $globalCfgProj -CommandText ('*** Update File: ' + $globalCfgFile) -StderrPath (Join-Path $tempRoot 'stderr-globalcfg.txt')
    if ($gcRes.ExitCode -ne 0) { throw "fallback: hook exit code $($gcRes.ExitCode) on .globalconfig file" }
    $gcCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($gcCalls.Count -ne 1 -or ($gcCalls[0].argv -contains '--folder')) { throw "fallback: expected 1 project call (no --folder) for .globalconfig file, got $($gcCalls.Count)" }
    $gcContent = Get-Content -LiteralPath $globalCfgFile -Raw
    if ($gcContent -notmatch '(?m)^  public int G \{ get; set; \}') { throw "fallback: parent .globalconfig indent_size=2 not applied: $gcContent" }
    $savedPath = $env:PATH
    try {
        $env:PATH = $oldPath
        $null = @(& dotnet format whitespace $globalCfgCsproj --verify-no-changes 2>&1)
        $gcVerifyExit = $LASTEXITCODE
    } finally {
        $env:PATH = $savedPath
    }
    if ($gcVerifyExit -ne 0) { throw "fallback: dotnet format whitespace --verify-no-changes failed for .globalconfig (exit $gcVerifyExit)" }
    Write-Host "FALLBACK: parent .globalconfig formatted via project and passed --verify-no-changes"

    # Gap 1: <Compile Remove="Excluded.cs" /> -> project call, excluded file left alone.
    $exclProj = Join-Path $tempRoot 'ExclProj'
    $null = New-Item -ItemType Directory -Force -Path $exclProj
    $exclCsproj = Join-Path $exclProj 'ExclProj.csproj'
    Set-Content -LiteralPath $exclCsproj -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>disable</ImplicitUsings>
    <Nullable>enable</Nullable>
  </PropertyGroup>
  <ItemGroup>
    <Compile Remove="Excluded.cs" />
  </ItemGroup>
</Project>
"@ -Encoding UTF8
    $exclFile = Join-Path $exclProj 'Excluded.cs'
    $exclRaw = "namespace ExclProj;public class Excluded{public int X{get;set;}=1;}`n"
    Set-Content -LiteralPath $exclFile -Value $exclRaw -Encoding UTF8 -NoNewline
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $exRes = Invoke-FormatOnEditHook -Cwd $exclProj -CommandText ('*** Update File: ' + $exclFile) -StderrPath (Join-Path $tempRoot 'stderr-excl.txt')
    if ($exRes.ExitCode -ne 0) { throw "fallback: hook exit code $($exRes.ExitCode) on Compile Remove file" }
    $exCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($exCalls.Count -ne 1 -or ($exCalls[0].argv -contains '--folder')) { throw "fallback: expected 1 project call (no --folder) for Compile Remove, got $($exCalls.Count)" }
    $exAfter = Get-Content -LiteralPath $exclFile -Raw
    if ($exAfter -ne $exclRaw) { throw "fallback: Compile Remove file was modified: $exAfter" }
    Write-Host "FALLBACK: Compile Remove used project mode and left excluded file alone"

    # Gap 2: <Import Project="extra.props" /> (not GetPathOfFileAbove) -> project call.
    $impProj = Join-Path $tempRoot 'ImpProj'
    $null = New-Item -ItemType Directory -Force -Path $impProj
    $impProps = Join-Path $impProj 'extra.props'
    Set-Content -LiteralPath $impProps -Value @"
<Project>
  <ItemGroup>
    <GlobalAnalyzerConfigFiles Include="custom.globalconfig" />
  </ItemGroup>
</Project>
"@ -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $impProj 'custom.globalconfig') -Value @"
is_global = true
indent_style = space
indent_size = 2
"@ -Encoding UTF8
    $impCsproj = Join-Path $impProj 'ImpProj.csproj'
    Set-Content -LiteralPath $impCsproj -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <Import Project="extra.props" />
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>disable</ImplicitUsings>
    <Nullable>enable</Nullable>
  </PropertyGroup>
</Project>
"@ -Encoding UTF8
    $impFile = Join-Path $impProj 'Imp.cs'
    Set-Content -LiteralPath $impFile -Value "namespace ImpProj;`npublic class Imp`n{`n    public int I { get; set; }`n}`n" -Encoding UTF8
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $impRes = Invoke-FormatOnEditHook -Cwd $impProj -CommandText ('*** Update File: ' + $impFile) -StderrPath (Join-Path $tempRoot 'stderr-imp.txt')
    if ($impRes.ExitCode -ne 0) { throw "fallback: hook exit code $($impRes.ExitCode) on imported props file" }
    $impCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($impCalls.Count -ne 1 -or ($impCalls[0].argv -contains '--folder')) { throw "fallback: expected 1 project call (no --folder) for imported props, got $($impCalls.Count)" }
    $impAfter = Get-Content -LiteralPath $impFile -Raw
    if ($impAfter -notmatch '(?m)^  public int I \{ get; set; \}') { throw "fallback: imported props globalconfig indent_size=2 not applied: $impAfter" }
    Write-Host "FALLBACK: non-GetPathOfFileAbove Import used project mode and applied imported globalconfig"

    # Risk 2a: <Compile Condition="'$(A)' > '1'" Remove="Excluded.cs" /> -> project call, excluded file left alone.
    $exclGtProj = Join-Path $tempRoot 'ExclGtProj'
    $null = New-Item -ItemType Directory -Force -Path $exclGtProj
    $exclGtCsproj = Join-Path $exclGtProj 'ExclGtProj.csproj'
    Set-Content -LiteralPath $exclGtCsproj -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>disable</ImplicitUsings>
    <Nullable>enable</Nullable>
    <A>2</A>
  </PropertyGroup>
  <ItemGroup>
    <Compile Condition="'`$(A)' > '1'" Remove="Excluded.cs" />
  </ItemGroup>
</Project>
"@ -Encoding UTF8
    $exclGtFile = Join-Path $exclGtProj 'Excluded.cs'
    $exclGtRaw = "namespace ExclGtProj;public class Excluded{public int X{get;set;}=1;}`n"
    Set-Content -LiteralPath $exclGtFile -Value $exclGtRaw -Encoding UTF8 -NoNewline
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $exGtRes = Invoke-FormatOnEditHook -Cwd $exclGtProj -CommandText ('*** Update File: ' + $exclGtFile) -StderrPath (Join-Path $tempRoot 'stderr-excl-gt.txt')
    if ($exGtRes.ExitCode -ne 0) { throw "fallback: hook exit code $($exGtRes.ExitCode) on Compile Remove with '>' in Condition" }
    $exGtCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($exGtCalls.Count -ne 1 -or ($exGtCalls[0].argv -contains '--folder')) { throw "fallback: expected 1 project call (no --folder) for Compile Remove with '>' in Condition, got $($exGtCalls.Count)" }
    $exGtAfter = Get-Content -LiteralPath $exclGtFile -Raw
    if ($exGtAfter -ne $exclGtRaw) { throw "fallback: Compile Remove with '>' in Condition modified excluded file: $exGtAfter" }
    Write-Host "FALLBACK: Compile Remove with '>' in Condition used project mode and left excluded file alone"

    # Risk 2b: <Import Condition="'$(A)' > '1'" Project="extra.props" /> -> project call.
    $impGtProj = Join-Path $tempRoot 'ImpGtProj'
    $null = New-Item -ItemType Directory -Force -Path $impGtProj
    $impGtProps = Join-Path $impGtProj 'extra.props'
    Set-Content -LiteralPath $impGtProps -Value @"
<Project>
  <ItemGroup>
    <GlobalAnalyzerConfigFiles Include="custom.globalconfig" />
  </ItemGroup>
</Project>
"@ -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $impGtProj 'custom.globalconfig') -Value @"
is_global = true
indent_style = space
indent_size = 2
"@ -Encoding UTF8
    $impGtCsproj = Join-Path $impGtProj 'ImpGtProj.csproj'
    Set-Content -LiteralPath $impGtCsproj -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>disable</ImplicitUsings>
    <Nullable>enable</Nullable>
    <A>2</A>
  </PropertyGroup>
  <Import Condition="'`$(A)' > '1'" Project="extra.props" />
</Project>
"@ -Encoding UTF8
    $impGtFile = Join-Path $impGtProj 'Imp.cs'
    Set-Content -LiteralPath $impGtFile -Value "namespace ImpGtProj;`npublic class Imp`n{`n    public int I { get; set; }`n}`n" -Encoding UTF8
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $impGtRes = Invoke-FormatOnEditHook -Cwd $impGtProj -CommandText ('*** Update File: ' + $impGtFile) -StderrPath (Join-Path $tempRoot 'stderr-imp-gt.txt')
    if ($impGtRes.ExitCode -ne 0) { throw "fallback: hook exit code $($impGtRes.ExitCode) on Import with '>' in Condition" }
    $impGtCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($impGtCalls.Count -ne 1 -or ($impGtCalls[0].argv -contains '--folder')) { throw "fallback: expected 1 project call (no --folder) for Import with '>' in Condition, got $($impGtCalls.Count)" }
    $impGtAfter = Get-Content -LiteralPath $impGtFile -Raw
    if ($impGtAfter -notmatch '(?m)^  public int I \{ get; set; \}') { throw "fallback: Import with '>' in Condition globalconfig indent_size=2 not applied: $impGtAfter" }
    Write-Host "FALLBACK: Import with '>' in Condition used project mode and applied imported globalconfig"

    # Case 1: EnableDefaultCompileItems=false and EnableDefaultItems=false -> project call, only included file changed.
    foreach ($propName in @('EnableDefaultCompileItems', 'EnableDefaultItems')) {
        $defProj = Join-Path $tempRoot ("NoDefault-" + $propName)
        $null = New-Item -ItemType Directory -Force -Path $defProj
        $defCsproj = Join-Path $defProj ("NoDefault-" + $propName + ".csproj")
        Set-Content -LiteralPath $defCsproj -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>disable</ImplicitUsings>
    <Nullable>enable</Nullable>
    <$propName>false</$propName>
  </PropertyGroup>
  <ItemGroup>
    <Compile Include="Included.cs" />
  </ItemGroup>
</Project>
"@ -Encoding UTF8
        $incFile = Join-Path $defProj 'Included.cs'
        $incRaw = "namespace NoDefault;public class Included{public int X{get;set;}=1;}`n"
        $notIncFile = Join-Path $defProj 'NotIncluded.cs'
        $notIncRaw = "namespace NoDefault;public class NotIncluded{public int Y{get;set;}=2;}`n"
        Set-Content -LiteralPath $incFile -Value $incRaw -Encoding UTF8 -NoNewline
        Set-Content -LiteralPath $notIncFile -Value $notIncRaw -Encoding UTF8 -NoNewline
        $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
        $null = Clear-LogFile $logFile
        $defCmd = @(
            ('*** Update File: ' + $incFile),
            ('*** Update File: ' + $notIncFile)
        ) -join "`n"
        $defRes = Invoke-FormatOnEditHook -Cwd $defProj -CommandText $defCmd -StderrPath (Join-Path $tempRoot ("stderr-nodef-" + $propName + ".txt"))
        if ($defRes.ExitCode -ne 0) { throw "fallback: hook exit code $($defRes.ExitCode) on $propName=false" }
        $defCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
        if ($defCalls.Count -ne 1 -or ($defCalls[0].argv -contains '--folder')) { throw "fallback: expected 1 project call (no --folder) for $propName=false, got $($defCalls.Count)" }
        $incAfter = Get-Content -LiteralPath $incFile -Raw
        $notIncAfter = Get-Content -LiteralPath $notIncFile -Raw
        if ($incAfter -eq $incRaw) { throw "fallback: included file was not formatted for $propName=false" }
        if ($notIncAfter -ne $notIncRaw) { throw "fallback: non-included file was modified for $propName=false`: $notIncAfter" }
        Write-Host "FALLBACK: $propName=false used project mode, formatted included file, and left other file alone"
    }

    # Case 2: Directory.Build.props importing parent with GetPathOfFileAbove -> --folder call and file changed.
    $parentPropsRoot = Join-Path $tempRoot 'ParentPropsRoot'
    $parentPropsProj = Join-Path $parentPropsRoot 'ChildProj'
    $null = New-Item -ItemType Directory -Force -Path $parentPropsProj
    Set-Content -LiteralPath (Join-Path $parentPropsRoot 'Directory.Build.props') -Value @"
<Project>
  <PropertyGroup>
    <Nullable>enable</Nullable>
  </PropertyGroup>
</Project>
"@ -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $parentPropsProj 'Directory.Build.props') -Value @"
<Project>
  <Import Project="`$([MSBuild]::GetPathOfFileAbove('Directory.Build.props', '`$(MSBuildThisFileDirectory)../'))" />
</Project>
"@ -Encoding UTF8
    $ppCsproj = Join-Path $parentPropsProj 'ChildProj.csproj'
    Set-Content -LiteralPath $ppCsproj -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>disable</ImplicitUsings>
  </PropertyGroup>
</Project>
"@ -Encoding UTF8
    $ppFile = Join-Path $parentPropsProj 'Child.cs'
    $ppRaw = "namespace ChildProj;public class Child{public int C{get;set;}=1;}`n"
    Set-Content -LiteralPath $ppFile -Value $ppRaw -Encoding UTF8 -NoNewline
    $null = Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue
    $null = Clear-LogFile $logFile
    $ppRes = Invoke-FormatOnEditHook -Cwd $parentPropsProj -CommandText ('*** Update File: ' + $ppFile) -StderrPath (Join-Path $tempRoot 'stderr-parent-props.txt')
    if ($ppRes.ExitCode -ne 0) { throw "fallback: hook exit code $($ppRes.ExitCode) on GetPathOfFileAbove Directory.Build.props" }
    $ppCalls = @(Get-DotnetFormatCalls -LogFile $logFile)
    if ($ppCalls.Count -ne 1 -or -not ($ppCalls[0].argv -contains '--folder')) { throw "fallback: expected 1 --folder call for GetPathOfFileAbove Directory.Build.props, got $($ppCalls.Count)" }
    $ppAfter = Get-Content -LiteralPath $ppFile -Raw
    if ($ppAfter -eq $ppRaw) { throw "fallback: GetPathOfFileAbove Directory.Build.props file was not formatted" }
    Write-Host "FALLBACK: GetPathOfFileAbove Directory.Build.props used --folder mode and formatted file"

    $success = $true
} finally {
    if ($env:PATH -and $shimDir) {
        $env:PATH = $oldPath
    }
    $env:FORMAT_ON_EDIT_DOTNET_SEAM = $null
    if ($shimDir -and (Test-Path -LiteralPath $shimDir)) {
        if ($success) {
            Remove-Item -LiteralPath $shimDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if ($success) {
        if (Test-Path -LiteralPath $tempRoot) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if (-not $success) {
        Write-Host "DEBUG: preserved tempRoot at $tempRoot"
    }
}

exit 0
