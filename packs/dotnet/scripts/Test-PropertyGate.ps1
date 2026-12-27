#!/usr/bin/env pwsh
# Self-test for run-property-tests.ps1's shared-build path.
#
# The gate used to build once per project. It now builds the target projects
# once through a temporary MSBuild project and runs each project with
# --no-build in parallel. The reasons the gate exists still apply to every run:
# one run and one result per project, per-project output is never interleaved,
# and a stale dll must never give a green verdict.
#
# The fixture is a synthesised git repository with small xUnit/FsCheck projects.
# It reuses the package versions from fixtures/BadCode and drives the real gate
# through HARNESS_REPO_ROOT, so no install is needed. The cases cover the shared
# build, the fallback on a build failure, no tagged tests, a failing property
# test, a stale-build check, -NoBuild on a fresh and on a missing build, and
# printed order/output separation.
#
# Exits 0 when every case holds, 1 when any case fails.
#
# Usage:
#   pwsh -NoProfile -File ./packs/dotnet/scripts/Test-PropertyGate.ps1 [-GateScript <path>] [-KeepWorktree]

[CmdletBinding()]
param(
    [string]$GateScript = '',
    [switch]$KeepWorktree
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$gatePath = if ($GateScript) {
    (Resolve-Path -LiteralPath $GateScript).Path
}
else {
    (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot 'run-property-tests.ps1')).Path
}

$gateTimeoutMs = 300000

$checks = 0
$failures = 0

$allProjectNames = @(
    'Alpha.Tests'
    'Beta.Tests'
    'Delta.Tests'
    'Epsilon.Tests'
    'Eta.NoTests'
    'Gamma.NoTests'
)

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

function Invoke-FixtureGit {
    param([Parameter(Mandatory)][string[]]$Arguments)

    $output = & git -C $script:repo @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "git $($Arguments -join ' ') failed with exit $LASTEXITCODE"
    }
    return @($output | ForEach-Object { [string]$_ })
}

function Write-FixtureFile {
    param(
        [Parameter(Mandatory)][string]$RelativePath,
        [Parameter(Mandatory)][string]$Content
    )

    $full = Join-Path $script:repo $RelativePath
    New-Item -ItemType Directory -Path (Split-Path $full -Parent) -Force | Out-Null
    [System.IO.File]::WriteAllText($full, $Content, [System.Text.UTF8Encoding]::new($false))
}

