#!/usr/bin/env pwsh
# Self-test for Invoke-AnalyzerBuild: the Roslyn and complexity gates rebuild
# only the projects that own the target files, and fall back to the full
# solution build whenever ownership is unknown or the scoped path fails.
#
# Runs the REAL gates against a temp git solution with three projects:
#   A  - holds Shared.cs and the target files
#   B  - references A, and has its own violation file
#   C  - compiles A's Shared.cs through <Compile Include="..\A\Shared.cs" ...>
# Most cases also run the ORIGINAL gates (from a pinned commit) and compare exit
# codes and reported diagnostics.
#
#   pwsh ./packs/dotnet/scripts/Test-ScopedAnalyzerBuild.ps1

# Without -Part it starts the four parts at the same time, each with its own temp
# repositories, and fails if any of them fails.

[CmdletBinding()]
param([ValidateSet('', 'Owners', 'Threshold', 'Includes', 'Edges')][string]$Part = '')

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if (-not $Part) {
    $runs = @(
        foreach ($name in 'Owners', 'Threshold', 'Includes', 'Edges') {
            $info = [System.Diagnostics.ProcessStartInfo]::new('pwsh')
            foreach ($a in '-NoProfile', '-File', $PSCommandPath, '-Part', $name) { $info.ArgumentList.Add($a) }
            $info.RedirectStandardOutput = $true
            $info.RedirectStandardError = $true
            $process = [System.Diagnostics.Process]::Start($info)
            [PSCustomObject]@{
                Name = $name; Process = $process
                Out = $process.StandardOutput.ReadToEndAsync(); Err = $process.StandardError.ReadToEndAsync()
            }
        }
    )
    $failedParts = @()
    foreach ($run in $runs) {
        $run.Process.WaitForExit()
        $text = $run.Out.Result
        Write-Host $text
        if ($run.Err.Result) { Write-Host $run.Err.Result }
        # The summary line is required too: a part that stopped early is a failure.
        if ($run.Process.ExitCode -ne 0 -or $text -notmatch 'All \d+ checks passed\.') { $failedParts += $run.Name }
    }
    if ($failedParts.Count -gt 0) {
        Write-Host "FAILED parts: $($failedParts -join ', ')" -ForegroundColor Red
        exit 1
    }
    Write-Host 'All parts passed.'
    exit 0
}

# Harness-only: this test needs the pack templates and this repository's history,
# so install-gates.ps1 does not copy it to consumer repositories.
$harnessRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
$templateProps = Join-Path $harnessRoot 'packs/dotnet/templates/Directory.Build.props'
$templateEditorConfig = Join-Path $harnessRoot 'packs/dotnet/templates/editorconfig-gates.ini'

# The last main commit whose gates always rebuilt the whole solution. Pinned:
# against a moving ref these cases would compare the gates with themselves.
$referenceCommit = '445ae59'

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

function Get-ReportedDiagnostics {
    param([string]$Output)

    # The analyzer gate's dedup keeps one entry per site+rule, and the surviving
    # Roslyn line carries the project that emitted it ("[...\A.csproj]"). In
    # scoped mode each owner is rebuilt on its own, so the same diagnostic can
    # name A where the original solution-wide build named C (Shared.cs is
    # compiled by both). Strip that attribution suffix, and the level: scoped
    # mode reads findings as warnings where TreatWarningsAsErrors made them
    # errors. The diagnostic itself - path, line, rule, message - must be equal.
    return @(
        $Output -split "`r?`n" |
            Where-Object { $_ -match '\[(WARNING|ERROR)\]\s' -or $_ -match ':\s+error\s+' } |
            ForEach-Object { ($_.Trim() -replace '\s+\[[^\]]+\.csproj\]$', '' -replace '\[(WARNING|ERROR)\]', '[LEVEL]') } |
            Sort-Object -Unique
    )
}

function Invoke-Gate {
    param(
        [string]$GateDir,
        [string]$Repo,
        [string]$Script,
        [string[]]$GateArgs = @()
    )

    $env:HARNESS_REPO_ROOT = $Repo
    $priorReuse = [Environment]::GetEnvironmentVariable('HARNESS_ANALYZER_REUSE')
    [Environment]::SetEnvironmentVariable('HARNESS_ANALYZER_REUSE', '0')
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $out = & pwsh -NoProfile -File (Join-Path $GateDir $Script) @GateArgs 2>&1 | Out-String
        $exit = $LASTEXITCODE
    }
    finally {
        $watch.Stop()
        Remove-Item Env:\HARNESS_REPO_ROOT -ErrorAction SilentlyContinue
        [Environment]::SetEnvironmentVariable('HARNESS_ANALYZER_REUSE', $priorReuse)
    }

    return [PSCustomObject]@{
        Exit    = [int]$exit
        Output  = $out
        Seconds = $watch.Elapsed.TotalSeconds
    }
}

