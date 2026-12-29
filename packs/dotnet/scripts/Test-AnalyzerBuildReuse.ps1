#!/usr/bin/env pwsh
# Self-test for analyzer build reuse: when nothing changed between the Roslyn and
# complexity gates, the second gate reads the first gate's build output instead
# of compiling again. Any input change, a threshold swap, an unreadable entry or
# HARNESS_ANALYZER_REUSE=0 forces a rebuild; failed and mid-build edits are not
# stored.
#
#   pwsh ./packs/dotnet/scripts/Test-AnalyzerBuildReuse.ps1 [-Case <int[]>]
# -Case runs only the listed cases; each case primes its own cache and the
# cases 16-22 use their own fixture folder, so a case also passes on its own.

[CmdletBinding()]
param([int[]]$Case = @())

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Harness-only: this test needs the pack templates and a real dotnet SDK, so
# install-gates.ps1 does not copy it to consumer repositories.
$harnessRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
$templateProps = Join-Path $harnessRoot 'packs/dotnet/templates/Directory.Build.props'
$templateEditorConfig = Join-Path $harnessRoot 'packs/dotnet/templates/editorconfig-gates.ini'

$checks = 0
$failures = 0

function Assert-That {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')

    $script:checks++
    if ($Condition) {
        Write-Host ("  ok    {0}" -f $Name)
    }
    else {
        Write-Host ("  FAIL  {0}" -f $Name) -ForegroundColor Red
        if ($Detail) { Write-Host ("        {0}" -f $Detail) -ForegroundColor DarkGray }
        $script:failures++
    }
}

$tempDirs = [System.Collections.ArrayList]::new()

