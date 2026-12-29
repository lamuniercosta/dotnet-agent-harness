#!/usr/bin/env pwsh
# Self-test for the Gherkin mutation gate's pure logic.
#
# Canned .feature content only - no Reqnroll, no build. The cases asserted are
# the ones that actually broke: the reassembly sliced 0..(Start-1) and
# (End+1)..(Count-1) inline, so a scenario ending at EOF threw (the slice
# became a descending range) and a scenario at line 0 silently duplicated the
# file's last line. The gate had never run against a real feature file, which
# is how both shipped. Run directly, or from CI via lint-harness.yml.
#
#   pwsh ./packs/dotnet/scripts/Test-GherkinMutation.ps1

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '_gherkin-mutation-lib.ps1')

$failures = 0
$checks = 0

function Assert-Equal {
    param([string]$Name, $Expected, $Actual)
    $script:checks++
    if ($Expected -eq $Actual) {
        Write-Host "  ok    $Name = $Actual"
    }
    else {
        Write-Host "  FAIL  $Name - expected '$Expected', got '$Actual'" -ForegroundColor Red
        $script:failures++
    }
}

function Assert-Reassembly {
    <#
      The mutated file must have the SAME line count as the original, with only
      the first Then line of the mutated scenario differing. Anything else - a
      dropped line, a duplicated line, a thrown index - means the gate mutates
      a file that is not the one it read.
    #>
    param(
        [string]$Name,
        [string[]]$Lines,
        [int]$Start,
        [int]$End,
        [int]$ExpectedDiffIndex
    )

    $script:checks++
    $scenario = $Lines[$Start..$End]
    $mutatedScenario = Get-MutatedLines -Lines $scenario

    $result = $null
    $threw = $null
    try {
        $result = Get-MutatedFileLines -Lines $Lines -Start $Start -End $End -MutatedScenario $mutatedScenario
    }
    catch {
        $threw = ($_.Exception.Message -split "`n")[0]
    }

    if ($threw) {
        Write-Host "  FAIL  $Name - reassembly threw: $threw" -ForegroundColor Red
        $script:failures++
        return
    }

    $result = @($result)

    if ($result.Count -ne $Lines.Count) {
        Write-Host "  FAIL  $Name - line count $($result.Count), expected $($Lines.Count)" -ForegroundColor Red
        $script:failures++
        return
    }

    $diffAt = @()
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($result[$i] -ne $Lines[$i]) { $diffAt += $i }
    }

    if ($diffAt.Count -eq 1 -and $diffAt[0] -eq $ExpectedDiffIndex -and
        $result[$ExpectedDiffIndex] -eq '    Then the mutation sentinel expectation must fail') {
        Write-Host "  ok    $Name - only line $ExpectedDiffIndex mutated, count preserved"
    }
    else {
        Write-Host ("  FAIL  $Name - differences at [{0}], expected only line {1}" -f ($diffAt -join ', '), $ExpectedDiffIndex) -ForegroundColor Red
        $script:failures++
    }
}

# Two scenarios; the second runs to EOF. The shape that crashed the gate.
$twoScenarios = @(
    'Feature: Discount threshold'
    ''
    'Scenario: At the threshold'
    '    Given a shopping total of 100'
    '    When the discount is applied'
    '    Then the charged total should be 90'
    ''
    'Scenario: Below the threshold'
    '    Given a shopping total of 99.99'
    '    When the discount is applied'
    '    Then the charged total should be 99.99'
)

# One scenario spanning the whole file: Start = 0 AND End = Count - 1, both
# broken slice ends in a single case.
$wholeFile = @(
    'Scenario: Only scenario'
    '    Given a shopping total of 100'
    '    Then the charged total should be 90'
)

Write-Host 'Scenario discovery:'
$ranges = @(Get-ScenarioLineRanges -Lines $twoScenarios)
Assert-Equal 'two-scenario range count' 2 $ranges.Count
Assert-Equal 'first scenario name'      'At the threshold' $ranges[0].Name
Assert-Equal 'first scenario start'     2 $ranges[0].Start
Assert-Equal 'first scenario end'       6 $ranges[0].End
Assert-Equal 'second scenario start'    7 $ranges[1].Start
Assert-Equal 'second scenario end'      10 $ranges[1].End