function Assert-SameAsOriginal {
    param([string]$Name, $New, $Original)

    Assert-That "$Name - exit code matches original" `
        ($New.Exit -eq $Original.Exit) `
        "new exit $($New.Exit), original exit $($Original.Exit)"

    $newDiag = @(Get-ReportedDiagnostics $New.Output)
    $oldDiag = @(Get-ReportedDiagnostics $Original.Output)
    Assert-That "$Name - reported diagnostics match original" `
        (($newDiag -join "`n") -eq ($oldDiag -join "`n")) `
        ("new: [" + ($newDiag -join ' | ') + "] original: [" + ($oldDiag -join ' | ') + "]")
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

    Copy-Item -LiteralPath $templateProps -Destination (Join-Path $Repo 'Directory.Build.props') -Force
    $propsText = (Get-Content -LiteralPath (Join-Path $Repo 'Directory.Build.props') -Raw).Replace(
        '<TreatWarningsAsErrors>false</TreatWarningsAsErrors>',
        '<TreatWarningsAsErrors>true</TreatWarningsAsErrors>')
    Set-Content -LiteralPath (Join-Path $Repo 'Directory.Build.props') -Encoding UTF8 -Value $propsText -NoNewline
    Set-Content -LiteralPath (Join-Path $Repo 'CodeMetricsConfig.txt') -Encoding UTF8 -Value "CA1502: 15`n"
    $editorConfig = "root = true`n" + (Get-Content -LiteralPath $templateEditorConfig -Raw)
    Set-Content -LiteralPath (Join-Path $Repo '.editorconfig') -Encoding UTF8 -Value $editorConfig -NoNewline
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
    $repo = New-TempDir -Prefix 'scoped-analyzers'
    [void](Copy-GatesToRepo -Repo $repo)
    Set-GateRepoConfig -Repo $repo

    foreach ($project in 'A', 'B', 'C', 'Outside') {
        New-Item -ItemType Directory -Path (Join-Path $repo $project) -Force | Out-Null
    }

    $csprojTemplate = @(
        '<Project Sdk="Microsoft.NET.Sdk">'
        '  <PropertyGroup>'
        '    <TargetFramework>net8.0</TargetFramework>'
        '  </PropertyGroup>'
    )
    Set-Content -LiteralPath (Join-Path $repo 'A/A.csproj') -Encoding UTF8 -Value (@($csprojTemplate) + '</Project>')
    Set-Content -LiteralPath (Join-Path $repo 'B/B.csproj') -Encoding UTF8 -Value (@($csprojTemplate) + @(
            '  <ItemGroup>'
            '    <ProjectReference Include="..\A\A.csproj" />'
            '  </ItemGroup>'
            '</Project>'
        ))
    Set-Content -LiteralPath (Join-Path $repo 'C/C.csproj') -Encoding UTF8 -Value (@($csprojTemplate) + @(
            '  <ItemGroup>'
            '    <Compile Include="..\A\Shared.cs" Link="Shared.cs" />'
            '  </ItemGroup>'
            '</Project>'
        ))
    Set-Content -LiteralPath (Join-Path $repo 'Outside/Outside.csproj') -Encoding UTF8 -Value (@($csprojTemplate) + '</Project>')

    Set-Content -LiteralPath (Join-Path $repo 'A/Shared.cs') -Encoding UTF8 -Value @(
        'namespace A;'
        ''
        'public static class Shared'
        '{'
        '    public static int Value => 1;'
        '}'
    )
    Set-Content -LiteralPath (Join-Path $repo 'A/Violation.cs') -Encoding UTF8 -Value @(
        'namespace A;'
        ''
        'public static class Violation'
        '{'
        '    public static int Value => 1;'
        '}'
    )
    Set-Content -LiteralPath (Join-Path $repo 'A/Clean.cs') -Encoding UTF8 -Value @(
        'namespace A;'
        ''
        'public static class Clean'
        '{'
        '    public static int Add(int a, int b) => a + b;'
        '}'
    )
    Set-Content -LiteralPath (Join-Path $repo 'A/Complex.cs') -Encoding UTF8 -Value @(
        'namespace A;'
        ''
        'public static class Complex'
        '{'
        '    public static int Route(int n)'
        '    {'
        '        if (n == 1) { return 1; }'
        '        if (n == 2) { return 2; }'
        '        if (n == 3) { return 3; }'
        '        if (n == 4) { return 4; }'
        '        if (n == 5) { return 5; }'
        '        if (n == 6) { return 6; }'
        '        return 0;'
        '    }'
        '}'
    )
    $complex10 = @(
        'namespace A;'
        ''
        'public static class ComplexTen'
        '{'
        '    public static int Route(int n)'
        '    {'
    )
    for ($i = 1; $i -le 9; $i++) {
        $complex10 += "        if (n == $i) { return $i; }"
    }
    $complex10 += @('        return 0;', '    }', '}')
    Set-Content -LiteralPath (Join-Path $repo 'A/Complex10.cs') -Encoding UTF8 -Value $complex10

    Set-Content -LiteralPath (Join-Path $repo 'B/BViolation.cs') -Encoding UTF8 -Value @(
        'namespace B;'
        ''
        'public static class BViolation'
        '{'
        '    public static int Value => 1;'
        '}'
    )
    Set-Content -LiteralPath (Join-Path $repo 'B/Broken.cs') -Encoding UTF8 -Value @(
        'namespace B;'
        ''
        'public static class Broken'
        '{'
        '    public static int Value => 1;'
        '}'
    )
    Set-Content -LiteralPath (Join-Path $repo 'Outside/Loose.cs') -Encoding UTF8 -Value @(
        'namespace Outside;'
        ''
        'public static class Loose'
        '{'
        '    public static int Value => 1;'
        '}'
    )

    $guids = @{
        A = '{11111111-1111-1111-1111-111111111111}'
        B = '{22222222-2222-2222-2222-222222222222}'
        C = '{33333333-3333-3333-3333-333333333333}'
    }
    $sln = @(
        'Microsoft Visual Studio Solution File, Format Version 12.00'
        '# Visual Studio Version 17'
        'VisualStudioVersion = 17.0.31903.59'
        'MinimumVisualStudioVersion = 10.0.40219.1'
    )
    foreach ($p in 'A', 'B', 'C') {
        $sln += "Project(`"{FAE04EC0-301F-11D3-BF4B-00C04F79EFBC}`") = `"$p`", `"$p/$p.csproj`", `"$($guids[$p])`""
        $sln += 'EndProject'
    }
    $sln += 'Global'
    $sln += ' GlobalSection(SolutionConfigurationPlatforms) = preSolution'
    $sln += '  Debug|Any CPU = Debug|Any CPU'
    $sln += ' EndGlobalSection'
    $sln += ' GlobalSection(ProjectConfigurationPlatforms) = postSolution'
    foreach ($p in 'A', 'B', 'C') {
        $sln += "  $($guids[$p]).Debug|Any CPU.ActiveCfg = Debug|Any CPU"
        $sln += "  $($guids[$p]).Debug|Any CPU.Build.0 = Debug|Any CPU"
    }
    $sln += ' EndGlobalSection'
    $sln += 'EndGlobal'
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

function New-OriginalGates {
    $dir = New-TempDir -Prefix 'original-gates'
    foreach ($name in '_gate-common.ps1', '_harness-config.ps1', 'run-roslyn-analyzers.ps1', 'run-cyclomatic-complexity.ps1') {
        $content = & git -C $harnessRoot show "${referenceCommit}:packs/dotnet/scripts/$name" 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "Could not read ${referenceCommit}:packs/dotnet/scripts/$name (a shallow clone does not have it) - $content"
        }
        Set-Content -LiteralPath (Join-Path $dir $name) -Encoding UTF8 -Value ($content -join "`n")
    }
    return $dir
}

