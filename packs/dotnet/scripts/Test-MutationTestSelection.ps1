#!/usr/bin/env pwsh
# Self-test for the mutation gate's static test selector.
#
# The selector decides which test classes a narrowed mutation run starts with,
# from a textual reading of C# alone - no Roslyn, no build. Two things it must
# never do are under-selecting (a real kill a narrowed run never sees) and
# exporting a C# keyword as a type name (`foreach (var record in items)` reads
# as `record in`, and an exported `in` pulls in nearly every file). Both are
# asserted here, along with the three precision rules that keep a selection from
# swallowing unrelated tests: plain string text is not a reference, a nested
# type name is not exported, and a type without a body has no body. Then the four
# decisions the gate acts on: a filter, no referencing test class, a selection
# too wide to be worth narrowing, and a selector failure that has to read as a
# full run.
#
#   pwsh ./packs/dotnet/scripts/Test-MutationTestSelection.ps1
#
# Exits 0 when every check holds, 1 when any fails, listing the failing checks.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The library reads files and nothing else, so it needs no _gate-common.ps1.
. (Join-Path $PSScriptRoot '_mutation-test-selection.ps1')

$checks = 0
$failures = [System.Collections.Generic.List[string]]::new()

function Assert-Equal {
    param([string]$Name, $Expected, $Actual)

    $script:checks++
    if ("$Expected" -ceq "$Actual") {
        Write-Host "  ok    $Name = $Actual"
        return
    }
    Write-Host "  FAIL  $Name - expected '$Expected', got '$Actual'" -ForegroundColor Red
    $script:failures.Add("$Name - expected '$Expected', got '$Actual'")
}

function Assert-True {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')

    $script:checks++
    if ($Condition) {
        Write-Host "  ok    $Name"
        return
    }
    $suffix = if ($Detail) { " ($Detail)" } else { '' }
    Write-Host "  FAIL  $Name$suffix" -ForegroundColor Red
    $script:failures.Add("$Name$suffix")
}

function Assert-SetContains {
    param([string]$Name, [System.Collections.Generic.HashSet[string]]$Set, [string]$Value, [bool]$Expected = $true)

    Assert-True -Name $Name -Condition ($Set.Contains($Value) -eq $Expected) -Detail "contains '$Value'"
}

function New-TestFile {
    param([string]$Root, [string]$RelativePath, [string]$Content)

    $full = Join-Path $Root $RelativePath
    New-Item -ItemType Directory -Path (Split-Path $full -Parent) -Force | Out-Null
    [System.IO.File]::WriteAllText($full, $Content, [System.Text.UTF8Encoding]::new($false))
}