$wholeRange = @(Get-ScenarioLineRanges -Lines $wholeFile)
Assert-Equal 'whole-file range count'   1 $wholeRange.Count
Assert-Equal 'whole-file start'         0 $wholeRange[0].Start
Assert-Equal 'whole-file end'           2 $wholeRange[0].End

Write-Host ''
Write-Host 'Reassembly is bounds-safe and lossless:'
Assert-Reassembly -Name 'mid-file scenario'   -Lines $twoScenarios -Start 2 -End 6  -ExpectedDiffIndex 5
Assert-Reassembly -Name 'scenario ending at EOF' -Lines $twoScenarios -Start 7 -End 10 -ExpectedDiffIndex 10
Assert-Reassembly -Name 'scenario spanning whole file' -Lines $wholeFile -Start 0 -End 2 -ExpectedDiffIndex 2

Write-Host ''
Write-Host 'Mutation targets the first Then only:'
$noThen = Get-MutatedLines -Lines @('Scenario: No then', '    Given something')
Assert-Equal 'appends sentinel when no Then' 3 @($noThen).Count
$twoThens = Get-MutatedLines -Lines @(
    '    Then first expectation'
    '    Then second expectation'
)
Assert-Equal 'second Then untouched' '    Then second expectation' $twoThens[1]

Write-Host ''
Write-Host 'VSTest filter value escaping:'
Assert-Equal 'plain scenario name unchanged' 'At the threshold' (ConvertTo-VsTestFilterValue -Value 'At the threshold')
Assert-Equal 'slash is not escaped' 'a/b' (ConvertTo-VsTestFilterValue -Value 'a/b')
Assert-Equal 'all VSTest metacharacters escaped' 'a\\b\(c\)d\&e\|f\=g\!h\~i' (ConvertTo-VsTestFilterValue -Value 'a\b(c)d&e|f=g!h~i')
Assert-Equal 'realistic scenario name with parens and &' 'Apply discount \(10%\) \& tax' (ConvertTo-VsTestFilterValue -Value 'Apply discount (10%) & tax')

Write-Host ''
Write-Host 'Batch helpers:'
Assert-Equal 'sentinel text is per scenario' 'the mutation sentinel expectation must fail scenario-0003' (Get-MutationSentinelText -Index 3)
$sentinelLines = Get-MutatedLines -Lines @('Scenario: S', '    Then something else') -SentinelText (Get-MutationSentinelText -Index 3)
Assert-Equal 'custom sentinel replaces first Then' '    Then the mutation sentinel expectation must fail scenario-0003' $sentinelLines[1]

# Two mutations in one file, the second with no Then (appended sentinel).
$batchMutations = @(
    [PSCustomObject]@{ Start = 2; End = 5; MutatedScenario = @(Get-MutatedLines -Lines $twoScenarios[2..5] -SentinelText (Get-MutationSentinelText -Index 1)) }
    [PSCustomObject]@{ Start = 7; End = 10; MutatedScenario = @(Get-MutatedLines -Lines $twoScenarios[7..10] -SentinelText (Get-MutationSentinelText -Index 2)) }
)
$batchResult = @(Get-BatchMutatedFileLines -Lines $twoScenarios -Mutations $batchMutations)
Assert-Equal 'batch mutation replaces first Then' '    Then the mutation sentinel expectation must fail scenario-0001' $batchResult[5]
Assert-Equal 'batch mutation replaces later Then' '    Then the mutation sentinel expectation must fail scenario-0002' $batchResult[10]
Assert-Equal 'batch mutation leaves other lines' 'Feature: Discount threshold' $batchResult[0]