function New-MiniFixture {
    param(
        [string]$Prefix,
        [hashtable]$Sources,
        [hashtable]$Projects,
        [string[]]$SolutionProjects
    )

    $repo = New-TempDir -Prefix $Prefix
    [void](Copy-GatesToRepo -Repo $repo)
    Set-GateRepoConfig -Repo $repo

    foreach ($key in $Sources.Keys) {
        $full = Join-Path $repo $key
        New-Item -ItemType Directory -Path (Split-Path $full -Parent) -Force | Out-Null
        Set-Content -LiteralPath $full -Encoding UTF8 -Value $Sources[$key]
    }
    foreach ($key in $Projects.Keys) {
        $full = Join-Path $repo $key
        New-Item -ItemType Directory -Path (Split-Path $full -Parent) -Force | Out-Null
        Set-Content -LiteralPath $full -Encoding UTF8 -Value $Projects[$key]
    }

    $sln = @(
        'Microsoft Visual Studio Solution File, Format Version 12.00'
        '# Visual Studio Version 17'
        'VisualStudioVersion = 17.0.31903.59'
        'MinimumVisualStudioVersion = 10.0.40219.1'
    )
    $guids = @()
    foreach ($p in $SolutionProjects) {
        $name = [System.IO.Path]::GetFileNameWithoutExtension($p)
        $rel = $p.Replace('\', '/')
        $guid = '{' + [guid]::NewGuid().ToString().ToUpperInvariant() + '}'
        $guids += $guid
        $sln += "Project(`"{FAE04EC0-301F-11D3-BF4B-00C04F79EFBC}`") = `"$name`", `"$rel`", `"$guid`""
        $sln += 'EndProject'
    }
    $sln += 'Global'
    $sln += ' GlobalSection(SolutionConfigurationPlatforms) = preSolution'
    $sln += '  Debug|Any CPU = Debug|Any CPU'
    $sln += ' EndGlobalSection'
    $sln += ' GlobalSection(ProjectConfigurationPlatforms) = postSolution'
    foreach ($guid in $guids) {
        $sln += "  $guid.Debug|Any CPU.ActiveCfg = Debug|Any CPU"
        $sln += "  $guid.Debug|Any CPU.Build.0 = Debug|Any CPU"
    }
    $sln += ' EndGlobalSection'
    $sln += 'EndGlobal'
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

function New-SdkProjectLines {
    param([string[]]$Extra = @())
    return @(
        '<Project Sdk="Microsoft.NET.Sdk">'
        '  <PropertyGroup>'
        '    <TargetFramework>net8.0</TargetFramework>'
        '  </PropertyGroup>'
    ) + $Extra + @('</Project>')
}

function New-ViolationSource {
    param([string]$Namespace, [string]$ClassName)
    return @(
        "namespace $Namespace;"
        ''
        "public sealed class $ClassName"
        '{'
        '    public int UnusedMethod() => 1;'
        '}'
    )
}

function New-ComplexSource {
    param([string]$Namespace, [string]$ClassName)
    $lines = @(
        "namespace $Namespace;"
        ''
        "public static class $ClassName"
        '{'
        '    public static int Route(int n)'
        '    {'
    )
    for ($i = 1; $i -le 9; $i++) {
        $lines += "        if (n == $i) { return $i; }"
    }
    $lines += @('        return 0;', '    }', '}')
    return $lines
}

Write-Host ''
Write-Host "Scoped analyzer build: $Part"
Write-Host ''


try {
    if ($Part -in 'Owners', 'Threshold') {
        $repo = New-Fixture
        $newGates = Join-Path $repo 'scripts'
        $configPath = Join-Path $repo 'CodeMetricsConfig.txt'
    }
    $oldGates = New-OriginalGates

    $roslyn = 'run-roslyn-analyzers.ps1'
    $complexity = 'run-cyclomatic-complexity.ps1'

    if ($Part -eq 'Owners') {
        # ── 1. CA violation in A is reported twice in a row ─────────────────────
        Write-Host 'Case 1: CA violation in a target file of A, twice in a row'
        Set-Content -LiteralPath (Join-Path $repo 'A/Violation.cs') -Encoding UTF8 `
            -Value (New-ViolationSource -Namespace 'A' -ClassName 'Violation')
        $args1 = @('-Files', 'A/Violation.cs')
        $r1 = Invoke-Gate -GateDir $newGates -Repo $repo -Script $roslyn -GateArgs $args1
        $r1Second = Invoke-Gate -GateDir $newGates -Repo $repo -Script $roslyn -GateArgs $args1
        $o1 = Invoke-Gate -GateDir $oldGates -Repo $repo -Script $roslyn -GateArgs $args1

        Assert-That 'first run exits 1 with CA1822 in A/Violation.cs' `
            ($r1.Exit -eq 1 -and $r1.Output -match 'CA1822' -and $r1.Output -match 'A/Violation\.cs') `
            "exit $($r1.Exit)"
        Assert-That 'second run still exits 1 after nothing changed' `
            ($r1Second.Exit -eq 1 -and $r1Second.Output -match 'CA1822' -and $r1Second.Output -match 'A/Violation\.cs') `
            "exit $($r1Second.Exit) - a no-op rebuild must still recompile the owner"
        Assert-That 'case 1 runs in scoped mode' `
            ($r1.Output -match 'mode=scoped' -and $r1Second.Output -match 'mode=scoped')
        Assert-SameAsOriginal 'case 1' $r1 $o1
        Assert-SameAsOriginal 'case 1 second run' $r1Second $o1
        Set-Content -LiteralPath (Join-Path $repo 'A/Violation.cs') -Encoding UTF8 -Value @(
            'namespace A;', '', 'public static class Violation', '{', '    public static int Value => 1;', '}'
        )

        # ── 2. Shared.cs is owned by A and C ────────────────────────────────────
        Write-Host 'Case 2: violation in Shared.cs, owners are A and C'
        Set-Content -LiteralPath (Join-Path $repo 'A/Shared.cs') -Encoding UTF8 -Value @(
            'namespace A;', '', 'public sealed class Shared', '{',
            '    public int UnusedShared() => 1;', '',
            '    public static int Value => 1;', '}'
        )
        $args2 = @('-Files', 'Shared.cs')
        $r2 = Invoke-Gate -GateDir $newGates -Repo $repo -Script $roslyn -GateArgs $args2
        $o2 = Invoke-Gate -GateDir $oldGates -Repo $repo -Script $roslyn -GateArgs $args2

        Assert-That 'Shared.cs violation exits 1 with CA1822' `
            ($r2.Exit -eq 1 -and $r2.Output -match 'CA1822' -and $r2.Output -match 'Shared\.cs') `
            "exit $($r2.Exit)"
        Assert-That 'Shared.cs mode line names both A and C as rebuilt' `
            ($r2.Output -match 'mode=scoped' -and $r2.Output -match 'A/A\.csproj' -and $r2.Output -match 'C/C\.csproj') `
            'expected mode=scoped rebuilt projects A/A.csproj and C/C.csproj'
        Assert-SameAsOriginal 'case 2' $r2 $o2
        Set-Content -LiteralPath (Join-Path $repo 'A/Shared.cs') -Encoding UTF8 -Value @(
            'namespace A;', '', 'public static class Shared', '{', '    public static int Value => 1;', '}'
        )

        # ── 3. Violation in B only, target in A -> passes ──────────────────────
        Write-Host 'Case 3: violation in B only, target in A passes'
        Set-Content -LiteralPath (Join-Path $repo 'B/BViolation.cs') -Encoding UTF8 `
            -Value (New-ViolationSource -Namespace 'B' -ClassName 'BViolation')
        $args3 = @('-Files', 'A/Clean.cs')
        $r3 = Invoke-Gate -GateDir $newGates -Repo $repo -Script $roslyn -GateArgs $args3
        $o3 = Invoke-Gate -GateDir $oldGates -Repo $repo -Script $roslyn -GateArgs $args3

        Assert-That 'target in A passes despite B violation' ($r3.Exit -eq 0) "exit $($r3.Exit)"
        Assert-That 'case 3 rebuilds only A' `
            ($r3.Output -match 'mode=scoped' -and $r3.Output -match 'A/A\.csproj' -and $r3.Output -notmatch 'B/B\.csproj') `
            'expected scoped rebuild of A only, not B'
        Assert-SameAsOriginal 'case 3' $r3 $o3
        Set-Content -LiteralPath (Join-Path $repo 'B/BViolation.cs') -Encoding UTF8 -Value @(
            'namespace B;', '', 'public static class BViolation', '{', '    public static int Value => 1;', '}'
        )

        # ── 4. Compile error in B while target is in A ─────────────────────────
        Write-Host 'Case 4: compile error in B while target is in A'
        $brokenPath = Join-Path $repo 'B/Broken.cs'
        Set-Content -LiteralPath $brokenPath -Encoding UTF8 -Value @(
            'namespace B;'
            ''
            'public static class Broken'
            '{'
            '    public static int Value => ;'
            '}'
        )
        $args4 = @('-Files', 'A/Clean.cs')
        $r4 = Invoke-Gate -GateDir $newGates -Repo $repo -Script $roslyn -GateArgs $args4
        $o4 = Invoke-Gate -GateDir $oldGates -Repo $repo -Script $roslyn -GateArgs $args4

        Assert-That 'compile error in B exits 1 and is shown' `
            ($r4.Exit -eq 1 -and $r4.Output -match 'Broken\.cs' -and $r4.Output -match ':\s+error\s+') `
            "exit $($r4.Exit); $((($r4.Output -split "`r?`n") | Select-Object -Last 8) -join ' / ')"
        Assert-That 'case 4 falls back to full mode' ($r4.Output -match 'mode=full')
        Assert-SameAsOriginal 'case 4' $r4 $o4
        Set-Content -LiteralPath $brokenPath -Encoding UTF8 -Value @(
            'namespace B;'
            ''
            'public static class Broken'
            '{'
            '    public static int Value => 1;'
            '}'
        )

        # ── 6. Target outside the solution -> Mode full ──────────────────────────
        Write-Host 'Case 6: target outside the solution uses full mode'
        $args6 = @('-Files', 'Outside/Loose.cs')
        $r6 = Invoke-Gate -GateDir $newGates -Repo $repo -Script $roslyn -GateArgs $args6
        $o6 = Invoke-Gate -GateDir $oldGates -Repo $repo -Script $roslyn -GateArgs $args6

        Assert-That 'target outside the solution exits 0' ($r6.Exit -eq 0) "exit $($r6.Exit)"
        Assert-That 'target outside the solution reports mode=full' `
            ($r6.Output -match 'mode=full') `
            'expected the gate to fall back to the full solution build'
        Assert-SameAsOriginal 'case 6' $r6 $o6

        # ── 16. git ls-files failure for import scan -> full ─────────────────────
        Write-Host 'Case 16: failed git ls-files falls back to full'
        $shimDir = New-TempDir -Prefix 'fake-git'
        if ($IsWindows) {
            Set-Content -LiteralPath (Join-Path $shimDir 'git.cmd') -Encoding Ascii -Value @(
                '@echo off',
                'echo fake git failure 1>&2',
                'exit /b 128'
            )
        }
        else {
            $fakeGit = Join-Path $shimDir 'git'
            Set-Content -LiteralPath $fakeGit -Encoding UTF8 -Value @(
                '#!/bin/sh',
                'echo "fake git failure" >&2',
                'exit 128'
            )
            & chmod +x $fakeGit
        }
        $oldPath = $env:PATH
        try {
            $env:PATH = $shimDir + [System.IO.Path]::PathSeparator + $oldPath
            $r16 = Invoke-Gate -GateDir (Join-Path $repo 'scripts') -Repo $repo -Script $roslyn -GateArgs @('-Files', 'A/Clean.cs')
        }
        finally {
            $env:PATH = $oldPath
        }
        Assert-That 'failed git ls-files chooses full mode with reason' `
            ($r16.Output -match 'mode=full \(git ls-files') `
            ($r16.Output -split "`n" | Where-Object { $_ -match 'Analyzer build: mode=' } | Select-Object -First 1)
    }

    if ($Part -eq 'Threshold') {
        # ── 5. Complexity threshold swap restores CodeMetricsConfig.txt ──────────
        Write-Host 'Case 5: complexity gate with lower -Threshold'
        $beforeBytes = [System.IO.File]::ReadAllBytes($configPath)
        $beforeWrite5 = [System.IO.File]::GetLastWriteTimeUtc($configPath)
        $args5 = @('-Files', 'A/Complex.cs', '-Threshold', '3')
        $r5 = Invoke-Gate -GateDir $newGates -Repo $repo -Script $complexity -GateArgs $args5
        $afterBytes = [System.IO.File]::ReadAllBytes($configPath)
        $afterWrite5 = [System.IO.File]::GetLastWriteTimeUtc($configPath)
        $o5 = Invoke-Gate -GateDir $oldGates -Repo $repo -Script $complexity -GateArgs $args5

        Assert-That 'lower threshold finds Route and exits 1' `
            ($r5.Exit -eq 1 -and $r5.Output -match 'Route' -and $r5.Output -match 'complexity') `
            "exit $($r5.Exit)"
        Assert-That 'CodeMetricsConfig.txt is byte-identical after the run' `
            ([System.Linq.Enumerable]::SequenceEqual($beforeBytes, $afterBytes)) `
            'the swapped threshold file was not restored byte for byte'
        Assert-That 'CodeMetricsConfig.txt keeps its write time' `
            ($beforeWrite5 -eq $afterWrite5) `
            'a new timestamp makes the next incremental build recompile every project'
        Assert-That 'complexity case runs scoped' ($r5.Output -match 'mode=scoped')
        Assert-SameAsOriginal 'case 5' $r5 $o5

        # ── 7. TreatWarningsAsErrors: -Threshold 6 with complexity 10 ───────────
        Write-Host 'Case 7: -Threshold 6 with complexity 10 in the target'
        $beforeBytes7 = [System.IO.File]::ReadAllBytes($configPath)
        $args7 = @('-Files', 'A/Complex10.cs', '-Threshold', '6')
        $r7 = Invoke-Gate -GateDir $newGates -Repo $repo -Script $complexity -GateArgs $args7
        $afterBytes7 = [System.IO.File]::ReadAllBytes($configPath)
        $o7 = Invoke-Gate -GateDir $oldGates -Repo $repo -Script $complexity -GateArgs $args7

        Assert-That 'complexity 10 with -Threshold 6 exits 1 in scoped mode' `
            ($r7.Exit -eq 1 -and $r7.Output -match 'Complex10\.cs' -and $r7.Output -match 'complexity 10 \(max 6\)' -and $r7.Output -match 'mode=scoped') `
            "exit $($r7.Exit)"
        Assert-That 'case 7 leaves CodeMetricsConfig.txt byte-identical' `
            ([System.Linq.Enumerable]::SequenceEqual($beforeBytes7, $afterBytes7))
        Assert-SameAsOriginal 'case 7' $r7 $o7

        # ── 8. TreatWarningsAsErrors: -Threshold 20 with complexity 17 passes ───
        Write-Host 'Case 8: -Threshold 20 with complexity 17 must pass'
        $complex17 = @(
            'namespace A;'
            ''
            'public static class ComplexSeventeen'
            '{'
            '    public static int Route(int n)'
            '    {'
        )
        for ($i = 1; $i -le 16; $i++) {
            $complex17 += "        if (n == $i) { return $i; }"
        }
        $complex17 += @('        return 0;', '    }', '}')
        Set-Content -LiteralPath (Join-Path $repo 'A/Complex17.cs') -Encoding UTF8 -Value $complex17
        $beforeBytes8 = [System.IO.File]::ReadAllBytes($configPath)
        $args8 = @('-Files', 'A/Complex17.cs', '-Threshold', '20')
        $r8 = Invoke-Gate -GateDir $newGates -Repo $repo -Script $complexity -GateArgs $args8
        $afterBytes8 = [System.IO.File]::ReadAllBytes($configPath)
        $o8 = Invoke-Gate -GateDir $oldGates -Repo $repo -Script $complexity -GateArgs $args8

        Assert-That 'complexity 17 with -Threshold 20 passes in scoped mode' `
            ($r8.Exit -eq 0 -and $r8.Output -match 'mode=scoped' -and $r8.Output -notmatch 'complexity 17') `
            "exit $($r8.Exit)"
        Assert-That 'case 8 leaves CodeMetricsConfig.txt byte-identical' `
            ([System.Linq.Enumerable]::SequenceEqual($beforeBytes8, $afterBytes8))
        Assert-SameAsOriginal 'case 8' $r8 $o8
        Remove-Item -LiteralPath (Join-Path $repo 'A/Complex17.cs') -Force

        # ── 17. A stricter threshold must not hide the target ────────────────────
        # A is over the threshold and is not a target. With warnings as errors the
        # reference gate fails A, never compiles B, and passes B's file unread.
        Write-Host 'Case 17: non-target A over the threshold does not hide target B'
        $repo17 = New-MiniFixture -Prefix 'scoped-hidden' `
            -Sources @{
                'A/ComplexA.cs' = (New-ComplexSource -Namespace 'A' -ClassName 'ComplexA')
                'B/ComplexB.cs' = (New-ComplexSource -Namespace 'B' -ClassName 'ComplexB')
            } `
            -Projects @{
                'A/A.csproj' = (New-SdkProjectLines)
                'B/B.csproj' = (New-SdkProjectLines -Extra @(
                    '  <ItemGroup>',
                    '    <ProjectReference Include="..\A\A.csproj" />',
                    '  </ItemGroup>'
                ))
            } `
            -SolutionProjects @('A/A.csproj', 'B/B.csproj')
        $gates17 = Join-Path $repo17 'scripts'
        $args17 = @('-Files', 'B/ComplexB.cs', '-Threshold', '6')
        $o17 = Invoke-Gate -GateDir $oldGates -Repo $repo17 -Script $complexity -GateArgs $args17
        $r17 = Invoke-Gate -GateDir $gates17 -Repo $repo17 -Script $complexity -GateArgs $args17
        $r17All = Invoke-Gate -GateDir $gates17 -Repo $repo17 -Script $complexity -GateArgs @('-All', '-Threshold', '6')
        Assert-That 'reference gate passes B without compiling it (the defect this fixes)' `
            ($o17.Exit -eq 0 -and $o17.Output -notmatch 'complexity 10') "exit $($o17.Exit)"
        Assert-That 'scoped gate reports target B and exits 1' `
            ($r17.Exit -eq 1 -and $r17.Output -match 'B/ComplexB\.cs' -and $r17.Output -match 'mode=scoped') "exit $($r17.Exit)"
        Assert-That 'full mode reports both A and B' `
            ($r17All.Exit -eq 1 -and $r17All.Output -match 'A/ComplexA\.cs' -and $r17All.Output -match 'B/ComplexB\.cs' -and $r17All.Output -match 'mode=full') `
            "exit $($r17All.Exit)"

        # ── 18. The gate leaves dependents up to date ────────────────────────────
        Write-Host 'Case 18: a gate run on A does not make the next build recompile B'
        & dotnet build (Join-Path $repo17 'Test.sln') 2>&1 | Out-Null
        $dllB = Join-Path $repo17 'B/obj/Debug/net8.0/B.dll'
        $beforeB = [System.IO.File]::GetLastWriteTimeUtc($dllB)
        [void](Invoke-Gate -GateDir $gates17 -Repo $repo17 -Script $complexity -GateArgs @('-Files', 'A/ComplexA.cs', '-Threshold', '6'))
        & dotnet build (Join-Path $repo17 'Test.sln') 2>&1 | Out-Null
        Assert-That 'B.dll is not recompiled' `
            ((Test-Path -LiteralPath $dllB) -and $beforeB -eq [System.IO.File]::GetLastWriteTimeUtc($dllB))
    }

    if ($Part -eq 'Includes') {
        # ── 10. CS error in the target falls back to full and exits 1 ────────────
        Write-Host 'Case 10: CS error in the target'
        $repo10 = New-MiniFixture -Prefix 'scoped-cs-target' `
            -Sources @{
                'B/Broken.cs' = @('namespace B;', '', 'public static class Broken', '{', '    public static int Value => ;', '}')
            } `
            -Projects @{ 'B/B.csproj' = (New-SdkProjectLines) } `
            -SolutionProjects @('B/B.csproj')
        $args10 = @('-Files', 'B/Broken.cs')
        $r10 = Invoke-Gate -GateDir (Join-Path $repo10 'scripts') -Repo $repo10 -Script $roslyn -GateArgs $args10
        $o10 = Invoke-Gate -GateDir $oldGates -Repo $repo10 -Script $roslyn -GateArgs $args10
        Assert-That 'CS error in target exits 1 and uses full mode' `
            ($r10.Exit -eq 1 -and $r10.Output -match 'B/Broken\.cs' -and $r10.Output -match ':\s+error\s+' -and $r10.Output -match 'mode=full \(') `
            "exit $($r10.Exit)"
        Assert-SameAsOriginal 'case 10' $r10 $o10

        # ── 11. Compile Include attribute after Condition, across lines ──────────
        Write-Host 'Case 11: Compile Include with attributes before it and across lines'
        $repo11 = New-MiniFixture -Prefix 'scoped-own1' `
            -Sources @{
                'A/Conditional.cs' = (New-ComplexSource -Namespace 'A' -ClassName 'Conditional')
            } `
            -Projects @{
                'A/A.csproj' = (New-SdkProjectLines -Extra @(
                    '  <ItemGroup>',
                    '    <Compile Remove="Conditional.cs" />',
                    '  </ItemGroup>'
                ))
                'C/C.csproj' = (New-SdkProjectLines -Extra @(
                    '  <ItemGroup>',
                    '    <Compile',
                    '      Condition="''$(Configuration)'' == ''Debug''"',
                    '      Include="..\A\Conditional.cs"',
                    '      Link="Conditional.cs" />',
                    '  </ItemGroup>'
                ))
            } `
            -SolutionProjects @('A/A.csproj', 'C/C.csproj')
        $args11 = @('-Files', 'A/Conditional.cs', '-Threshold', '6')
        $r11 = Invoke-Gate -GateDir (Join-Path $repo11 'scripts') -Repo $repo11 -Script $complexity -GateArgs $args11
        $o11 = Invoke-Gate -GateDir $oldGates -Repo $repo11 -Script $complexity -GateArgs $args11
        Assert-That 'multiline Compile Include reports violation and rebuilds A and C' `
            ($r11.Exit -eq 1 -and $r11.Output -match 'Conditional\.cs' -and $r11.Output -match 'complexity 10 \(max 6\)' -and $r11.Output -match 'mode=scoped' -and $r11.Output -match 'A/A\.csproj' -and $r11.Output -match 'C/C\.csproj') `
            "exit $($r11.Exit)"
        Assert-SameAsOriginal 'case 11' $r11 $o11

        # ── 12. Semicolon-separated Compile Include list ─────────────────────────
        Write-Host 'Case 12: semicolon Compile Include list checks the first part too'
        $repo12 = New-MiniFixture -Prefix 'scoped-own2' `
            -Sources @{
                'A/SemicolonOne.cs' = (New-ComplexSource -Namespace 'A' -ClassName 'SemicolonOne')
                'A/SemicolonTwo.cs' = @('namespace A;', '', 'public static class SemicolonTwo { public static int Value => 1; }')
            } `
            -Projects @{
                'A/A.csproj' = (New-SdkProjectLines -Extra @(
                    '  <ItemGroup>',
                    '    <Compile Remove="SemicolonOne.cs" />',
                    '  </ItemGroup>'
                ))
                'C/C.csproj' = (New-SdkProjectLines -Extra @(
                    '  <ItemGroup>',
                    '    <Compile Include="..\A\SemicolonOne.cs;..\A\SemicolonTwo.cs" />',
                    '  </ItemGroup>'
                ))
            } `
            -SolutionProjects @('A/A.csproj', 'C/C.csproj')
        $args12 = @('-Files', 'A/SemicolonOne.cs', '-Threshold', '6')
        $r12 = Invoke-Gate -GateDir (Join-Path $repo12 'scripts') -Repo $repo12 -Script $complexity -GateArgs $args12
        $o12 = Invoke-Gate -GateDir $oldGates -Repo $repo12 -Script $complexity -GateArgs $args12
        Assert-That 'first part of a semicolon Include list reports violation from C' `
            ($r12.Exit -eq 1 -and $r12.Output -match 'SemicolonOne\.cs' -and $r12.Output -match 'complexity 10 \(max 6\)' -and $r12.Output -match 'mode=scoped' -and $r12.Output -match 'C/C\.csproj') `
            "exit $($r12.Exit)"
        Assert-SameAsOriginal 'case 12' $r12 $o12

        # ── 13. Unresolvable Compile Include (property, item, rooted) -> full ────
        $unresolvableForms = @(
            @{ Name = 'property reference'; Kind = 'property'; Leaf = 'Property.cs'; Class = 'UnresolvedProperty' },
            @{ Name = 'item reference'; Kind = 'item'; Leaf = 'Item.cs'; Class = 'UnresolvedItem' },
            @{ Name = 'rooted path'; Kind = 'rooted'; Leaf = 'Rooted.cs'; Class = 'UnresolvedRooted' }
        )
        foreach ($form in $unresolvableForms) {
            Write-Host "Case 13 ($($form.Name)): unresolvable Compile Include forces full mode"
            $sourceKey = "A/$($form.Leaf)"
            $projects13 = @{
                'A/A.csproj' = (New-SdkProjectLines -Extra @(
                    '  <ItemGroup>',
                    "    <Compile Remove=`"$($form.Leaf)`" />",
                    '  </ItemGroup>'
                ))
                'C/C.csproj' = (New-SdkProjectLines)
            }
            $repo13 = New-MiniFixture -Prefix "scoped-own3-$($form.Kind)" `
                -Sources @{ $sourceKey = (New-ComplexSource -Namespace 'A' -ClassName $form.Class) } `
                -Projects $projects13 `
                -SolutionProjects @('A/A.csproj', 'C/C.csproj')
            if ($form.Kind -eq 'property') {
                $extra13 = @(
                    '  <PropertyGroup>',
                    '    <ExtraDir>..\A</ExtraDir>',
                    '  </PropertyGroup>',
                    '  <ItemGroup>',
                    '    <Compile Include="$(ExtraDir)\Property.cs" Link="Property.cs" />',
                    '  </ItemGroup>'
                )
            }
            elseif ($form.Kind -eq 'item') {
                $extra13 = @(
                    '  <ItemGroup>',
                    '    <SpecialItem Include="..\A\Item.cs" />',
                    '    <Compile Include="@(SpecialItem)" Link="Item.cs" />',
                    '  </ItemGroup>'
                )
            }
            else {
                $rootedPath = (Join-Path $repo13 "A/$($form.Leaf)").Replace('\', '/')
                $extra13 = @(
                    '  <ItemGroup>',
                    "    <Compile Include=`"$rootedPath`" Link=`"Rooted.cs`" />",
                    '  </ItemGroup>'
                )
            }
            Set-Content -LiteralPath (Join-Path $repo13 'C/C.csproj') -Encoding UTF8 -Value (New-SdkProjectLines -Extra $extra13)
            $args13 = @('-Files', $sourceKey, '-Threshold', '6')
            $r13 = Invoke-Gate -GateDir (Join-Path $repo13 'scripts') -Repo $repo13 -Script $complexity -GateArgs $args13
            $o13 = Invoke-Gate -GateDir $oldGates -Repo $repo13 -Script $complexity -GateArgs $args13
            Assert-That "$($form.Name) Include falls back to full mode and reports violation" `
                ($r13.Exit -eq 1 -and $r13.Output -match "$([regex]::Escape($form.Leaf))" -and $r13.Output -match 'complexity 10 \(max 6\)' -and $r13.Output -match 'mode=full \(') `
                "exit $($r13.Exit)"
            Assert-SameAsOriginal "case 13 $($form.Name)" $r13 $o13
        }
    }

    if ($Part -eq 'Edges') {
        # ── 9. Non-target A finding while target B has its own finding ───────────
        Write-Host 'Case 9: finding in non-target A while target in B has its own finding'
        $repo9 = New-MiniFixture -Prefix 'scoped-analyzer9' `
            -Sources @{
                'A/Clean.cs' = @('namespace A;', '', 'public static class CleanA { public static int Value => 1; }')
                'B/Clean.cs' = @('namespace B;', '', 'public static class CleanB { public static int Value => 1; }')
            } `
            -Projects @{
                'A/A.csproj' = (New-SdkProjectLines)
                'B/B.csproj' = (New-SdkProjectLines -Extra @(
                    '  <ItemGroup>',
                    '    <ProjectReference Include="..\A\A.csproj" />',
                    '  </ItemGroup>'
                ))
            } `
            -SolutionProjects @('A/A.csproj', 'B/B.csproj')
        Push-Location $repo9
        try {
            & dotnet build 'Test.sln' 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'baseline build of case 9 fixture failed' }
        }
        finally { Pop-Location }
        Set-Content -LiteralPath (Join-Path $repo9 'A/ViolationA.cs') -Encoding UTF8 `
            -Value (New-ViolationSource -Namespace 'A' -ClassName 'ViolationA')
        Set-Content -LiteralPath (Join-Path $repo9 'B/ViolationB.cs') -Encoding UTF8 `
            -Value (New-ViolationSource -Namespace 'B' -ClassName 'ViolationB')
        $args9 = @('-Files', 'B/ViolationB.cs')
        $r9 = Invoke-Gate -GateDir (Join-Path $repo9 'scripts') -Repo $repo9 -Script $roslyn -GateArgs $args9
        $o9 = Invoke-Gate -GateDir $oldGates -Repo $repo9 -Script $roslyn -GateArgs $args9

        $originalMissedB = ($o9.Exit -eq 0 -and @(Get-ReportedDiagnostics $o9.Output).Count -eq 0)
        Assert-That 'scoped gate reports B target finding even when original misses it' `
            ($r9.Exit -eq 1 -and $r9.Output -match 'B/ViolationB\.cs' -and $r9.Output -match 'CA1822' -and $r9.Output -match 'mode=scoped') `
            "exit $($r9.Exit)"
        Assert-That 'original misses B because failed A stops B from building (intended difference)' `
            $originalMissedB `
            "original exit $($o9.Exit); output tail: $((($o9.Output -split "`r?`n") | Select-Object -Last 4) -join ' / ')"

        # ── 14. Nested project folders: both inner and outer solution projects ───
        Write-Host 'Case 14: target inside a nested project folder rebuilds inner and outer'
        $repo14 = New-MiniFixture -Prefix 'scoped-own4' `
            -Sources @{
                'Outer/Inner/NestedViolation.cs' = (New-ComplexSource -Namespace 'Outer.Inner' -ClassName 'NestedViolation')
            } `
            -Projects @{
                'Outer/Outer.csproj' = (New-SdkProjectLines -Extra @(
                    '  <ItemGroup>',
                    '    <Compile Remove="Inner\obj\**\*.cs" />',
                    '    <Compile Remove="Inner\bin\**\*.cs" />',
                    '  </ItemGroup>'
                ))
                'Outer/Inner/Inner.csproj' = (New-SdkProjectLines -Extra @(
                    '  <ItemGroup>',
                    '    <Compile Remove="NestedViolation.cs" />',
                    '  </ItemGroup>'
                ))
            } `
            -SolutionProjects @('Outer/Outer.csproj', 'Outer/Inner/Inner.csproj')
        $args14 = @('-Files', 'Outer/Inner/NestedViolation.cs', '-Threshold', '6')
        $r14 = Invoke-Gate -GateDir (Join-Path $repo14 'scripts') -Repo $repo14 -Script $complexity -GateArgs $args14
        $o14 = Invoke-Gate -GateDir $oldGates -Repo $repo14 -Script $complexity -GateArgs $args14
        Assert-That 'nested project target is reported and both Inner and Outer are rebuilt' `
            ($r14.Exit -eq 1 -and $r14.Output -match 'NestedViolation\.cs' -and $r14.Output -match 'complexity 10 \(max 6\)' -and $r14.Output -match 'mode=scoped' -and $r14.Output -match 'Outer/Outer\.csproj' -and $r14.Output -match 'Outer/Inner/Inner\.csproj') `
            "exit $($r14.Exit)"
        Assert-SameAsOriginal 'case 14' $r14 $o14

        # ── 15. Import Project outside repo or unresolved -> full ────────────────
        Write-Host 'Case 15: csproj Import Project pointing outside the repo falls back to full'
        $repo15 = New-MiniFixture -Prefix 'scoped-own5' `
            -Sources @{
                'A/Clean.cs' = @('namespace A;', '', 'public static class CleanA { public static int Value => 1; }')
            } `
            -Projects @{
                'A/A.csproj' = (New-SdkProjectLines -Extra @(
                    '  <Import Project="..\..\outside.props" />'
                ))
            } `
            -SolutionProjects @('A/A.csproj')
        $args15 = @('-Files', 'A/Clean.cs')
        $r15 = Invoke-Gate -GateDir (Join-Path $repo15 'scripts') -Repo $repo15 -Script $roslyn -GateArgs $args15
        $o15 = Invoke-Gate -GateDir $oldGates -Repo $repo15 -Script $roslyn -GateArgs $args15
        Assert-That 'Import Project outside repo root falls back to full' `
            ($r15.Output -match 'mode=full \(.*Import Project' -and $r15.Exit -eq $o15.Exit) `
            "new exit $($r15.Exit), original exit $($o15.Exit)"
        Assert-SameAsOriginal 'case 15' $r15 $o15

        # ── 19. No proof of a compile -> full ────────────────────────────────────
        # The project redirects the marker, so the gate cannot see that it compiled.
        Write-Host 'Case 19: an owner without compile proof falls back to full'
        $redirected = (New-SdkProjectLines -Extra @(
                '  <PropertyGroup>',
                '    <HarnessCompileMarker>$(MSBuildProjectDirectory)/obj/elsewhere.txt</HarnessCompileMarker>',
                '  </PropertyGroup>'
            )) -replace '<Project Sdk', '<Project TreatAsLocalProperty="HarnessCompileMarker" Sdk'
        $repo19 = New-MiniFixture -Prefix 'scoped-noproof' `
            -Sources @{ 'A/Bad.cs' = (New-ViolationSource -Namespace 'A' -ClassName 'Bad') } `
            -Projects @{ 'A/A.csproj' = $redirected } `
            -SolutionProjects @('A/A.csproj')
        $r19 = Invoke-Gate -GateDir (Join-Path $repo19 'scripts') -Repo $repo19 -Script $roslyn -GateArgs @('-Files', 'A/Bad.cs')
        Assert-That 'missing compile proof uses full mode and still reports the finding' `
            ($r19.Exit -eq 1 -and $r19.Output -match 'CA1822' -and $r19.Output -match 'mode=full \(owner rebuild did not recompile') `
            "exit $($r19.Exit); $((($r19.Output -split "`r?`n") | Where-Object { $_ -match 'mode=' }) -join ' ')"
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