function New-TempDir {
    param([string]$Prefix)
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("$Prefix-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    [void]$script:tempDirs.Add($path)
    return $path
}

function Set-GateRepoConfig {
    param([string]$Repo)

    $propsText = (Get-Content -LiteralPath $templateProps -Raw).Replace(
        '</Project>',
        "  <Import Project=`"Directory.Build.local.props`" Condition=`"Exists('Directory.Build.local.props')`" />`n</Project>")
    Set-Content -LiteralPath (Join-Path $Repo 'Directory.Build.props') -Encoding UTF8 -Value $propsText -NoNewline
    Set-Content -LiteralPath (Join-Path $Repo 'CodeMetricsConfig.txt') -Encoding UTF8 -Value "CA1502: 15`n"
    $editorConfig = "root = true`n" + (Get-Content -LiteralPath $templateEditorConfig -Raw)
    Set-Content -LiteralPath (Join-Path $Repo '.editorconfig') -Encoding UTF8 -Value $editorConfig -NoNewline
    Set-Content -LiteralPath (Join-Path $Repo '.gitignore') -Encoding UTF8 -Value @(
        'bin/'
        'obj/'
        'Directory.Build.local.props'
        'A/Ignored.cs'
        '*.ruleset'
    )
    Set-Content -LiteralPath (Join-Path $Repo 'Directory.Build.local.props') -Encoding UTF8 -Value @(
        '<Project>'
        '  <PropertyGroup>'
        '    <HarnessReuseProbe>0</HarnessReuseProbe>'
        '  </PropertyGroup>'
        '</Project>'
    )
}

function Copy-GatesToRepo {
    param([string]$Repo)
    $scriptsDir = Join-Path $Repo 'scripts'
    New-Item -ItemType Directory -Path $scriptsDir -Force | Out-Null
    foreach ($name in '_gate-common.ps1', '_harness-config.ps1', 'run-roslyn-analyzers.ps1', 'run-cyclomatic-complexity.ps1') {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $scriptsDir $name) -Force
    }
    return $scriptsDir
}

function New-Fixture {
    param([string]$ParentDir = '')

    if ($ParentDir) {
        $repo = Join-Path $ParentDir ('repo-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $repo -Force | Out-Null
        [void]$script:tempDirs.Add($repo)
    }
    else {
        $repo = New-TempDir -Prefix 'analyzer-reuse'
    }
    [void](Copy-GatesToRepo -Repo $repo)
    Set-GateRepoConfig -Repo $repo

    New-Item -ItemType Directory -Path (Join-Path $repo 'A') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $repo 'A/A.csproj') -Encoding UTF8 -Value @(
        '<Project Sdk="Microsoft.NET.Sdk">'
        '  <PropertyGroup>'
        '    <TargetFramework>net8.0</TargetFramework>'
        '  </PropertyGroup>'
        '</Project>'
    )

    $mixed = @(
        'namespace A;'
        ''
        'public sealed class Mixed'
        '{'
        '    public int UnusedMethod() => 1;'
        ''
        '    public static int Route(int n)'
        '    {'
    )
    for ($i = 1; $i -le 15; $i++) {
        $mixed += "        if (n == $i) { return $i; }"
    }
    $mixed += @('        return 0;', '    }', '}')
    Set-Content -LiteralPath (Join-Path $repo 'A/Mixed.cs') -Encoding UTF8 -Value $mixed

    Set-Content -LiteralPath (Join-Path $repo 'A/Clean.cs') -Encoding UTF8 -Value @(
        'namespace A;'
        ''
        'public static class Clean'
        '{'
        '    public static int Add(int a, int b) => a + b;'
        '}'
    )

    $sln = @(
        'Microsoft Visual Studio Solution File, Format Version 12.00'
        '# Visual Studio Version 17'
        'VisualStudioVersion = 17.0.31903.59'
        'MinimumVisualStudioVersion = 10.0.40219.1'
        'Project("{FAE04EC0-301F-11D3-BF4B-00C04F79EFBC}") = "A", "A/A.csproj", "{11111111-1111-1111-1111-111111111111}"'
        'EndProject'
        'Global'
        ' GlobalSection(SolutionConfigurationPlatforms) = preSolution'
        '  Debug|Any CPU = Debug|Any CPU'
        ' EndGlobalSection'
        ' GlobalSection(ProjectConfigurationPlatforms) = postSolution'
        '  {11111111-1111-1111-1111-111111111111}.Debug|Any CPU.ActiveCfg = Debug|Any CPU'
        '  {11111111-1111-1111-1111-111111111111}.Debug|Any CPU.Build.0 = Debug|Any CPU'
        ' EndGlobalSection'
        'EndGlobal'
    )
    Set-Content -LiteralPath (Join-Path $repo 'Test.sln') -Encoding UTF8 -Value $sln

    Push-Location $repo
    try {
        & git init --quiet 2>&1 | Out-Null
        & git add -A 2>&1 | Out-Null
        & git -c user.email=test@example.invalid -c user.name=harness commit --quiet -m baseline 2>&1 | Out-Null
    }
    finally {
        Pop-Location
    }
    return $repo
}

function Get-CachePath {
    param([string]$Repo)
    $gitDir = (& git -C $Repo rev-parse --absolute-git-dir 2>&1 | Out-String).Trim()
    if (-not $gitDir) { throw 'could not resolve git dir' }
    return Join-Path (Join-Path $gitDir 'harness-cache') 'analyzer-build.json'
}

function Remove-Cache {
    param([string]$CachePath)
    if (Test-Path -LiteralPath $CachePath) {
        Remove-Item -LiteralPath $CachePath -Force
    }
}

function Invoke-Gate {
    param(
        [string]$Repo,
        [string]$Script,
        [string[]]$GateArgs = @(),
        [hashtable]$EnvVars = @{}
    )

    $vars = @{ HARNESS_REPO_ROOT = $Repo; HARNESS_ANALYZER_REUSE = '' }
    foreach ($key in $EnvVars.Keys) { $vars[$key] = [string]$EnvVars[$key] }
    $previous = @{}
    foreach ($key in $vars.Keys) {
        $previous[$key] = [Environment]::GetEnvironmentVariable($key)
    }
    try {
        foreach ($key in $vars.Keys) {
            [Environment]::SetEnvironmentVariable($key, $vars[$key])
        }
        $out = & pwsh -NoProfile -File (Join-Path $Repo "scripts/$Script") @GateArgs 2>&1 | Out-String
        $exit = $LASTEXITCODE
    }
    finally {
        foreach ($key in $previous.Keys) {
            [Environment]::SetEnvironmentVariable($key, $previous[$key])
        }
    }
    return [PSCustomObject]@{ Exit = [int]$exit; Output = $out }
}

function Get-BuildCount {
    param([string]$Output)
    return @($Output -split "`r?`n" | Where-Object { $_ -match '^Analyzer build: mode=' }).Count
}

function Test-ReuseLine {
    param([string]$Output)
    return ($Output -match 'Analyzer build: reused the build from \d{2}:\d{2}:\d{2}, nothing changed since \(was: Analyzer build: mode=')
}

function Assert-Built {
    param([string]$Name, $Result)
    Assert-That "$Name - rebuilds instead of reusing" `
        ((Get-BuildCount $Result.Output) -eq 1 -and -not (Test-ReuseLine $Result.Output)) `
        "builds=$((Get-BuildCount $Result.Output)); reuse=$((Test-ReuseLine $Result.Output)); tail: $((($Result.Output -split "`r?`n") | Select-Object -Last 4) -join ' / ')"
}

function Assert-CacheExists {
    param([string]$Name, [string]$PathToCheck)
    Assert-That "$Name - cache entry exists after the priming run" `
        (Test-Path -LiteralPath $PathToCheck) `
        "no cache entry at $PathToCheck"
}

$allCases = @(1..22)
$selected = if ($Case.Count -eq 0) { $allCases } else { @($Case) }
foreach ($caseNumber in $selected) {
    if ($caseNumber -notin $allCases) { throw "unknown -Case $caseNumber (valid: 1-22)" }
}

Write-Host ''
Write-Host 'Analyzer build reuse'
Write-Host ''

$repo = $null
try {
    $repo = $null
    $cachePath = $null
    if (@($selected | Where-Object { $_ -le 15 }).Count -gt 0) {
        $repo = New-Fixture
        $cachePath = Get-CachePath $repo
    }
    $roslyn = 'run-roslyn-analyzers.ps1'
    $complexity = 'run-cyclomatic-complexity.ps1'
    $mixedArgs = @('-Files', 'A/Mixed.cs')

    if ($selected -contains 1) {
    Write-Host 'Case 1: roslyn then complexity reuses the build'
    $rRoslyn = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-That 'roslyn first run builds and reports CA1822 with exit 1' `
        ($rRoslyn.Exit -eq 1 -and $rRoslyn.Output -match 'CA1822' -and $rRoslyn.Output -match 'A/Mixed\.cs' -and (Get-BuildCount $rRoslyn.Output) -eq 1) `
        "exit $($rRoslyn.Exit); builds=$(Get-BuildCount $rRoslyn.Output)"
    Assert-That 'roslyn first run stores the cache entry' (Test-Path -LiteralPath $cachePath)
    $rComplex = Invoke-Gate -Repo $repo -Script $complexity -GateArgs $mixedArgs
    Assert-That 'complexity reuses and still reports CA1502 with exit 1' `
        ($rComplex.Exit -eq 1 -and $rComplex.Output -match 'CA1502' -and $rComplex.Output -match 'A/Mixed\.cs' -and (Test-ReuseLine $rComplex.Output) -and (Get-BuildCount $rComplex.Output) -eq 0) `
        "exit $($rComplex.Exit); builds=$(Get-BuildCount $rComplex.Output); reuse=$(Test-ReuseLine $rComplex.Output)"
    }

    if ($selected -contains 2) {
    Write-Host 'Case 2: complexity then roslyn reuses the build'
    Remove-Cache $cachePath
    $rComplex2 = Invoke-Gate -Repo $repo -Script $complexity -GateArgs $mixedArgs
    Assert-That 'complexity first run builds and reports CA1502 with exit 1' `
        ($rComplex2.Exit -eq 1 -and $rComplex2.Output -match 'CA1502' -and (Get-BuildCount $rComplex2.Output) -eq 1) `
        "exit $($rComplex2.Exit); builds=$(Get-BuildCount $rComplex2.Output)"
    $rRoslyn2 = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-That 'roslyn reuses and still reports CA1822 with exit 1' `
        ($rRoslyn2.Exit -eq 1 -and $rRoslyn2.Output -match 'CA1822' -and (Test-ReuseLine $rRoslyn2.Output) -and (Get-BuildCount $rRoslyn2.Output) -eq 0) `
        "exit $($rRoslyn2.Exit); builds=$(Get-BuildCount $rRoslyn2.Output); reuse=$(Test-ReuseLine $rRoslyn2.Output)"
    }

    if ($selected -contains 3) {
    Write-Host 'Case 3: editing a tracked .cs file invalidates'
    $null = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'tracked .cs edit' $cachePath
    Add-Content -LiteralPath (Join-Path $repo 'A/Mixed.cs') -Value "`n// tracked edit"
    $r = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'tracked .cs edit' $r
    }

    if ($selected -contains 4) {
    Write-Host 'Case 4: adding an untracked .cs file invalidates'
    $null = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'untracked .cs' $cachePath
    Set-Content -LiteralPath (Join-Path $repo 'A/Untracked.cs') -Encoding UTF8 -Value @(
        'namespace A;'
        ''
        'public static class Untracked'
        '{'
        '    public static int Value() => 1;'
        '}'
    )
    $r = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'untracked .cs' $r
    }

    if ($selected -contains 5) {
    Write-Host 'Case 5: editing .editorconfig invalidates'
    $null = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists '.editorconfig edit' $cachePath
    Add-Content -LiteralPath (Join-Path $repo '.editorconfig') -Value "`n# reuse probe"
    $r = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-Built '.editorconfig edit' $r
    }

    if ($selected -contains 6) {
    Write-Host 'Case 6: editing an imported ignored props file invalidates'
    $null = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'ignored imported props edit' $cachePath
    Set-Content -LiteralPath (Join-Path $repo 'Directory.Build.local.props') -Encoding UTF8 -Value @(
        '<Project>'
        '  <PropertyGroup>'
        '    <HarnessReuseProbe>1</HarnessReuseProbe>'
        '  </PropertyGroup>'
        '</Project>'
    )
    $r = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'ignored imported props edit' $r
    }

    if ($selected -contains 7) {
    Write-Host 'Case 7: a new commit with different content invalidates'
    $null = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'new commit' $cachePath
    Push-Location $repo
    try {
        & git add -A 2>&1 | Out-Null
        & git -c user.email=test@example.invalid -c user.name=harness commit --quiet -m changed 2>&1 | Out-Null
    }
    finally { Pop-Location }
    $r = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'new commit' $r
    }

    if ($selected -contains 8) {
    Write-Host 'Case 8: a different target list invalidates'
    $null = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'different target list' $cachePath
    $r = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs @('-Files', 'A/Clean.cs')
    Assert-Built 'different target list' $r
    Assert-That 'different target list exits 0' ($r.Exit -eq 0) "exit $($r.Exit)"
    }

    if ($selected -contains 9) {
    Write-Host 'Case 9: -All against a scoped cache invalidates'
    $null = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists '-All against scoped' $cachePath
    $r = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs @('-All')
    Assert-Built '-All against scoped' $r
    Assert-That '-All build uses full mode' ($r.Output -match '^Analyzer build: mode=full' -or $r.Output -match "`nAnalyzer build: mode=full") 'expected a full-mode build line'
    }

    if ($selected -contains 10) {
    Write-Host 'Case 10: an entry older than 60 minutes is ignored'
    $null = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'expired entry' $cachePath
    $entry = Get-Content -LiteralPath $cachePath -Raw | ConvertFrom-Json
    $entry.createdUtc = [DateTime]::UtcNow.AddMinutes(-61).ToString('o')
    Set-Content -LiteralPath $cachePath -Encoding UTF8 -NoNewline -Value ($entry | ConvertTo-Json -Depth 6)
    $r = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'expired entry' $r
    }

    if ($selected -contains 11) {
    Write-Host 'Case 11: a corrupt entry is ignored'
    $null = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'corrupt entry' $cachePath
    Set-Content -LiteralPath $cachePath -Encoding UTF8 -Value '{ not valid json'
    $r = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'corrupt entry' $r
    Assert-That 'a valid entry is stored after the corrupt one' `
        (Test-Path -LiteralPath $cachePath) `
        'expected the cache to be rewritten'
    }

    if ($selected -contains 12) {
    Write-Host 'Case 12: HARNESS_ANALYZER_REUSE=0 disables reuse'
    $null = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'HARNESS_ANALYZER_REUSE=0' $cachePath
    $r = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs -EnvVars @{ HARNESS_ANALYZER_REUSE = '0' }
    Assert-Built 'HARNESS_ANALYZER_REUSE=0' $r
    }

    if ($selected -contains 13) {
    Write-Host 'Case 13: -Threshold 6 neither reuses nor stores'
    Remove-Cache $cachePath
    $rDefault = Invoke-Gate -Repo $repo -Script $complexity -GateArgs @('-All')
    Assert-That 'default threshold primes the cache' `
        ((Get-BuildCount $rDefault.Output) -eq 1 -and (Test-Path -LiteralPath $cachePath)) `
        "builds=$(Get-BuildCount $rDefault.Output)"
    $beforeThreshold = [System.IO.File]::ReadAllBytes($cachePath)
    $rThreshold = Invoke-Gate -Repo $repo -Script $complexity -GateArgs @('-All', '-Threshold', '6')
    $afterThreshold = [System.IO.File]::ReadAllBytes($cachePath)
    Assert-Built '-Threshold 6 does not reuse' $rThreshold
    Assert-That '-Threshold 6 does not overwrite the stored entry' `
        ([System.Linq.Enumerable]::SequenceEqual($beforeThreshold, $afterThreshold)) `
        'the threshold-swap build changed the cache entry'
    Remove-Cache $cachePath
    $rThresholdNoCache = Invoke-Gate -Repo $repo -Script $complexity -GateArgs @('-All', '-Threshold', '6')
    Assert-Built '-Threshold 6 with no cache builds' $rThresholdNoCache
    Assert-That '-Threshold 6 stores nothing when the cache starts empty' `
        (-not (Test-Path -LiteralPath $cachePath)) `
        'the threshold-swap build created a cache entry'
    }

    if ($selected -contains 14) {
    Write-Host 'Case 14: a compile error is not stored'
    Remove-Cache $cachePath
    Set-Content -LiteralPath (Join-Path $repo 'A/Clean.cs') -Encoding UTF8 -Value @(
        'namespace A;'
        ''
        'public static class Clean'
        '{'
        '    public static int Add(int a) => ;'
        '}'
    )
    $rCompile = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs @('-Files', 'A/Clean.cs')
    Assert-That 'compile error exits 1 with a compiler error' `
        ($rCompile.Exit -eq 1 -and $rCompile.Output -match ':\s+error\s+CS') `
        "exit $($rCompile.Exit)"
    Assert-That 'compile error does not store an entry' `
        (-not (Test-Path -LiteralPath $cachePath)) `
        'a failed compile was cached'
    Set-Content -LiteralPath (Join-Path $repo 'A/Clean.cs') -Encoding UTF8 -Value @(
        'namespace A;'
        ''
        'public static class Clean'
        '{'
        '    public static int Add(int a, int b) => a + b;'
        '}'
    )
    }

    if ($selected -contains 15) {
    Write-Host 'Case 15: a file edited during the build is not stored'
    Remove-Cache $cachePath
    $realDotnetCommand = Get-Command dotnet -CommandType Application | Select-Object -First 1
    $realDotnet = $realDotnetCommand.Source
    $shimDir = New-TempDir -Prefix 'analyzer-reuse-dotnet-shim'
    Set-Content -LiteralPath (Join-Path $shimDir 'dotnet-shim.ps1') -Encoding UTF8 -Value @(
        '[CmdletBinding(PositionalBinding = $false)]'
        'param([Parameter(ValueFromRemainingArguments = $true)][string[]]$CommandArgs)'
        '$real = $env:HARNESS_REUSE_REAL_DOTNET'
        "if (`$CommandArgs.Count -gt 0 -and `$CommandArgs[0] -eq 'build') {"
        '    $touch = $env:HARNESS_REUSE_TEST_TOUCH'
        '    $done = $env:HARNESS_REUSE_TEST_DONE'
        '    if ($touch -and $done -and -not (Test-Path -LiteralPath $done)) {'
        '        [System.IO.File]::AppendAllText($touch, "`n// edited during build`n")'
        '        [System.IO.File]::WriteAllText($done, "done")'
        '    }'
        '}'
        '& $real @CommandArgs'
        'exit $LASTEXITCODE'
    )
    if ($IsWindows) {
        Set-Content -LiteralPath (Join-Path $shimDir 'dotnet.cmd') -Encoding Ascii -Value @(
            '@echo off'
            'pwsh -NoProfile -File "%~dp0dotnet-shim.ps1" %*'
            'exit /b %ERRORLEVEL%'
        )
    }
    else {
        $unixShim = Join-Path $shimDir 'dotnet'
        Set-Content -LiteralPath $unixShim -Encoding UTF8 -Value @(
            '#!/bin/sh'
            'exec pwsh -NoProfile -File "$(dirname "$0")/dotnet-shim.ps1" "$@"'
        )
        & chmod +x $unixShim
    }
    $touchFile = Join-Path $repo 'A/Clean.cs'
    $doneFile = Join-Path (New-TempDir -Prefix 'analyzer-reuse-done') 'done.txt'
    $oldPath = [Environment]::GetEnvironmentVariable('PATH')
    $rEdit = Invoke-Gate -Repo $repo -Script $roslyn -GateArgs $mixedArgs -EnvVars @{
        PATH                     = "$shimDir$([System.IO.Path]::PathSeparator)$oldPath"
        HARNESS_REUSE_REAL_DOTNET = $realDotnet
        HARNESS_REUSE_TEST_TOUCH = $touchFile
        HARNESS_REUSE_TEST_DONE  = $doneFile
    }
    Assert-That 'the shim edited the file during the build' `
        (Test-Path -LiteralPath $doneFile) `
        'the dotnet shim did not run its build branch'
    Assert-That 'the shimmed build ran and finished' `
        ((Get-BuildCount $rEdit.Output) -eq 1 -and $rEdit.Exit -eq 1) `
        "exit $($rEdit.Exit); builds=$(Get-BuildCount $rEdit.Output)"
    Assert-That 'a file edited during the build leaves no cache entry' `
        (-not (Test-Path -LiteralPath $cachePath)) `
        "exit $($rEdit.Exit); builds=$(Get-BuildCount $rEdit.Output)"
    }

    if ($selected -contains 16) {
    Write-Host 'Case 16: a relevant environment variable change invalidates'
    $caseRepo16 = New-Fixture
    $cachePath16 = Get-CachePath $caseRepo16
    $null = Invoke-Gate -Repo $caseRepo16 -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'environment variable change' $cachePath16
    $rEnv16 = Invoke-Gate -Repo $caseRepo16 -Script $roslyn -GateArgs $mixedArgs -EnvVars @{ NoWarn = 'CA1822' }
    Assert-Built 'environment variable change' $rEnv16
    }

    if ($selected -contains 17) {
    Write-Host 'Case 17: editing an ignored .cs or .ruleset file invalidates'
    $caseRepo17 = New-Fixture
    Set-Content -LiteralPath (Join-Path $caseRepo17 'A/Ignored.cs') -Encoding UTF8 -Value @(
        'namespace A;'
        ''
        'public static class Ignored'
        '{'
        '    public static int Value() => 1;'
        '}'
    )
    $cachePath17 = Get-CachePath $caseRepo17
    $null = Invoke-Gate -Repo $caseRepo17 -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'ignored .cs edit' $cachePath17
    Add-Content -LiteralPath (Join-Path $caseRepo17 'A/Ignored.cs') -Value "`n// ignored edit"
    $r17 = Invoke-Gate -Repo $caseRepo17 -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'ignored .cs edit' $r17
    Set-Content -LiteralPath (Join-Path $caseRepo17 'local.ruleset') -Encoding UTF8 -Value '<RuleSet Name="probe" />'
    $null = Invoke-Gate -Repo $caseRepo17 -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'ignored .ruleset edit' $cachePath17
    Add-Content -LiteralPath (Join-Path $caseRepo17 'local.ruleset') -Value "`n<!-- ruleset edit -->"
    $r17b = Invoke-Gate -Repo $caseRepo17 -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'ignored .ruleset edit' $r17b
    }

    if ($selected -contains 18) {
    Write-Host 'Case 18: editing a parent-folder .editorconfig invalidates'
    $caseParent18 = New-TempDir -Prefix 'analyzer-reuse-parent'
    $caseRepo18 = New-Fixture -ParentDir $caseParent18
    Set-Content -LiteralPath (Join-Path $caseParent18 '.editorconfig') -Encoding UTF8 -Value "root = true`n# v1`n"
    $cachePath18 = Get-CachePath $caseRepo18
    $null = Invoke-Gate -Repo $caseRepo18 -Script $roslyn -GateArgs $mixedArgs
    Assert-CacheExists 'parent .editorconfig edit' $cachePath18
    Add-Content -LiteralPath (Join-Path $caseParent18 '.editorconfig') -Value "# v2"
    $r18 = Invoke-Gate -Repo $caseRepo18 -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'parent .editorconfig edit' $r18
    # A tracked symlink (index mode 120000, no worktree file needed) makes
    # the key unreadable: the gate rebuilds and stores nothing new.
    $beforeBytes18 = [System.IO.File]::ReadAllBytes($cachePath18)
    $blobFile18 = Join-Path (New-TempDir -Prefix 'analyzer-reuse-symlink') 'target.txt'
    Set-Content -LiteralPath $blobFile18 -Encoding UTF8 -Value 'Clean.cs' -NoNewline
    Push-Location $caseRepo18
    try {
        $blobSha18 = ((& git hash-object -w $blobFile18 2>$null | Select-Object -First 1).ToString().Trim())
        & git update-index --add --cacheinfo "120000,$blobSha18,A/Link.cs" 2>&1 | Out-Null
        & git -c user.email=test@example.invalid -c user.name=harness commit --quiet -m symlink 2>&1 | Out-Null
        $linkLine18 = ((& git ls-files -s A/Link.cs 2>$null | Select-Object -First 1).ToString().Trim())
    }
    finally { Pop-Location }
    Assert-That 'tracked symlink setup committed mode 120000' `
        ($linkLine18.StartsWith('120000')) `
        "git ls-files -s A/Link.cs gave: $linkLine18"
    $r18Link = Invoke-Gate -Repo $caseRepo18 -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'tracked symlink' $r18Link
    Assert-That 'a tracked symlink stores nothing new' `
        ([System.IO.File]::Exists($cachePath18) -and [System.Linq.Enumerable]::SequenceEqual($beforeBytes18, [System.IO.File]::ReadAllBytes($cachePath18))) `
        'the cache entry changed despite the tracked symlink'
    }

    if ($selected -contains 19) {
    Write-Host 'Case 19: a submodule disables reuse and store'
    $caseRepo19 = New-Fixture
    $subRepo19 = New-TempDir -Prefix 'analyzer-reuse-sub'
    Push-Location $subRepo19
    try {
        & git init --quiet 2>&1 | Out-Null
        Set-Content -LiteralPath (Join-Path $subRepo19 'Sub.cs') -Encoding UTF8 -Value @(
            'namespace Sub;'
            ''
            'public static class Sub'
            '{'
            '    public static int Value() => 1;'
            '}'
        )
        & git add -A 2>&1 | Out-Null
        & git -c user.email=test@example.invalid -c user.name=harness commit --quiet -m sub 2>&1 | Out-Null
    }
    finally { Pop-Location }
    $subFiles19 = ((& git -C $subRepo19 ls-files 2>$null) -join "`n")
    Assert-That 'submodule setup committed Sub.cs' `
        ($subFiles19 -match '(?m)^Sub\.cs$') `
        "git ls-files in the submodule fixture gave: $subFiles19"
    Push-Location $caseRepo19
    try {
        & git -c protocol.file.allow=always submodule add --quiet $subRepo19 sub 2>&1 | Out-Null
        & git add -A 2>&1 | Out-Null
        & git -c user.email=test@example.invalid -c user.name=harness commit --quiet -m add-submodule 2>&1 | Out-Null
        $subLine19 = ((& git ls-files -s sub 2>$null | Select-Object -First 1).ToString().Trim())
    }
    finally { Pop-Location }
    Assert-That 'submodule setup committed mode 160000' `
        ($subLine19.StartsWith('160000')) `
        "git ls-files -s sub gave: $subLine19"
    $cachePath19 = Get-CachePath $caseRepo19
    $null = Invoke-Gate -Repo $caseRepo19 -Script $roslyn -GateArgs $mixedArgs
    Assert-That 'a repo with a submodule stores no entry' `
        (-not (Test-Path -LiteralPath $cachePath19)) `
        'an entry was stored despite the submodule'
    Add-Content -LiteralPath (Join-Path $caseRepo19 'sub/Sub.cs') -Value "`n// submodule edit"
    $r19 = Invoke-Gate -Repo $caseRepo19 -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'edit inside a dirty submodule' $r19
    }

    if ($selected -contains 20) {
    Write-Host 'Case 20: a threshold-swap stamp written during the build prevents storing'
    $caseRepo20 = New-Fixture
    $cachePath20 = Get-CachePath $caseRepo20
    $stampPath20 = Join-Path (Split-Path $cachePath20 -Parent) 'threshold-swap-stamp.txt'
    # The shim appends to the stamp; the harness-cache folder must exist first
    # or AppendAllText throws and the stamp is never written (done.txt is not
    # proof the stamp was written, so the check below reads the stamp itself).
    New-Item -ItemType Directory -Path (Split-Path $stampPath20 -Parent) -Force | Out-Null
    $realDotnet20 = (Get-Command dotnet -CommandType Application | Select-Object -First 1).Source
    $shimDir20 = New-TempDir -Prefix 'analyzer-reuse-stamp-shim'
    Set-Content -LiteralPath (Join-Path $shimDir20 'dotnet-shim.ps1') -Encoding UTF8 -Value @(
        '[CmdletBinding(PositionalBinding = $false)]'
        'param([Parameter(ValueFromRemainingArguments = $true)][string[]]$CommandArgs)'
        '$real = $env:HARNESS_REUSE_REAL_DOTNET'
        "if (`$CommandArgs.Count -gt 0 -and `$CommandArgs[0] -eq 'build') {"
        '    $touch = $env:HARNESS_REUSE_TEST_TOUCH'
        '    $done = $env:HARNESS_REUSE_TEST_DONE'
        '    if ($touch -and $done -and -not (Test-Path -LiteralPath $done)) {'
        '        [System.IO.File]::AppendAllText($touch, "stamp-during-build")'
        '        [System.IO.File]::WriteAllText($done, "done")'
        '    }'
        '}'
        '& $real @CommandArgs'
        'exit $LASTEXITCODE'
    )
    if ($IsWindows) {
        Set-Content -LiteralPath (Join-Path $shimDir20 'dotnet.cmd') -Encoding Ascii -Value @(
            '@echo off'
            'pwsh -NoProfile -File "%~dp0dotnet-shim.ps1" %*'
            'exit /b %ERRORLEVEL%'
        )
    }
    else {
        $unixShim20 = Join-Path $shimDir20 'dotnet'
        Set-Content -LiteralPath $unixShim20 -Encoding UTF8 -Value @(
            '#!/bin/sh'
            'exec pwsh -NoProfile -File "$(dirname "$0")/dotnet-shim.ps1" "$@"'
        )
        & chmod +x $unixShim20
    }
    $doneFile20 = Join-Path (New-TempDir -Prefix 'analyzer-reuse-stamp-done') 'done.txt'
    $oldPath20 = [Environment]::GetEnvironmentVariable('PATH')
    $r20 = Invoke-Gate -Repo $caseRepo20 -Script $roslyn -GateArgs $mixedArgs -EnvVars @{
        PATH                     = "$shimDir20$([System.IO.Path]::PathSeparator)$oldPath20"
        HARNESS_REUSE_REAL_DOTNET = $realDotnet20
        HARNESS_REUSE_TEST_TOUCH = $stampPath20
        HARNESS_REUSE_TEST_DONE  = $doneFile20
    }
    $stampText20 = if (Test-Path -LiteralPath $stampPath20) { Get-Content -LiteralPath $stampPath20 -Raw } else { '' }
    Assert-That 'the shim wrote the stamp during the build' `
        ($stampText20 -like '*stamp-during-build*') `
        "stamp content was: $stampText20; done exists: $(Test-Path -LiteralPath $doneFile20)"
    Assert-That 'the shimmed build ran and finished' `
        ((Get-BuildCount $r20.Output) -eq 1 -and $r20.Exit -eq 1) `
        "exit $($r20.Exit); builds=$(Get-BuildCount $r20.Output)"
    Assert-That 'a stamp change during the build leaves no cache entry' `
        (-not (Test-Path -LiteralPath $cachePath20)) `
        "exit $($r20.Exit); builds=$(Get-BuildCount $r20.Output)"
    }

    if ($selected -contains 21) {
    Write-Host 'Case 21: HARNESS_ANALYZER_REUSE=0 also skips the store'
    $caseRepo21 = New-Fixture
    $files21 = ((& git -C $caseRepo21 ls-files 2>$null) -join "`n")
    Assert-That 'case 21 setup committed the fixture files' `
        ($files21 -match '(?m)^A/Mixed\.cs$') `
        "git ls-files gave: $files21"
    $cachePath21 = Get-CachePath $caseRepo21
    $r21 = Invoke-Gate -Repo $caseRepo21 -Script $roslyn -GateArgs $mixedArgs -EnvVars @{ HARNESS_ANALYZER_REUSE = '0' }
    Assert-Built 'HARNESS_ANALYZER_REUSE=0 with an empty cache' $r21
    Assert-That 'HARNESS_ANALYZER_REUSE=0 stores no entry' `
        (-not (Test-Path -LiteralPath $cachePath21)) `
        'an entry was stored while reuse was disabled'
    }

    if ($selected -contains 22) {
    Write-Host 'Case 22: batched git hash-object with many untracked and ignored files'
    $caseRepo22 = New-Fixture
    $cachePath22 = Get-CachePath $caseRepo22
    Add-Content -LiteralPath (Join-Path $caseRepo22 '.gitignore') -Value 'ignored-batch/'
    $untrackedDir22 = Join-Path $caseRepo22 'untracked-batch'
    $ignoredDir22 = Join-Path $caseRepo22 'ignored-batch'
    New-Item -ItemType Directory -Path $untrackedDir22 -Force | Out-Null
    New-Item -ItemType Directory -Path $ignoredDir22 -Force | Out-Null
    for ($i = 1; $i -le 25; $i++) {
        $tag = '{0:D2}' -f $i
        Set-Content -LiteralPath (Join-Path $untrackedDir22 "u$tag.txt") -Encoding UTF8 -Value "untracked content $tag" -NoNewline
        Set-Content -LiteralPath (Join-Path $ignoredDir22 "i$tag.cs") -Encoding UTF8 -Value "namespace Ignored; public static class I$tag { public static int V => $i; }`n" -NoNewline
    }

    $realGit22 = (Get-Command git -CommandType Application | Select-Object -First 1).Source
    $gitLog22 = Join-Path (New-TempDir -Prefix 'analyzer-reuse-git-log') 'calls.txt'
    $scriptPath22 = Join-Path $caseRepo22 "scripts/$roslyn"
    $prevRepo22 = [Environment]::GetEnvironmentVariable('HARNESS_REPO_ROOT')
    $prevReuse22 = [Environment]::GetEnvironmentVariable('HARNESS_ANALYZER_REUSE')
    $prevRealGit22 = [Environment]::GetEnvironmentVariable('HARNESS_REUSE_REAL_GIT')
    $prevGitLog22 = [Environment]::GetEnvironmentVariable('HARNESS_REUSE_GIT_LOG')
    try {
        [Environment]::SetEnvironmentVariable('HARNESS_REPO_ROOT', $caseRepo22)
        [Environment]::SetEnvironmentVariable('HARNESS_ANALYZER_REUSE', '')
        [Environment]::SetEnvironmentVariable('HARNESS_REUSE_REAL_GIT', $realGit22)
        [Environment]::SetEnvironmentVariable('HARNESS_REUSE_GIT_LOG', $gitLog22)
        $cmd22 = @"
function global:git {
    if (`$args -contains 'hash-object') {
        [System.IO.File]::AppendAllText(`$env:HARNESS_REUSE_GIT_LOG, "hash-object``n")
    }
    if (`$args -contains '--stdin-paths') {
        `$input | & `$env:HARNESS_REUSE_REAL_GIT @args
    }
    else {
        & `$env:HARNESS_REUSE_REAL_GIT @args
    }
}
& '$scriptPath22' -Files 'A/Mixed.cs'
exit `$LASTEXITCODE
"@
        $pwshArgs22 = @('-NoProfile')
        if ($IsWindows) { $pwshArgs22 += @('-WindowStyle', 'Hidden') }
        $pwshArgs22 += @('-Command', $cmd22)
        $r22aOut = & pwsh @pwshArgs22 2>&1 | Out-String
        $r22aExit = $LASTEXITCODE
    }
    finally {
        [Environment]::SetEnvironmentVariable('HARNESS_REPO_ROOT', $prevRepo22)
        [Environment]::SetEnvironmentVariable('HARNESS_ANALYZER_REUSE', $prevReuse22)
        [Environment]::SetEnvironmentVariable('HARNESS_REUSE_REAL_GIT', $prevRealGit22)
        [Environment]::SetEnvironmentVariable('HARNESS_REUSE_GIT_LOG', $prevGitLog22)
    }
    Assert-That 'many untracked/ignored files - priming run built' `
        ((Get-BuildCount $r22aOut) -eq 1) `
        "exit $r22aExit; builds=$(Get-BuildCount $r22aOut); output: $($r22aOut.Trim())"
    Assert-CacheExists 'many untracked/ignored files' $cachePath22
    $hashCalls22 = if (Test-Path -LiteralPath $gitLog22) {
        @(Get-Content -LiteralPath $gitLog22 | Where-Object { $_ -eq 'hash-object' }).Count
    } else { 0 }
    Assert-That 'git hash-object process count does not grow with file count (50 files, <= 4 calls)' `
        ($hashCalls22 -gt 0 -and $hashCalls22 -le 4) `
        "observed $hashCalls22 hash-object calls"

    $r22b = Invoke-Gate -Repo $caseRepo22 -Script $roslyn -GateArgs $mixedArgs
    Assert-That 'many untracked and ignored files reuse on the second run' `
        ((Test-ReuseLine $r22b.Output) -and (Get-BuildCount $r22b.Output) -eq 0) `
        "exit $($r22b.Exit); builds=$(Get-BuildCount $r22b.Output); reuse=$(Test-ReuseLine $r22b.Output)"

    # Changing first, middle, and last untracked files forces a rebuild.
    foreach ($entry in @(
        @{ Label = 'first untracked'; Path = (Join-Path $untrackedDir22 'u01.txt') }
        @{ Label = 'middle untracked'; Path = (Join-Path $untrackedDir22 'u13.txt') }
        @{ Label = 'last untracked'; Path = (Join-Path $untrackedDir22 'u25.txt') }
        @{ Label = 'first ignored'; Path = (Join-Path $ignoredDir22 'i01.cs') }
    )) {
        Add-Content -LiteralPath $entry.Path -Value ' // edited'
        $rEdit22 = Invoke-Gate -Repo $caseRepo22 -Script $roslyn -GateArgs $mixedArgs
        Assert-Built "editing $($entry.Label) file" $rEdit22
    }

    # Exchanging the content of two untracked files forces a rebuild.
    $swapA22 = Join-Path $untrackedDir22 'u02.txt'
    $swapB22 = Join-Path $untrackedDir22 'u03.txt'
    $contentA22 = [System.IO.File]::ReadAllText($swapA22)
    $contentB22 = [System.IO.File]::ReadAllText($swapB22)
    [System.IO.File]::WriteAllText($swapA22, $contentB22)
    [System.IO.File]::WriteAllText($swapB22, $contentA22)
    $rSwap22 = Invoke-Gate -Repo $caseRepo22 -Script $roslyn -GateArgs $mixedArgs
    Assert-Built 'exchanging content of two untracked files' $rSwap22

    # A file that cannot be read gives no reuse.
    $lockedFile22 = Join-Path $untrackedDir22 'u04.txt'
    $lockStream22 = $null
    try {
        if ($IsWindows) {
            $lockStream22 = [System.IO.File]::Open($lockedFile22, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        }
        else {
            & chmod 000 $lockedFile22
        }
        $probeOut22 = & git hash-object $lockedFile22 2>&1 | Out-String
        $probeExit22 = $LASTEXITCODE
        Assert-That 'unreadable file really cannot be read by git hash-object' `
            ($probeExit22 -ne 0) `
            "expected git hash-object to fail, got exit $probeExit22; output: $($probeOut22.Trim())"
        $rLocked22 = Invoke-Gate -Repo $caseRepo22 -Script $roslyn -GateArgs $mixedArgs
        Assert-Built 'unreadable file gives no reuse' $rLocked22
    }
    finally {
        if ($null -ne $lockStream22) {
            $lockStream22.Dispose()
        }
        elseif (-not $IsWindows) {
            & chmod 644 $lockedFile22
        }
    }
    }
}
finally {
    foreach ($d in $tempDirs) {
        Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
if ($failures -gt 0) {
    Write-Host "$failures of $checks checks FAILED." -ForegroundColor Red
    exit 1
}

Write-Host "All $checks checks passed."
exit 0