Write-Host ''
Write-Host 'Filter chunking:'
$chunks = @(Get-FilterChunks -Filters @('DisplayName~A', 'DisplayName~B'))
Assert-Equal 'small filters join into one chunk' 'DisplayName~A|DisplayName~B' $chunks[0]
Assert-Equal 'small filters make one chunk' 1 $chunks.Count
$chunks = @(Get-FilterChunks -Filters @('aaaa', 'bbbb', 'cccc') -MaxCharacters 9)
Assert-Equal 'chunks respect the limit' 'aaaa|bbbb' $chunks[0]
Assert-Equal 'overflow starts a new chunk' 'cccc' $chunks[1]
$chunks = @(Get-FilterChunks -Filters @('0123456789ABCDEF') -MaxCharacters 4)
Assert-Equal 'oversize single filter emitted alone' '0123456789ABCDEF' $chunks[0]
Assert-Equal 'no filters make no chunks' 0 @(Get-FilterChunks -Filters @()).Count

Write-Host ''
Write-Host 'Chunk membership:'
$groups = @(Get-FilterChunkGroups -Filters @('DisplayName~A', 'DisplayName~B', 'DisplayName~C') -Items @('A', 'B', 'C') -MaxCharacters 27)
Assert-Equal 'first chunk filter joins A and B' 'DisplayName~A|DisplayName~B' $groups[0].Filter
Assert-Equal 'first chunk holds scenarios A and B' 'A,B' (@($groups[0].Items) -join ',')
Assert-Equal 'second chunk holds scenario C only' 'C' (@($groups[1].Items) -join ',')
Assert-Equal 'chunk groups count' 2 $groups.Count
$groups = @(Get-FilterChunkGroups -Filters @('DisplayName~A', 'DisplayName~B') -Items @('A', 'B'))
Assert-Equal 'one chunk holds both scenarios' 'A,B' (@($groups[0].Items) -join ',')

Write-Host ''
Write-Host 'TRX reading and matching:'
$samples = @(
    [PSCustomObject]@{ Name = 'Foo'; Outcome = 'Passed'; Message = ''; Output = '' }
    [PSCustomObject]@{ Name = 'Foo bar'; Outcome = 'Passed'; Message = ''; Output = '' }
    [PSCustomObject]@{ Name = 'Killed scenario'; Outcome = 'Failed'; Message = 'Reqnroll.xUnit.ReqnrollPlugin.XUnitPendingStepException : Test pending: No matching step definition found for one or more steps.'; StdOut = "Then the mutation sentinel expectation must fail scenario-0003`r`n-> No matching step definition found for the step. There are matching step definitions, but none of them have matching scope for this step: WeakSteps.Any().`r`n-> undefined: Change the scope or use the following code to create a new step definition:" }
    [PSCustomObject]@{ Name = 'Other failure'; Outcome = 'Failed'; Message = 'Assert.Equal failed'; Output = 'the mutation sentinel expectation must fail scenario-0004' }
    [PSCustomObject]@{ Name = 'Outline scenario(total: 100)'; Outcome = 'Failed'; Message = 'System.InvalidOperationException : throwing then binding always fails'; Output = "Then the mutation sentinel expectation must fail scenario-0005`n-> error: throwing then binding always fails (0,0s)" }
)
Assert-Equal 'exact name match only' 1 @(Get-TrxResultsForScenario -Results $samples -Name 'Foo').Count
Assert-Equal 'outline row matches name plus (' 1 @(Get-TrxResultsForScenario -Results $samples -Name 'Outline scenario').Count
Assert-Equal 'all Passed is a clear baseline' $true (Test-TrxBaselinePassed -Results $samples -Name 'Foo')
Assert-Equal 'a Failed result is not a clear baseline' $false (Test-TrxBaselinePassed -Results $samples -Name 'Killed scenario')
Assert-Equal 'no result is not a clear baseline' $false (Test-TrxBaselinePassed -Results $samples -Name 'Nope')
Assert-Equal 'failed with own sentinel and undefined trace is killed' $true (Test-TrxKilled -Results $samples -Name 'Killed scenario' -SentinelText 'the mutation sentinel expectation must fail scenario-0003')
Assert-Equal 'failed with sentinel in output but no trace line is not killed' $false (Test-TrxKilled -Results $samples -Name 'Other failure' -SentinelText 'the mutation sentinel expectation must fail scenario-0004')
Assert-Equal 'failed for another reason is not killed' $false (Test-TrxKilled -Results $samples -Name 'Other failure' -SentinelText 'the mutation sentinel expectation must fail scenario-0003')
Assert-Equal 'passed with sentinel text is not killed' $false (Test-TrxKilled -Results $samples -Name 'Foo' -SentinelText 'the mutation sentinel expectation must fail scenario-0003')
Assert-Equal 'outline row failure with sentinel and error trace is not killed' $false (Test-TrxKilled -Results $samples -Name 'Outline scenario' -SentinelText 'the mutation sentinel expectation must fail scenario-0005')
Assert-Equal 'null results match nothing' 0 @(Get-TrxResultsForScenario -Results $null -Name 'Foo').Count