function New-SolutionText {
    param([Parameter(Mandatory)][string[]]$Names)

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('Microsoft Visual Studio Solution File, Format Version 12.00')
    $lines.Add('# Visual Studio Version 17')
    $index = 0
    $guids = [ordered]@{}
    foreach ($name in $Names) {
        $index++
        $guid = '{' + ('00000000-0000-0000-0000-{0:D12}' -f $index) + '}'
        $guids[$name] = $guid
        $rel = "projects/$name/$name.csproj"
        $lines.Add("Project(`"{9A19103F-16F7-4668-BE54-9A1E7A4F7556}`") = `"$name`", `"$rel`", `"$guid`"")
        $lines.Add('EndProject')
    }
    $lines.Add('Global')
    $lines.Add("`tGlobalSection(SolutionConfigurationPlatforms) = preSolution")
    $lines.Add("`t`tDebug|Any CPU = Debug|Any CPU")
    $lines.Add("`tEndGlobalSection")
    $lines.Add("`tGlobalSection(ProjectConfigurationPlatforms) = postSolution")
    foreach ($name in $Names) {
        $guid = $guids[$name]
        $lines.Add("`t`t$guid.Debug|Any CPU.ActiveCfg = Debug|Any CPU")
        $lines.Add("`t`t$guid.Debug|Any CPU.Build.0 = Debug|Any CPU")
    }
    $lines.Add("`tEndGlobalSection")
    $lines.Add("`tGlobalSection(SolutionProperties) = preSolution")
    $lines.Add("`t`tHideSolutionNode = FALSE")
    $lines.Add("`tEndGlobalSection")
    $lines.Add('EndGlobal')
    return ($lines -join "`n") + "`n"
}

function Set-SolutionSubset {
    param([Parameter(Mandatory)][string[]]$Names)

    Write-FixtureFile 'Fixture.sln' (New-SolutionText -Names $Names)
}

function Get-PropertySource {
    param(
        [Parameter(Mandatory)][string]$Namespace,
        [Parameter(Mandatory)][string]$ClassName,
        [Parameter(Mandatory)][int]$Count,
        [switch]$Failing
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @(
            'using FsCheck;'
            'using FsCheck.Xunit;'
            'using Xunit;'
            ''
            "namespace $Namespace;"
            ''
            "public class $ClassName"
            '{'
        )) {
        $lines.Add($line)
    }
    for ($i = 1; $i -le $Count; $i++) {
        if ($i -gt 1) { $lines.Add('') }
        $lines.Add('    [Property(MaxTest = 10)]')
        $lines.Add('    [Trait("Category", "Property")]')
        $lines.Add("    public Property Identity_$i()")
        $lines.Add('    {')
        if ($Failing -and $i -eq 1) {
            $lines.Add('        return Prop.ForAll(Arb.From<int>(), x => x != x);')
        }
        else {
            $lines.Add('        return Prop.ForAll(Arb.From<int>(), x => x == x);')
        }
        $lines.Add('    }')
    }
    $lines.Add('}')
    return ($lines -join "`n") + "`n"
}

function Get-NoPropertySource {
    param([Parameter(Mandatory)][string]$Namespace, [Parameter(Mandatory)][string]$ClassName)

    return ((@(
        'using Xunit;'
        ''
        "namespace $Namespace;"
        ''
        "public class $ClassName"
        '{'
        '    [Fact]'
        '    public void OrdinaryTest_Passes()'
        '    {'
        '        Assert.True(true);'
        '    }'
        '}'
    ) -join "`n") + "`n")
}

function Get-BrokenSource {
    param([Parameter(Mandatory)][string]$Namespace)

    return ((@(
        "namespace $Namespace;"
        ''
        'public class Broken'
        '{'
        '    public void NotCompiling( {'
        '}'
    ) -join "`n") + "`n")
}

function New-FixtureRepo {
    $project = {
        param([string]$Name)
        return @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <Nullable>enable</Nullable>
    <IsPackable>false</IsPackable>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="Microsoft.NET.Test.Sdk" Version="17.11.1" />
    <PackageReference Include="xunit" Version="2.9.2" />
    <PackageReference Include="xunit.runner.visualstudio" Version="2.8.2" />
    <PackageReference Include="FsCheck.Xunit" Version="2.16.6" />
  </ItemGroup>
</Project>
"@
    }

    foreach ($name in $allProjectNames) {
        Write-FixtureFile "projects/$name/$name.csproj" (& $project $name)
    }

    Write-FixtureFile 'projects/Alpha.Tests/Properties.cs' (Get-PropertySource -Namespace 'Alpha.Tests' -ClassName 'AlphaProperties' -Count 2)
    Write-FixtureFile 'projects/Beta.Tests/Properties.cs' (Get-PropertySource -Namespace 'Beta.Tests' -ClassName 'BetaProperties' -Count 3)
    Write-FixtureFile 'projects/Delta.Tests/Properties.cs' (Get-PropertySource -Namespace 'Delta.Tests' -ClassName 'DeltaProperties' -Count 1)
    Write-FixtureFile 'projects/Epsilon.Tests/Properties.cs' (Get-PropertySource -Namespace 'Epsilon.Tests' -ClassName 'EpsilonProperties' -Count 1)
    Write-FixtureFile 'projects/Eta.NoTests/Ordinary.cs' (Get-NoPropertySource -Namespace 'Eta.NoTests' -ClassName 'EtaOrdinary')
    Write-FixtureFile 'projects/Gamma.NoTests/Ordinary.cs' (Get-NoPropertySource -Namespace 'Gamma.NoTests' -ClassName 'GammaOrdinary')

    Write-FixtureFile 'Fixture.sln' (New-SolutionText -Names $allProjectNames)
    Write-FixtureFile '.gitignore' ((@(
        'bin/'
        'obj/'
    ) -join "`n") + "`n")

    Invoke-FixtureGit @('-c', 'user.name=property fixture', '-c', 'user.email=fixture@example.invalid',
        '-c', 'commit.gpgsign=false', 'init', '--quiet') | Out-Null
    Invoke-FixtureGit @('-c', 'user.name=property fixture', '-c', 'user.email=fixture@example.invalid',
        '-c', 'commit.gpgsign=false', 'add', '--all') | Out-Null
    Invoke-FixtureGit @('-c', 'user.name=property fixture', '-c', 'user.email=fixture@example.invalid',
        '-c', 'commit.gpgsign=false', 'commit', '--quiet', '-m', 'fixture repository') | Out-Null
    $baseCommitLines = @(Invoke-FixtureGit @('rev-parse', 'HEAD'))
    $script:baseCommit = ([string]$baseCommitLines[0]).Trim()
}

function Reset-Fixture {
    Invoke-FixtureGit @('reset', '--hard', $script:baseCommit) | Out-Null
    Invoke-FixtureGit @('clean', '-fdq') | Out-Null
}

function Invoke-Gate {
    param([Parameter(Mandatory)][string]$Repo, [string[]]$GateArguments = @())

    $argumentList = [System.Collections.Generic.List[string]]::new()
    [void]$argumentList.Add('-NoProfile')
    if ($IsWindows) {
        [void]$argumentList.Add('-WindowStyle')
        [void]$argumentList.Add('Hidden')
    }
    [void]$argumentList.Add('-File')
    [void]$argumentList.Add($script:gatePath)
    foreach ($argument in $GateArguments) { [void]$argumentList.Add($argument) }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = (Get-Command pwsh).Source
    foreach ($argument in $argumentList) { [void]$psi.ArgumentList.Add($argument) }
    $psi.WorkingDirectory = $Repo
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.Environment['HARNESS_REPO_ROOT'] = $Repo

    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdout = $proc.StandardOutput.ReadToEndAsync()
    $stderr = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($script:gateTimeoutMs)) {
        $proc.Kill($true)
        throw "run-property-tests.ps1 exceeded $($script:gateTimeoutMs) ms and was killed"
    }

    return [PSCustomObject]@{
        Exit   = $proc.ExitCode
        Output = $stdout.GetAwaiter().GetResult() + $stderr.GetAwaiter().GetResult()
    }
}

function Get-SectionOrderAndBodies {
    param([Parameter(Mandatory)][string]$Output)

    $headerPattern = '^Property tests: (?<name>.+\.csproj) \(Category=Property\)\.\.\.$'
    $order = [System.Collections.Generic.List[string]]::new()
    $bodies = @{}
    $current = $null

    foreach ($line in @($Output -split "\r?\n")) {
        if ($line -match $headerPattern) {
            $current = $Matches['name']
            $order.Add($current)
            $bodies[$current] = [System.Collections.Generic.List[string]]::new()
            continue
        }
        if ($null -ne $current) {
            if ($line -match '^Property tests: (passed|FAILED|SKIPPED)') {
                $current = $null
                continue
            }
            $bodies[$current].Add($line)
        }
    }

    return [PSCustomObject]@{ Order = @($order); Bodies = $bodies }
}

$script:repo = Join-Path ([System.IO.Path]::GetTempPath()) ("property-gate-selftest-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $script:repo -Force | Out-Null

try {
    New-FixtureRepo

    Write-Host ''
    Write-Host "run-property-tests.ps1 shared-build self-test (gate: $gatePath)"
    Write-Host ''

    # ── Two passing projects plus one with no tagged tests ───────────────────
    Reset-Fixture
    Set-SolutionSubset -Names @('Alpha.Tests', 'Beta.Tests', 'Gamma.NoTests')
    $run = Invoke-Gate -Repo $script:repo
    Assert-That 'two passing property projects plus one with none exit 0' `
        ($run.Exit -eq 0) `
        "exit $($run.Exit): $($run.Output)"
    Assert-That 'the passed count adds up over both property projects' `
        ($run.Output -match 'passed \(5 test\(s\) executed across 3 project\(s\)\)\.') `
        "expected 2 + 3 = 5 across 3 projects; output tail: $(($run.Output -split "`n" | Select-Object -Last 6) -join ' | ')"

    # ── One failing property test among several projects ─────────────────────
    Reset-Fixture
    Set-SolutionSubset -Names @('Alpha.Tests', 'Beta.Tests', 'Delta.Tests')
    Write-FixtureFile 'projects/Delta.Tests/Properties.cs' `
        (Get-PropertySource -Namespace 'Delta.Tests' -ClassName 'DeltaProperties' -Count 1 -Failing)
    $run = Invoke-Gate -Repo $script:repo
    Assert-That 'one failing property test exits 1' `
        ($run.Exit -eq 1) `
        "exit $($run.Exit): $($run.Output)"
    Assert-That 'the failing project is named in the verdict' `
        ($run.Output -match 'FAILED in Delta\.Tests\.csproj') `
        "output tail: $(($run.Output -split "`n" | Select-Object -Last 6) -join ' | ')"

    # ── No tagged tests anywhere ─────────────────────────────────────────────
    Reset-Fixture
    Set-SolutionSubset -Names @('Eta.NoTests', 'Gamma.NoTests')
    $run = Invoke-Gate -Repo $script:repo
    Assert-That 'no tagged tests anywhere exits 2' `
        ($run.Exit -eq 2) `
        "exit $($run.Exit): $($run.Output)"
    Assert-That 'the no-tests verdict is SKIPPED' `
        ($run.Output -match 'SKIPPED - no tests tagged Category=Property') `
        "output tail: $(($run.Output -split "`n" | Select-Object -Last 6) -join ' | ')"

    # ── One project that does not compile ────────────────────────────────────
    Reset-Fixture
    Set-SolutionSubset -Names @('Alpha.Tests', 'Epsilon.Tests')
    Write-FixtureFile 'projects/Epsilon.Tests/Properties.cs' (Get-BrokenSource -Namespace 'Epsilon.Tests')
    $run = Invoke-Gate -Repo $script:repo
    Assert-That 'a project that does not compile exits 1' `
        ($run.Exit -eq 1) `
        "exit $($run.Exit): $($run.Output)"
    Assert-That 'a failed shared build prints the fallback line' `
        ($run.Output -match 'Property tests: shared build failed - falling back to building each project separately\.') `
        'the fallback line must say the shared build failed and the gate builds per project'
    Assert-That 'the unreadable-project verdict text is the same as today' `
        ($run.Output -match 'GATE COULD NOT RUN: a test project produced no readable result\.') `
        "output tail: $(($run.Output -split "`n" | Select-Object -Last 8) -join ' | ')"
    Assert-That 'the uncompilable project is named as unreadable' `
        ($run.Output -match 'Epsilon\.Tests\.csproj \(Inconclusive, exit \d+\)') `
        "output tail: $(($run.Output -split "`n" | Select-Object -Last 8) -join ' | ')"

    # ── STALE CHECK: turn a green run red without a manual build ─────────────
    Reset-Fixture
    Set-SolutionSubset -Names @('Alpha.Tests', 'Beta.Tests', 'Gamma.NoTests')
    # Build the green state once outside the gate. The gate must rebuild it
    # after the test changes; a gate that skipped its build would leave these
    # dlls in place and stay green on the second run.
    & dotnet build (Join-Path $script:repo 'Fixture.sln') *> $null
    if ($LASTEXITCODE -ne 0) { throw "green-state prebuild failed with exit $LASTEXITCODE" }
    $green = Invoke-Gate -Repo $script:repo
    Assert-That 'stale check setup: the gate starts green' `
        ($green.Exit -eq 0) `
        "exit $($green.Exit): $($green.Output)"
    Write-FixtureFile 'projects/Alpha.Tests/Properties.cs' `
        (Get-PropertySource -Namespace 'Alpha.Tests' -ClassName 'AlphaProperties' -Count 2 -Failing)
    $run = Invoke-Gate -Repo $script:repo
    Assert-That 'stale check: changing a test to fail makes the gate exit 1 without building first' `
        ($run.Exit -eq 1 -and $run.Output -match 'FAILED in Alpha\.Tests\.csproj') `
        "exit $($run.Exit): $($run.Output)"

    # ── -NoBuild: /verify builds first, so the gate must not build again ─────
    # On a fresh build the switch must give the same verdict and count as a
    # normal run. With the bin folders gone it must fail, never read as a pass
    # or a skip: a missing binary is not a result.
    Reset-Fixture
    Set-SolutionSubset -Names @('Alpha.Tests', 'Beta.Tests', 'Gamma.NoTests')
    & dotnet build (Join-Path $script:repo 'Fixture.sln') *> $null
    if ($LASTEXITCODE -ne 0) { throw "-NoBuild prebuild failed with exit $LASTEXITCODE" }
    $noBuildRun = Invoke-Gate -Repo $script:repo -GateArguments @('-NoBuild')
    $buildRun = Invoke-Gate -Repo $script:repo
    $noBuildCount = [regex]::Match($noBuildRun.Output, 'passed \((\d+) test\(s\) executed').Groups[1].Value
    $buildCount = [regex]::Match($buildRun.Output, 'passed \((\d+) test\(s\) executed').Groups[1].Value
    Assert-That '-NoBuild on a fresh build gives the same verdict and count as a normal run' `
        ($noBuildRun.Exit -eq 0 -and $noBuildRun.Exit -eq $buildRun.Exit -and $noBuildCount -eq '5' -and $buildCount -eq '5') `
        "-NoBuild exit $($noBuildRun.Exit), count '$noBuildCount'; normal exit $($buildRun.Exit), count '$buildCount'"

    foreach ($name in @('Alpha.Tests', 'Beta.Tests', 'Gamma.NoTests')) {
        Remove-Item -LiteralPath (Join-Path $script:repo "projects/$name/bin") -Recurse -Force -ErrorAction SilentlyContinue
    }
    $noBin = Invoke-Gate -Repo $script:repo -GateArguments @('-NoBuild')
    Assert-That '-NoBuild with the bin folders deleted exits 1, not 0 or 2' `
        ($noBin.Exit -eq 1) `
        "exit $($noBin.Exit): $($noBin.Output)"

    Reset-Fixture
    Set-SolutionSubset -Names @('Alpha.Tests')
    & dotnet build (Join-Path $script:repo 'Fixture.sln') *> $null
    if ($LASTEXITCODE -ne 0) { throw "-NoBuild single-project prebuild failed with exit $LASTEXITCODE" }
    Remove-Item -LiteralPath (Join-Path $script:repo 'projects/Alpha.Tests/bin') -Recurse -Force -ErrorAction SilentlyContinue
    $singleNoBin = Invoke-Gate -Repo $script:repo -GateArguments @('-NoBuild')
    Assert-That '-NoBuild on one project with no bin folder exits 1, not 0 or 2' `
        ($singleNoBin.Exit -eq 1) `
        "exit $($singleNoBin.Exit): $($singleNoBin.Output)"

    # ── Printed order is target order, and outputs are not mixed ─────────────
    Reset-Fixture
    $expectedOrder = @(
        foreach ($name in @($allProjectNames | Sort-Object)) { "$name.csproj" }
    )
    $run = Invoke-Gate -Repo $script:repo
    Assert-That 'the full fixture exits 0 and counts every executed test' `
        ($run.Exit -eq 0 -and $run.Output -match 'passed \(7 test\(s\) executed across 6 project\(s\)\)\.') `
        "exit $($run.Exit): $(($run.Output -split "`n" | Select-Object -Last 4) -join ' | ')"
    $parsed = Get-SectionOrderAndBodies -Output $run.Output
    Assert-That 'project headers are printed in target order' `
        (($parsed.Order -join ',') -eq ($expectedOrder -join ',')) `
        "got order: $($parsed.Order -join ', '); expected $($expectedOrder -join ', ')"

    $mixed = [System.Collections.Generic.List[string]]::new()
    $missingOwn = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $expectedOrder) {
        if (-not $parsed.Bodies.ContainsKey($name)) {
            $missingOwn.Add("no section for $name")
            continue
        }
        $bodyText = ($parsed.Bodies[$name] -join "`n")
        $stem = [System.IO.Path]::GetFileNameWithoutExtension($name)
        if ($bodyText.IndexOf("$stem.dll", [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
            $missingOwn.Add("$name section has no own dll output")
        }
        foreach ($other in $expectedOrder) {
            if ($other -eq $name) { continue }
            $otherStem = [System.IO.Path]::GetFileNameWithoutExtension($other)
            if ($bodyText.IndexOf("$otherStem.dll", [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $mixed.Add("$name section contains $otherStem.dll output")
            }
        }
    }
    Assert-That 'each project''s output appears under its own header only' `
        ($missingOwn.Count -eq 0 -and $mixed.Count -eq 0) `
        ((@($missingOwn) + @($mixed)) -join '; ')
}
finally {
    if ($KeepWorktree) {
        Write-Host "Kept fixture repository: $script:repo"
    }
    else {
        Remove-Item -LiteralPath $script:repo -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
if ($failures -gt 0) {
    Write-Host "$failures of $checks checks FAILED." -ForegroundColor Red
    exit 1
}

Write-Host "All $checks checks passed."
exit 0