function New-ExtraFixture {
    <#
      Second synthesised repository. The nested-type, string-literal and
      positional-record cases need declarations the first fixture must keep out
      of its own file and test-class counts, so they live here instead.
    #>
    param([string]$Root)

    New-TestFile -Root $Root -RelativePath 'src/Acme.Extra/Acme.Extra.csproj' `
        -Content '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net8.0</TargetFramework></PropertyGroup></Project>'
    New-TestFile -Root $Root -RelativePath 'tests/Acme.Extra.Tests/Acme.Extra.Tests.csproj' -Content @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <IsTestProject>true</IsTestProject>
  </PropertyGroup>
  <ItemGroup>
    <ProjectReference Include="..\..\src\Acme.Extra\Acme.Extra.csproj" />
  </ItemGroup>
</Project>
'@

    # Two unrelated outers, each with its own nested `Log`. Only `Alpha` and
    # `Beta` may ever be seeds; a shared `Log` seed would link them.
    foreach ($outer in 'Alpha', 'Beta') {
        New-TestFile -Root $Root -RelativePath "src/Acme.Extra/$outer.cs" -Content @"
namespace Acme.Extra;

public sealed class $outer
{
    private static partial class Log
    {
        public static void Write() { }
    }

    public void Run() => Log.Write();
}
"@
    }

    New-TestFile -Root $Root -RelativePath 'src/Acme.Extra/Widget.cs' -Content @'
namespace Acme.Extra;

public sealed class Widget
{
    public int Size => 1;
}
'@

    # `Inner` is only ever declared nested, so it is not exported; a file that
    # writes `Outer.Inner` must still be reached through `Outer`.
    New-TestFile -Root $Root -RelativePath 'src/Acme.Extra/Outer.cs' -Content @'
namespace Acme.Extra;

public sealed class Outer
{
    public sealed class Inner
    {
        public int Size => 1;
    }
}
'@

    New-TestFile -Root $Root -RelativePath 'tests/Acme.Extra.Tests/AlphaTests.cs' -Content @'
namespace Acme.Extra.Tests;

public sealed class AlphaTests
{
    public static void Runs() => new Acme.Extra.Alpha().Run();
}
'@
    New-TestFile -Root $Root -RelativePath 'tests/Acme.Extra.Tests/BetaTests.cs' -Content @'
namespace Acme.Extra.Tests;

public sealed class BetaTests
{
    public static void Runs() => new Acme.Extra.Beta().Run();
}
'@

    # Mentions `Widget` inside a plain string only: not a reference.
    New-TestFile -Root $Root -RelativePath 'tests/Acme.Extra.Tests/StringMentionTests.cs' -Content @'
namespace Acme.Extra.Tests;

public sealed class StringMentionTests
{
    public const string Message = "Widget id must be positive";
}
'@

    # Mentions `Widget` inside an interpolation hole: a reference.
    New-TestFile -Root $Root -RelativePath 'tests/Acme.Extra.Tests/InterpolatedMentionTests.cs' -Content @'
namespace Acme.Extra.Tests;

public sealed class InterpolatedMentionTests
{
    public string Describe() => $"{new Acme.Extra.Widget().Size}";
}
'@

    # Mentions `Widget` inside a raw string literal: not a reference.
    New-TestFile -Root $Root -RelativePath 'tests/Acme.Extra.Tests/RawMentionTests.cs' -Content @'
namespace Acme.Extra.Tests;

public sealed class RawMentionTests
{
    public const string Raw = """Widget""";
}
'@

    New-TestFile -Root $Root -RelativePath 'tests/Acme.Extra.Tests/OuterConsumerTests.cs' -Content @'
namespace Acme.Extra.Tests;

public sealed class OuterConsumerTests
{
    public static object Create() => new Acme.Extra.Outer.Inner();
}
'@

    # `where T : class where U : struct` must not become a test term.
    New-TestFile -Root $Root -RelativePath 'tests/Acme.Extra.Tests/ConstraintTests.cs' -Content @'
namespace Acme.Extra.Tests;

public sealed class ConstraintTests
{
    public static T Build<T, U>() where T : class where U : struct => default;
}
'@
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) `
    ('mutation-selector-' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))