$nonFailedSentinel = 'the mutation sentinel expectation must fail scenario-0006'
$nonFailedSamples = @(
    [PSCustomObject]@{ Name = 'NE'; Outcome = 'NotExecuted'; Message = $nonFailedSentinel; Output = '' }
    [PSCustomObject]@{ Name = 'SK'; Outcome = 'Skipped'; Message = ''; Output = $nonFailedSentinel }
    [PSCustomObject]@{ Name = 'IN'; Outcome = 'Inconclusive'; Message = $nonFailedSentinel; Output = '' }
    [PSCustomObject]@{ Name = 'PA'; Outcome = 'Passed'; Message = $nonFailedSentinel; Output = '' }
)
Assert-Equal 'NotExecuted with sentinel text is not killed' $false (Test-TrxKilled -Results $nonFailedSamples -Name 'NE' -SentinelText $nonFailedSentinel)
Assert-Equal 'Skipped with sentinel text is not killed' $false (Test-TrxKilled -Results $nonFailedSamples -Name 'SK' -SentinelText $nonFailedSentinel)
Assert-Equal 'Inconclusive with sentinel text is not killed' $false (Test-TrxKilled -Results $nonFailedSamples -Name 'IN' -SentinelText $nonFailedSentinel)
Assert-Equal 'Passed with sentinel text is not killed' $false (Test-TrxKilled -Results $nonFailedSamples -Name 'PA' -SentinelText $nonFailedSentinel)

