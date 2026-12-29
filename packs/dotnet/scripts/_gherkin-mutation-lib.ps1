#!/usr/bin/env pwsh
# Pure functions for run-gherkin-mutation.ps1, extracted so Test-GherkinMutation.ps1
# can exercise them without a Reqnroll project or a build.
# Dot-source after _gate-common.ps1:  . (Join-Path $PSScriptRoot '_gherkin-mutation-lib.ps1')

function Get-ScenarioLineRanges {
    param([string[]]$Lines)

    $ranges = @()
    $start = -1
    $name = ''

    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]

        if ($line -match '^\s*Scenario(?:\s+Outline)?:\s*(.+)') {
            if ($start -ge 0) {
                $ranges += [PSCustomObject]@{ Name = $name; Start = $start; End = $i - 1 }
            }

            $name = $Matches[1].Trim()
            $start = $i
        }
    }

    if ($start -ge 0) {
        $ranges += [PSCustomObject]@{ Name = $name; Start = $start; End = $Lines.Count - 1 }
    }

    return $ranges
}

function Get-MutationSentinelText {
    <# One sentinel per scenario, so a failure in a batched run can be attributed
       to the scenario that caused it. Zero-padded: scenario-0001 is not a
       substring of scenario-0010. #>
    param([int]$Index)

    return ('the mutation sentinel expectation must fail scenario-{0:0000}' -f $Index)
}

function Get-MutatedLines {
    param(
        [string[]]$Lines,
        [string]$SentinelText = 'the mutation sentinel expectation must fail'
    )

    $result = @()
    $mutatedThen = $false

    foreach ($line in $Lines) {
        if (-not $mutatedThen -and $line -match '^\s*Then\s+') {
            $result += "    Then $SentinelText"
            $mutatedThen = $true
        }
        else {
            $result += $line
        }
    }

    if (-not $mutatedThen) {
        $result += "    Then $SentinelText"
    }

    return $result
}

function Get-MutatedFileLines {
    <#
      Both slice ends need guarding: 0..-1 is @(0, -1) (first AND last element,
      not an empty slice) and (Count)..(Count-1) is a descending range whose
      first index is out of bounds. A scenario at line 0 or ending at EOF hits
      one each - i.e. the last scenario of every feature file.
    #>
    param(
        [string[]]$Lines,
        [int]$Start,
        [int]$End,
        [string[]]$MutatedScenario
    )

    $head = @()
    if ($Start -gt 0) {
        $head = @($Lines[0..($Start - 1)])
    }

    $tail = @()
    if ($End -lt $Lines.Count - 1) {
        $tail = @($Lines[($End + 1)..($Lines.Count - 1)])
    }

    return @($head + $MutatedScenario + $tail)
}

function Get-BatchMutatedFileLines {
    <# Applies several scenario mutations to one file's lines. Mutations carry
       Start/End (into the original lines) and MutatedScenario. Applied in
       descending Start order so an appended sentinel (no Then) in a later
       scenario cannot shift the ranges of an earlier one. #>
    param(
        [string[]]$Lines,
        [object[]]$Mutations
    )

    $result = @($Lines)
    foreach ($mutation in @($Mutations | Sort-Object Start -Descending)) {
        $result = Get-MutatedFileLines -Lines $result -Start $mutation.Start -End $mutation.End -MutatedScenario $mutation.MutatedScenario
    }

    return @($result)
}

function Get-FilterChunkGroups {
    <# Like Get-FilterChunks, but each chunk also carries the Items (aligned
       parallel to Filters) that went into it, so the caller can attribute a
       chunk-level outcome - a failed `dotnet test` exit code, a "no test
       matches" message - to exactly the scenarios in that chunk. #>
    param(
        [string[]]$Filters,
        [object[]]$Items = @(),
        [int]$MaxCharacters = 6000
    )

    $groups = @()
    $current = ''
    $currentItems = @()
    foreach ($index in 0..(@($Filters).Count - 1)) {
        if ($index -lt 0 -or $Filters.Count -eq 0) { break }
        $filter = $Filters[$index]
        $item = if ($index -lt @($Items).Count) { $Items[$index] } else { $null }
        if ($current -eq '') {
            $current = $filter
            $currentItems = @($item)
        }
        elseif ($current.Length + 1 + $filter.Length -le $MaxCharacters) {
            $current = "$current|$filter"
            $currentItems += $item
        }
        else {
            $groups += [PSCustomObject]@{ Filter = $current; Items = @($currentItems) }
            $current = $filter
            $currentItems = @($item)
        }
    }

    if ($current -ne '') {
        $groups += [PSCustomObject]@{ Filter = $current; Items = @($currentItems) }
    }
    return $groups
}

function Get-FilterChunks {
    <# Joins --filter values with '|' into chunks of at most MaxCharacters, so
       the command line stays bounded however many scenarios there are. A
       single filter longer than the limit is emitted alone: it cannot be
       split without changing which tests it selects. #>
    param(
        [string[]]$Filters,
        [int]$MaxCharacters = 6000
    )

    return @((Get-FilterChunkGroups -Filters $Filters -MaxCharacters $MaxCharacters) | ForEach-Object { $_.Filter })
}

function Get-ScenarioNameCounts {
    <# Counts scenario names without case: a plain PowerShell hashtable is
       case-insensitive, so 'Foo' and 'foo' share one entry and both count
       as duplicates. Duplicates are always unclear in the batch baseline
       even though TRX matching below is ordinal (case-sensitive). #>
    param([string[]]$Names)

    $counts = @{}
    foreach ($name in @($Names)) {
        if (-not $counts.ContainsKey($name)) { $counts[$name] = 0 }
        $counts[$name]++
    }
    return $counts
}