try {
    Write-Host 'Lexer: comments, literals and declarations:'

    $commentFacts = Get-SelectorFileFacts -Text @'
// class CommentOnly
/* class BlockCommented */
class RealType { }
'@
    Assert-SetContains -Name 'a comment type name is not a reference' -Set $commentFacts.References -Value 'CommentOnly' -Expected $false
    Assert-SetContains -Name 'a block comment type name is not a reference' -Set $commentFacts.References -Value 'BlockCommented' -Expected $false
    Assert-SetContains -Name 'a declared type is exported' -Set $commentFacts.Exports -Value 'RealType'

    $stringFacts = Get-SelectorFileFacts -Text @'
class StringHolders {
    const string A = "InString";
    const string B = @"InVerbatim";
    const string C = $"X{InHole}Y";
    const string D = """InRaw""";
    const string E = $@"In{VerbHole}";
    const string F = $$"""In {RawHole}""";
    // $"{InComment}"
    const char G = '\n';
}
'@
    foreach ($name in 'InString', 'InVerbatim', 'InRaw', 'InComment') {
        Assert-SetContains -Name "a plain string literal yields no reference ($name)" -Set $stringFacts.References -Value $name -Expected $false
    }
    foreach ($name in 'InHole', 'VerbHole', 'RawHole') {
        Assert-SetContains -Name "an interpolation hole is a reference ($name)" -Set $stringFacts.References -Value $name
    }
    Assert-SetContains -Name 'a char literal yields no reference (n from ''\n'')' -Set $stringFacts.References -Value 'n' -Expected $false

    $slashFacts = Get-SelectorFileFacts -Text 'class SlashHolder { const string Url = "http://example.test"; } class AfterString { }'
    Assert-SetContains -Name '// inside a string does not start a line comment' -Set $slashFacts.Exports -Value 'AfterString'

    $baseFacts = Get-SelectorFileFacts -Text 'class Foo : Bar<Baz> { }'
    Assert-SetContains -Name 'a class with a base list is exported' -Set $baseFacts.Exports -Value 'Foo'
    $fooDecl = @($baseFacts.TypeDecls | Where-Object { $_.Name -eq 'Foo' })[0]
    Assert-Equal -Name 'the base list is read past the type name' -Expected 'Bar<Baz>' -Actual $fooDecl.BaseText

    $attributeFacts = Get-SelectorFileFacts -Text 'class XAttribute { }'
    Assert-SetContains -Name 'an Attribute type is exported under its own name' -Set $attributeFacts.Exports -Value 'XAttribute'
    Assert-SetContains -Name 'an Attribute type also exports the bare name' -Set $attributeFacts.Exports -Value 'X'

    $extensionFacts = Get-SelectorFileFacts -Text 'public static class Extensions { public static T AddCore(this IServiceCollection services) => default; }'
    Assert-SetContains -Name 'a classic extension method name is exported' -Set $extensionFacts.Exports -Value 'AddCore'

    $extensionBlockFacts = Get-SelectorFileFacts -Text @'
public static class Extensions
{
    extension(string value)
    {
        public int WordCount { get { return value.Split(' ').Length; } }
        public void AddCore() { var brace = "}"; if (value != null) { } }
    }

    extension<T>(System.Collections.Generic.List<T> list)
    {
        public bool IsEmpty => list.Count == 0;
    }
}

public sealed class Unrelated
{
    private void Foo() { }
    // extension(string ignored) { public void NotReal() { } }
    private const string Text = "extension(string x) { public void AlsoNotReal() { } }";
}
'@
    Assert-SetContains -Name 'an extension block property is exported' -Set $extensionBlockFacts.Exports -Value 'WordCount'
    Assert-SetContains -Name 'an extension block method is exported' -Set $extensionBlockFacts.Exports -Value 'AddCore'
    Assert-SetContains -Name 'a second extension block member is exported' -Set $extensionBlockFacts.Exports -Value 'IsEmpty'
    Assert-SetContains -Name 'an unrelated class method outside extension blocks is not exported' -Set $extensionBlockFacts.Exports -Value 'Foo' -Expected $false
    Assert-SetContains -Name 'an unrelated class method does not leak its last letter' -Set $extensionBlockFacts.Exports -Value 'o' -Expected $false
    Assert-SetContains -Name 'a member name in a comment is not exported' -Set $extensionBlockFacts.Exports -Value 'NotReal' -Expected $false
    Assert-SetContains -Name 'a member name in a string is not exported' -Set $extensionBlockFacts.Exports -Value 'AlsoNotReal' -Expected $false

    $unclosedExtensionFacts = Get-SelectorFileFacts -Text @'
public static class Broken
{
    extension(string value)
    {
        public void Inside() { }

public sealed class Outside
{
    private void Lost() { }
'@
    Assert-SetContains -Name 'an unclosed extension block falls back to harvesting the file' -Set $unclosedExtensionFacts.Exports -Value 'Lost'

    $nestedFacts = Get-SelectorFileFacts -Text 'class Outer { class Inner { } }'
    $innerDecl = @($nestedFacts.TypeDecls | Where-Object { $_.Name -eq 'Inner' })[0]
    Assert-True -Name 'a nested class is flagged nested' -Condition ($null -ne $innerDecl -and $innerDecl.Nested)
    Assert-SetContains -Name 'a nested-only type name is not exported' -Set $nestedFacts.Exports -Value 'Inner' -Expected $false
    Assert-True -Name 'a nested type is still in TypeDecls, for test terms' -Condition ($null -ne $innerDecl)

    $sameNameFacts = Get-SelectorFileFacts -Text 'namespace N; public sealed class Gadget { } public sealed class Host { public sealed class Gadget { } }'
    Assert-SetContains -Name 'a name also declared at top level stays exported' -Set $sameNameFacts.Exports -Value 'Gadget'

    $bodylessFacts = Get-SelectorFileFacts -Text @'
public sealed record Point(int X, int Y);

namespace Acme.Extra
{
    public class Holder { }
}
'@
    Assert-SetContains -Name 'a type after a positional record is still exported' -Set $bodylessFacts.Exports -Value 'Holder'
    $holderDecl = @($bodylessFacts.TypeDecls | Where-Object { $_.Name -eq 'Holder' })[0]
    Assert-True -Name 'a positional record does not swallow the next block as its body' -Condition ($null -ne $holderDecl -and -not $holderDecl.Nested)
    $pointDecl = @($bodylessFacts.TypeDecls | Where-Object { $_.Name -eq 'Point' })[0]
    Assert-Equal -Name 'a positional record gets no body open' -Expected -1 -Actual $pointDecl.BodyOpen
    Assert-Equal -Name 'a positional record gets no body close' -Expected -1 -Actual $pointDecl.BodyClose

    $constraintDeclFacts = Get-SelectorFileFacts -Text 'public sealed class ConstraintTests { public static T Build<T, U>() where T : class where U : struct => default; }'
    $constraintDeclNames = (@($constraintDeclFacts.TypeDecls | ForEach-Object { $_.Name }) | Sort-Object) -join ' '
    Assert-Equal -Name 'a constraint keyword is not a type declaration' -Expected 'ConstraintTests' -Actual $constraintDeclNames

    $namespaceFacts = Get-SelectorFileFacts -Text 'namespace A.B; class NsClass { }'
    $nsDecl = @($namespaceFacts.TypeDecls | Where-Object { $_.Name -eq 'NsClass' })[0]
    Assert-Equal -Name 'a file-scoped namespace applies to the type' -Expected 'A.B' -Actual $nsDecl.Namespace

    Write-Host ''
    Write-Host 'Keyword guard: a captured keyword is never exported:'

    $foreachFacts = Get-SelectorFileFacts -Text 'class Holder { void M(object[] items) { foreach (var record in items) { } } }'
    Assert-SetContains -Name 'a declared type beside the loop is exported' -Set $foreachFacts.Exports -Value 'Holder'
    Assert-SetContains -Name 'foreach (var record in items) does not export in' -Set $foreachFacts.Exports -Value 'in' -Expected $false
    Assert-SetContains -Name 'foreach (var record in items) does not export record' -Set $foreachFacts.Exports -Value 'record' -Expected $false

    $whereFacts = Get-SelectorFileFacts -Text 'class Guarded<T> where T : class where U : struct { }'
    Assert-SetContains -Name 'a generic type beside its constraints is exported' -Set $whereFacts.Exports -Value 'Guarded'
    foreach ($keyword in 'where', 'class', 'struct') {
        Assert-SetContains -Name "a constraint does not export $keyword" -Set $whereFacts.Exports -Value $keyword -Expected $false
    }

    Write-Host ''
    Write-Host 'Selection over a synthesised repository:'

    $repo = Join-Path $work 'repo'
    $mutatedProject = Join-Path $repo 'src/Acme.Core/Acme.Core.csproj'
    $testProject = Join-Path $repo 'tests/Acme.Tests/Acme.Tests.csproj'
    $projectFile = '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net8.0</TargetFramework></PropertyGroup></Project>'

    New-TestFile -Root $repo -RelativePath 'src/Acme.Core/Acme.Core.csproj' -Content $projectFile
    New-TestFile -Root $repo -RelativePath 'src/Acme.Core/Widget.cs' -Content @'
namespace Acme.Core;

public sealed class Widget
{
    public int Size => 1;
}
'@
    New-TestFile -Root $repo -RelativePath 'src/Acme.Core/Gadget.cs' -Content @'
namespace Acme.Core;

public sealed class Gadget
{
    public int Size => 1;
}
'@
    # Referenced by no test class at all: a change here must not narrow anything.
    New-TestFile -Root $repo -RelativePath 'src/Acme.Core/Loner.cs' -Content @'
namespace Acme.Core;

public sealed class Loner
{
    public int Size => 1;
}
'@
    New-TestFile -Root $repo -RelativePath 'tests/Acme.Tests/Acme.Tests.csproj' -Content @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
    <IsTestProject>true</IsTestProject>
  </PropertyGroup>
  <ItemGroup>
    <ProjectReference Include="..\..\src\Acme.Core\Acme.Core.csproj" />
  </ItemGroup>
</Project>
'@
    New-TestFile -Root $repo -RelativePath 'tests/Acme.Tests/WidgetTests.cs' -Content @'
namespace Acme.Tests;

public sealed class WidgetTests
{
    public int Uses() => new Acme.Core.Widget().Size;
}
'@
    New-TestFile -Root $repo -RelativePath 'tests/Acme.Tests/GadgetTests.cs' -Content @'
namespace Acme.Tests;

public sealed class GadgetTests
{
    public int Uses() => new Acme.Core.Gadget().Size;
}
'@
    # Touches nothing from Acme.Core, so it must never be selected.
    New-TestFile -Root $repo -RelativePath 'tests/Acme.Tests/OtherTests.cs' -Content @'
namespace Acme.Tests;

public sealed class OtherTests
{
    public int Uses() => 1;
}
'@

    $widgetOnly = Get-MutationRunTestSelection -RepoRoot $repo -MutatedProject $mutatedProject `
        -TestProject @($testProject) -ChangedFile @('src/Acme.Core/Widget.cs')
    Assert-Equal -Name 'a change only WidgetTests can reach is filtered' -Expected 'filtered' -Actual $widgetOnly.Mode
    Assert-Equal -Name 'the filter names exactly the reaching test class' -Expected 'FullyQualifiedName~Acme.Tests.WidgetTests' -Actual $widgetOnly.Filter
    Assert-Equal -Name 'one of three test classes is selected' -Expected '1 of 3' -Actual "$($widgetOnly.SelectedClasses) of $($widgetOnly.TotalClasses)"
    Assert-True -Name 'the selection reports the files it visited' -Condition ($widgetOnly.VisitedFiles -ge 2 -and $widgetOnly.UniverseFiles -ge 4) -Detail "visited $($widgetOnly.VisitedFiles) of $($widgetOnly.UniverseFiles)"

    $expectedProperties = 'ElapsedMs Filter Mode Reason SelectedClasses Share TotalClasses UniverseFiles VisitedFiles'
    $actualProperties = (@($widgetOnly.PSObject.Properties | ForEach-Object { $_.Name }) | Sort-Object) -join ' '
    Assert-Equal -Name 'the wrapper returns exactly the documented properties' -Expected $expectedProperties -Actual $actualProperties

    $loner = Get-MutationRunTestSelection -RepoRoot $repo -MutatedProject $mutatedProject `
        -TestProject @($testProject) -ChangedFile @('src/Acme.Core/Loner.cs')
    Assert-Equal -Name 'a file no test class references runs the full suite' -Expected 'full' -Actual $loner.Mode
    Assert-Equal -Name 'a file no test class references says so' -Expected 'no test class references the changed code' -Actual $loner.Reason
    Assert-Equal -Name 'a full run has an empty filter' -Expected '' -Actual $loner.Filter

    $wide = Get-MutationRunTestSelection -RepoRoot $repo -MutatedProject $mutatedProject `
        -TestProject @($testProject) -ChangedFile @('src/Acme.Core/Widget.cs', 'src/Acme.Core/Gadget.cs') -MaxShare 0.5
    Assert-Equal -Name 'a selection covering the share limit runs the full suite' -Expected 'full' -Actual $wide.Mode
    Assert-True -Name 'a selection covering the share limit says the percentage' -Condition ($wide.Reason -like 'selection covers *% of test classes') -Detail $wide.Reason

    $broken = Get-MutationRunTestSelection -RepoRoot $repo -MutatedProject (Join-Path $repo 'src/Acme.Core/Missing.csproj') `
        -TestProject @($testProject) -ChangedFile @('src/Acme.Core/Widget.cs')
    Assert-Equal -Name 'a missing mutated project does not throw' -Expected 'full' -Actual $broken.Mode
    Assert-True -Name 'a missing mutated project reports a selector error' -Condition ($broken.Reason.StartsWith('selector error:', [System.StringComparison]::Ordinal)) -Detail $broken.Reason

    Write-Host ''
    Write-Host 'Precision over a second synthesised repository:'

    $extraRepo = Join-Path $work 'extra'
    New-ExtraFixture -Root $extraRepo
    $extraIndex = New-SelectorSourceIndex -RepoRoot $extraRepo `
        -MutatedProject (Join-Path $extraRepo 'src/Acme.Extra/Acme.Extra.csproj') `
        -TestProject @(Join-Path $extraRepo 'tests/Acme.Extra.Tests/Acme.Extra.Tests.csproj')

    $alpha = Get-MutationTestSelection -Index $extraIndex -ChangedFile @('src/Acme.Extra/Alpha.cs')
    Assert-True -Name 'a change to Alpha selects AlphaTests' -Condition (@($alpha.Terms) -contains 'Acme.Extra.Tests.AlphaTests') -Detail ((@($alpha.Terms) | Sort-Object) -join ',')
    Assert-True -Name 'a nested Log in Alpha does not reach BetaTests' -Condition (-not (@($alpha.Terms) -contains 'Acme.Extra.Tests.BetaTests')) -Detail ((@($alpha.Terms) | Sort-Object) -join ',')
    Assert-SetContains -Name 'a nested Log is not exported by either source file' -Set $extraIndex.FileByRelPath['src/Acme.Extra/Beta.cs'].Facts.Exports -Value 'Log' -Expected $false

    $widget = Get-MutationTestSelection -Index $extraIndex -ChangedFile @('src/Acme.Extra/Widget.cs')
    Assert-True -Name 'an interpolation hole reaches its test class' -Condition (@($widget.Terms) -contains 'Acme.Extra.Tests.InterpolatedMentionTests') -Detail ((@($widget.Terms) | Sort-Object) -join ',')
    Assert-True -Name 'a plain string mention does not reach its test class' -Condition (-not (@($widget.Terms) -contains 'Acme.Extra.Tests.StringMentionTests')) -Detail ((@($widget.Terms) | Sort-Object) -join ',')
    Assert-True -Name 'a raw string mention does not reach its test class' -Condition (-not (@($widget.Terms) -contains 'Acme.Extra.Tests.RawMentionTests')) -Detail ((@($widget.Terms) | Sort-Object) -join ',')

    $outerSelection = Get-MutationTestSelection -Index $extraIndex -ChangedFile @('src/Acme.Extra/Outer.cs')
    Assert-True -Name 'Outer.Inner is reached through Outer' -Condition (@($outerSelection.Terms) -contains 'Acme.Extra.Tests.OuterConsumerTests') -Detail ((@($outerSelection.Terms) | Sort-Object) -join ',')

    $keywordTerms = @($extraIndex.AllTestTerms | Where-Object { $_ -match '\.(where|class|struct|record)$' })
    Assert-Equal -Name 'no test term is a generic constraint keyword' -Expected '' -Actual ($keywordTerms -join ',')
}
finally {
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}

Write-Host ''
if ($failures.Count -gt 0) {
    Write-Host 'Failed checks:'
    foreach ($failure in $failures) { Write-Host "  - $failure" -ForegroundColor Red }
    Write-Host "$($failures.Count) of $checks checks FAILED." -ForegroundColor Red
    exit 1
}

Write-Host "All $checks checks passed." -ForegroundColor Green
exit 0