Write-Host ''
Write-Host 'Trace-line proof (real Reqnroll trace text):'
$traceSamples = @(
    [PSCustomObject]@{ Name = 'Undefined trace'; Outcome = 'Failed'; Message = 'Reqnroll.xUnit.ReqnrollPlugin.XUnitPendingStepException : Test pending: No matching step definition found for one or more steps.'; StdOut = "Then the mutation sentinel expectation must fail scenario-0010`r`n-> No matching step definition found for the step. There are matching step definitions, but none of them have matching scope for this step: WeakSteps.Any().`r`n-> undefined: Change the scope or use the following code to create a new step definition:" }
    [PSCustomObject]@{ Name = 'Error trace'; Outcome = 'Failed'; Message = 'System.InvalidOperationException : throwing then binding always fails'; Output = "Then the mutation sentinel expectation must fail scenario-0011`n-> error: throwing then binding always fails (0,0s)" }
    [PSCustomObject]@{ Name = 'Skipped trace'; Outcome = 'Failed'; Message = 'System.InvalidOperationException : before-hook fails because an earlier scenario failed'; Output = "Then the mutation sentinel expectation must fail scenario-0012`r`n-> skipped because of previous errors" }
    [PSCustomObject]@{ Name = 'Done trace'; Outcome = 'Failed'; Message = 'System.InvalidOperationException : after hook fails after steps completed'; Output = "Then the mutation sentinel expectation must fail scenario-0013`n-> done: WeakSteps.Any(`"the mutation sent...`") (0,0s)System.InvalidOperationException : after hook fails after steps completed" }
    [PSCustomObject]@{ Name = 'Message only'; Outcome = 'Failed'; Message = 'the mutation sentinel expectation must fail scenario-0014'; Output = "Then something else`n-> error: unrelated step failed (0,0s)" }
    [PSCustomObject]@{ Name = 'Undefined trace wrong message'; Outcome = 'Failed'; Message = 'System.InvalidOperationException : after-hook fails because an earlier scenario ran in the same process'; Output = "Then the mutation sentinel expectation must fail scenario-0015`r`n-> No matching step definition found for the step. There are matching step definitions, but none of them have matching scope for this step: WeakCatchAllSteps.Any()." }
)
Assert-Equal 'undefined trace is caught' $true (Test-TrxKilled -Results $traceSamples -Name 'Undefined trace' -SentinelText 'the mutation sentinel expectation must fail scenario-0010')
Assert-Equal 'error trace is not caught' $false (Test-TrxKilled -Results $traceSamples -Name 'Error trace' -SentinelText 'the mutation sentinel expectation must fail scenario-0011')
Assert-Equal 'skipped trace is not caught' $false (Test-TrxKilled -Results $traceSamples -Name 'Skipped trace' -SentinelText 'the mutation sentinel expectation must fail scenario-0012')
Assert-Equal 'done trace with later hook failure is not caught' $false (Test-TrxKilled -Results $traceSamples -Name 'Done trace' -SentinelText 'the mutation sentinel expectation must fail scenario-0013')
Assert-Equal 'sentinel only in message without trace line is not caught' $false (Test-TrxKilled -Results $traceSamples -Name 'Message only' -SentinelText 'the mutation sentinel expectation must fail scenario-0014')
Assert-Equal 'undefined trace with another message is not caught' $false (Test-TrxKilled -Results $traceSamples -Name 'Undefined trace wrong message' -SentinelText 'the mutation sentinel expectation must fail scenario-0015')

Write-Host ''
Write-Host 'Faked trace text is not proof (case 14b shapes):'
$spoofMsg = "System.Exception : No matching step definition found`nThen SENTINEL`n-> No matching step definition found"
$spoof = @(
    [PSCustomObject]@{ Name = 'Message fake'; Outcome = 'Failed'; Message = $spoofMsg; StdOut = "Then SENTINEL`n-> error: No matching step definition found (0,0s)" }
    [PSCustomObject]@{ Name = 'StdOut fake after error'; Outcome = 'Failed'; Message = $spoofMsg; StdOut = "Then SENTINEL`n-> error: No matching step definition found`nThen SENTINEL`n-> No matching step definition found" }
    [PSCustomObject]@{ Name = 'Printed twice'; Outcome = 'Failed'; Message = 'Test pending: No matching step definition found'; StdOut = "Then SENTINEL`n-> No matching step definition found for the step.`nThen SENTINEL`n-> No matching step definition found for the step." }
    [PSCustomObject]@{ Name = 'Snippet only'; Outcome = 'Failed'; Message = 'Test pending: No matching step definition found'; StdOut = "Then something else`n-> undefined: Change the scope or use the following code to create a new step definition:`n[Then(`"SENTINEL`")]`n-> No matching step definition found" }
    [PSCustomObject]@{ Name = 'No StdOut'; Outcome = 'Failed'; Message = 'Test pending: No matching step definition found'; StdOut = '' }
)
foreach ($case in @(@('Message fake', 'faked lines in message only'), @('StdOut fake after error', 'faked lines in message and StdOut after error'), @('Printed twice', 'sentinel printed twice'), @('Snippet only', 'sentinel only in code snippet'), @('No StdOut', 'no StdOut'))) {
    Assert-Equal "$($case[1]) is not caught" $false (Test-TrxKilled -Results $spoof -Name $case[0] -SentinelText 'SENTINEL')
}

Write-Host ''
Write-Host 'Ordinary (no similar step) undefined form, and printed-then-threw spoofs:'
$plainMsg = 'Reqnroll.xUnit.ReqnrollPlugin.XUnitPendingStepException : Test pending: No matching step definition found for one or more steps.'
$plainSamples = @(
    [PSCustomObject]@{ Name = 'Ordinary trace'; Outcome = 'Failed'; Message = $plainMsg; StdOut = "Given a shopping total of 100`r`n-> done: DiscountSteps.GivenAShoppingTotalOf(100) (0,0s)`r`nThen the mutation sentinel expectation must fail scenario-0020`r`n-> undefined: No matching step definition found for the step. Use the following code to create one:`r`n        [Then(`"the mutation sentinel expectation must fail scenario{int}`")]`r`npublic void ThenTheMutationSentinelExpectationMustFailScenario(int p0)`r`n{`r`n    throw new PendingStepException();`r`n}" }
    [PSCustomObject]@{ Name = 'Printed ordinary then threw'; Outcome = 'Failed'; Message = 'System.Exception : No matching step definition found'; StdOut = "Then the mutation sentinel expectation must fail scenario-0021`n-> undefined: No matching step definition found for the step.`n-> error: No matching step definition found (0,0s)" }
    [PSCustomObject]@{ Name = 'Printed scope form then threw'; Outcome = 'Failed'; Message = 'System.Exception : No matching step definition found'; StdOut = "Then the mutation sentinel expectation must fail scenario-0022`n-> No matching step definition found for the step. There are matching step definitions, but none of them have matching scope for this step: WeakSteps.Any().`n-> error: No matching step definition found (0,0s)" }
    [PSCustomObject]@{ Name = 'Ordinary trace then done'; Outcome = 'Failed'; Message = $plainMsg; StdOut = "Then the mutation sentinel expectation must fail scenario-0023`n-> undefined: No matching step definition found for the step. Use the following code to create one:`n-> done: SomethingElse.Any() (0,0s)" }
    [PSCustomObject]@{ Name = 'Change scope alone'; Outcome = 'Failed'; Message = $plainMsg; StdOut = "Then the mutation sentinel expectation must fail scenario-0024`n-> undefined: Change the scope or use the following code to create a new step definition:" }
    [PSCustomObject]@{ Name = 'Ordinary trace then skipped'; Outcome = 'Failed'; Message = $plainMsg; StdOut = "Then the mutation sentinel expectation must fail scenario-0025`n-> undefined: No matching step definition found for the step. Use the following code to create one:`n-> skipped because of previous errors" }
)
Assert-Equal 'ordinary undefined form is caught (done lines before sentinel do not defeat)' $true (Test-TrxKilled -Results $plainSamples -Name 'Ordinary trace' -SentinelText 'the mutation sentinel expectation must fail scenario-0020')
Assert-Equal 'ordinary form printed by a step that then throws is not caught' $false (Test-TrxKilled -Results $plainSamples -Name 'Printed ordinary then threw' -SentinelText 'the mutation sentinel expectation must fail scenario-0021')
Assert-Equal 'scope form printed by a step that then throws is not caught' $false (Test-TrxKilled -Results $plainSamples -Name 'Printed scope form then threw' -SentinelText 'the mutation sentinel expectation must fail scenario-0022')
Assert-Equal 'ordinary form followed by a done line is not caught' $false (Test-TrxKilled -Results $plainSamples -Name 'Ordinary trace then done' -SentinelText 'the mutation sentinel expectation must fail scenario-0023')
Assert-Equal 'undefined Change-scope line alone is not caught' $false (Test-TrxKilled -Results $plainSamples -Name 'Change scope alone' -SentinelText 'the mutation sentinel expectation must fail scenario-0024')
Assert-Equal 'ordinary form followed by skipped lines is caught' $true (Test-TrxKilled -Results $plainSamples -Name 'Ordinary trace then skipped' -SentinelText 'the mutation sentinel expectation must fail scenario-0025')

Write-Host ''
Write-Host 'Case-sensitive TRX matching, case-insensitive duplicate counting:'
$caseSamples = @(
    [PSCustomObject]@{ Name = 'Foo'; Outcome = 'Passed'; Message = ''; Output = '' }
    [PSCustomObject]@{ Name = 'foo'; Outcome = 'Failed'; Message = 'the mutation sentinel expectation must fail scenario-0009'; Output = '' }
    [PSCustomObject]@{ Name = 'Outline scenario(total: 100)'; Outcome = 'Passed'; Message = ''; Output = '' }
)
Assert-Equal 'case-only pair: Foo matches only Foo' 1 @(Get-TrxResultsForScenario -Results $caseSamples -Name 'Foo').Count
Assert-Equal 'case-only pair: foo matches only foo' 1 @(Get-TrxResultsForScenario -Results $caseSamples -Name 'foo').Count
Assert-Equal 'case-only pair: Foo baseline is the Passed Foo only' $true (Test-TrxBaselinePassed -Results $caseSamples -Name 'Foo')
Assert-Equal 'case-only pair: foo baseline is not Foo Passed result' $false (Test-TrxBaselinePassed -Results $caseSamples -Name 'foo')
Assert-Equal 'outline name with different case does not match' 0 @(Get-TrxResultsForScenario -Results $caseSamples -Name 'outline scenario').Count
Assert-Equal 'outline name with exact case still matches' 1 @(Get-TrxResultsForScenario -Results $caseSamples -Name 'Outline scenario').Count
$nameCounts = Get-ScenarioNameCounts -Names @('Foo', 'foo', 'Bar')
Assert-Equal 'case-only pair counted as duplicates for Foo' 2 $nameCounts['Foo']
Assert-Equal 'case-only pair counted as duplicates for foo' 2 $nameCounts['foo']
Assert-Equal 'unique name counted once' 1 $nameCounts['Bar']

$trxDir = Join-Path ([System.IO.Path]::GetTempPath()) ("10wh-trx-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force $trxDir | Out-Null
try {
    $trxPath = Join-Path $trxDir 'sample.trx'
    @'
<?xml version="1.0" encoding="utf-8"?>
<TestRun xmlns="http://microsoft.com/schemas/VisualStudio/TeamTest/2010">
  <Results>
    <UnitTestResult testName="Foo" outcome="Passed"><Output><StdOut>ok</StdOut></Output></UnitTestResult>
    <UnitTestResult testName="Killed scenario" outcome="Failed"><Output><ErrorInfo><Message>Reqnroll.xUnit.ReqnrollPlugin.XUnitPendingStepException : Test pending: No matching step definition found for one or more steps.</Message></ErrorInfo><StdOut>Then the mutation sentinel expectation must fail scenario-0003&#10;-> No matching step definition found for the step. There are matching step definitions, but none of them have matching scope for this step: WeakSteps.Any().&#10;-> undefined: Change the scope or use the following code to create a new step definition:</StdOut></Output></UnitTestResult>
  </Results>
</TestRun>
'@ | Set-Content -LiteralPath $trxPath -Encoding UTF8
    $read = @(Read-TrxResults -Path $trxPath)
    Assert-Equal 'TRX results read' 2 $read.Count
    Assert-Equal 'TRX first name' 'Foo' $read[0].Name
    Assert-Equal 'TRX message read' 'Reqnroll.xUnit.ReqnrollPlugin.XUnitPendingStepException : Test pending: No matching step definition found for one or more steps.' $read[1].Message
    Assert-Equal 'real TRX result is proven killed' $true (Test-TrxKilled -Results $read -Name 'Killed scenario' -SentinelText 'the mutation sentinel expectation must fail scenario-0003')
    $emptyPath = Join-Path $trxDir 'empty.trx'; Set-Content -LiteralPath $emptyPath -Value '' -NoNewline -Encoding UTF8; Assert-Equal 'empty TRX reads as null' $true ($null -eq (Read-TrxResults -Path $emptyPath))
    $whitePath = Join-Path $trxDir 'white.trx'; Set-Content -LiteralPath $whitePath -Value "  `r`n " -NoNewline -Encoding UTF8; Assert-Equal 'white-space TRX reads as null' $true ($null -eq (Read-TrxResults -Path $whitePath))
    $badPath = Join-Path $trxDir 'bad.trx'; Set-Content -LiteralPath $badPath -Value 'this is not xml' -Encoding UTF8
    Assert-Equal 'unreadable TRX reads as null' $true ($null -eq (Read-TrxResults -Path $badPath))
    Assert-Equal 'missing TRX reads as null' $true ($null -eq (Read-TrxResults -Path (Join-Path $trxDir 'absent.trx')))
}
finally {
    Remove-Item -LiteralPath $trxDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($failures -gt 0) {
    Write-Host "$failures of $checks checks FAILED." -ForegroundColor Red
    exit 1
}

Write-Host "All $checks checks passed." -ForegroundColor Green
exit 0