function Read-TrxResults {
    <# Reads UnitTestResult elements from a TRX file as Name/Outcome/Message/
       StdOut/Output objects (StdOut is Output/StdOut only). Returns $null when the file is missing, empty or unreadable -
       the caller must treat that as "no evidence", never as a pass. Element
       lookup by local-name so the TRX default namespace does not matter. #>
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $null }

    try {
        $raw = Get-Content -LiteralPath $Path -Raw
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $xml = [xml]$raw
    }
    catch {
        return $null
    }
    $results = @()
    foreach ($node in @($xml.SelectNodes("//*[local-name()='UnitTestResult']"))) {
        $messageNode = $node.SelectSingleNode("*[local-name()='Output']/*[local-name()='ErrorInfo']/*[local-name()='Message']")
        $message = if ($messageNode) { $messageNode.InnerText } else { '' }
        $stdOutNode = $node.SelectSingleNode("*[local-name()='Output']/*[local-name()='StdOut']")
        $stdOut = if ($stdOutNode) { $stdOutNode.InnerText } else { '' }
        $outputNode = $node.SelectSingleNode("*[local-name()='Output']")
        $output = if ($outputNode) { $outputNode.InnerText } else { '' }
        $results += [PSCustomObject]@{
            Name    = $node.GetAttribute('testName')
            Outcome = $node.GetAttribute('outcome')
            Message = $message
            StdOut  = $stdOut
            Output  = $output
        }
    }

    return $results
}

function Get-TrxResultsForScenario {
    <# Strict, ordinal match: display name equal to the scenario name, or the
       name followed by '(' for Scenario Outline rows. A substring match would
       credit 'Foo' with the result of 'Foo bar', and a case-insensitive match
       would credit 'Foo' with the result of 'foo' - both must not match. #>
    param(
        $Results,
        [string]$Name
    )

    if ($null -eq $Results) { return @() }
    return @($Results | Where-Object {
        $_.Name -ceq $Name -or $_.Name.StartsWith("$Name(", [StringComparison]::Ordinal)
    })
}

function Test-TrxBaselinePassed {
    <# A scenario passes the batch baseline only with at least one matched
       result and every matched result Passed. #>
    param(
        $Results,
        [string]$Name
    )

    $matched = @(Get-TrxResultsForScenario -Results $Results -Name $Name)
    if ($matched.Count -eq 0) { return $false }
    return (@($matched | Where-Object { $_.Outcome -ne 'Passed' }).Count -eq 0)
}

function Test-TrxKilled {
    <# Killed in the batch only with proof: a Failed result for this scenario
       where BOTH evidence lines agree the sentinel step itself was undefined:
       in StdOut only, exactly one whole trimmed line 'Then <sentinel text>'
       is directly followed by that trace, AND the failure message contains
       'No matching step definition found'. A faked exception repeats it. Either
       line alone is not proof: a binding that accepts any text can throw ('-> error:')
       only because another scenario in the same batch failed earlier, and an
       ignored undefined step can leave the undefined trace in the output while
       the failure message is a hook that threw because an earlier scenario
       ran. That a step is undefined does not depend on other scenarios, so
       only the undefined marker step proves the kill; a sentinel line followed
       by '-> skipped ...', '-> done: ...', '-> error:', anything else, or no
       trace line at all goes to the one-by-one path. Ordinal compare;
       CRLF and LF handled by splitting on either.
       The accepted trace line directly after the sentinel is either real form
       Reqnroll prints for an undefined step, compared case-sensitively from
       the start of the line: '-> No matching step definition found' (a similar
       step exists in another scope) or '-> undefined: No matching step
       definition found' (no similar step exists). A step can print such a line
       itself and then throw, so any later '-> error:' or '-> done:' line in
       the same StdOut also defeats the proof; a genuine undefined step never
       has one (the sentinel replaces a Then; later steps print as skipped).
       Anything else goes to the one-by-one path. #>
    param(
        $Results,
        [string]$Name,
        [string]$SentinelText
    )

    foreach ($result in @(Get-TrxResultsForScenario -Results $Results -Name $Name)) {
        if ($result.Outcome -ne 'Failed') { continue }
        if ($result.Message.IndexOf('No matching step definition found', [StringComparison]::Ordinal) -lt 0) { continue }
        $lines = @([string]$result.StdOut -split "`r`n|`n|`r")
        if (@($lines | Where-Object { $_.Trim() -ceq "Then $SentinelText" }).Count -ne 1) { continue }
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i].Trim() -cne "Then $SentinelText") { continue }
            if ($i + 1 -ge $lines.Count) { continue }
            $trace = $lines[$i + 1]
            $isUndefinedTrace = $trace.StartsWith('-> No matching step definition found', [StringComparison]::Ordinal) -or
                $trace.StartsWith('-> undefined: No matching step definition found', [StringComparison]::Ordinal)
            if (-not $isUndefinedTrace) { continue }
            $defeated = $false
            for ($j = $i + 1; $j -lt $lines.Count; $j++) {
                if ($lines[$j].StartsWith('-> error:', [StringComparison]::Ordinal) -or
                    $lines[$j].StartsWith('-> done:', [StringComparison]::Ordinal)) {
                    $defeated = $true
                    break
                }
            }
            if (-not $defeated) { return $true }
        }
    }

    return $false
}

function ConvertTo-VsTestFilterValue {
    <#
      Escapes characters with syntactic meaning in a VSTest --filter value:
      \ ( ) & | = ! ~
    #>
    param([string]$Value)

    return $Value -replace '([\\()&|=!~])', '\$1'
}
