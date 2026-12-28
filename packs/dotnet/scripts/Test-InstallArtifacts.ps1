#!/usr/bin/env pwsh
# Proves what install.ps1 writes into a target repo's own files.
#
# Two artifacts, one failure mode. CLAUDE.md carries the @imports that are the
# ONLY route by which Claude Code reaches the rules in .cursor/rules, and
# constitution.md is the project law that /implement reads. Getting either wrong
# is silent: rules simply stop arriving, and nothing reports it.
#
# Runs the REAL install.ps1 against throwaway repos and asserts file CONTENT.
# install.ps1 exits 0 whether it wrote, appended, or skipped, so an exit-code
# assertion would pass in every branch and prove nothing.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$harnessRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
$installer = Join-Path $harnessRoot 'install.ps1'
$adapter = Join-Path $harnessRoot 'adapters/claude/CLAUDE.md'
$skillsSource = Join-Path $harnessRoot 'skills'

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

function New-TargetRepo {
    # [string[]] on the content parameters: an array bound to [string] is joined
    # into one space-separated line, producing a file that passes assertions for
    # entirely the wrong reason.
    param([string[]]$ClaudeMd, [switch]$WithSpecify, [string[]]$Csproj, [string[]]$AgentsMd)

    $repo = Join-Path ([System.IO.Path]::GetTempPath()) ("harness-artifacts-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $repo -Force | Out-Null

    if ($null -ne $ClaudeMd) {
        Set-Content -LiteralPath (Join-Path $repo 'CLAUDE.md') -Value $ClaudeMd -Encoding UTF8
    }
    if ($WithSpecify) {
        New-Item -ItemType Directory -Path (Join-Path $repo '.specify') -Force | Out-Null
    }
    if ($null -ne $Csproj) {
        Set-Content -LiteralPath (Join-Path $repo 'Sample.csproj') -Value $Csproj -Encoding UTF8
    }
    if ($null -ne $AgentsMd) {
        Set-Content -LiteralPath (Join-Path $repo 'AGENTS.md') -Value $AgentsMd -Encoding UTF8
    }
    return $repo
}

function Get-SettingsHookCommands {
    param([string]$Path)
    $list = [System.Collections.Generic.List[string]]::new()
    if (-not (Test-Path -LiteralPath $Path)) { return $list }
    $doc = [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json
    $walk = {
        param($Node)
        if ($null -eq $Node -or $Node -is [string]) { return }
        if ($Node -is [System.Collections.IEnumerable]) {
            foreach ($item in $Node) { & $walk $item }
            return
        }
        foreach ($prop in $Node.PSObject.Properties) {
            if ($prop.Name -eq 'command' -and $prop.Value -is [string]) { $list.Add([string]$prop.Value) }
            elseif ($prop.Value -isnot [string]) { & $walk $prop.Value }
        }
    }
    & $walk $doc
    return $list
}

function Invoke-Install {
    param([string]$Repo, [string]$Platform)
    if ($Platform) {
        & pwsh -NoProfile -File $installer $Repo -Platform $Platform *>&1 | Out-String
    }
    else {
        & pwsh -NoProfile -File $installer $Repo *>&1 | Out-String
    }
}

Write-Host ''
Write-Host 'install.ps1 target-repo artifacts'
Write-Host ''

$repos = @()
$expectedImports = @(Get-Content -LiteralPath $adapter | Where-Object { $_ -match '^@\.cursor/rules/' }).Count

try {
    Assert-That 'adapter declares the always-on rule imports' `
        ($expectedImports -gt 0) `
        "no @.cursor/rules/ imports found in $adapter"

    # ── Proof that get-task.ps1 ships ────────────────────────────────────────
    $repo = New-TargetRepo
    $repos += $repo
    Invoke-Install -Repo $repo | Out-Null
    Assert-That 'get-task.ps1 is installed into scripts/' `
        (Test-Path (Join-Path $repo 'scripts/get-task.ps1'))
    Assert-That 'github-workflow.mdc is installed into .cursor/rules/' `
        (Test-Path (Join-Path $repo '.cursor/rules/github-workflow.mdc'))
    Assert-That 'required artifacts exist' `
        ((Test-Path (Join-Path $repo 'AGENTS.md')) -and 
         (Test-Path (Join-Path $repo 'CLAUDE.md')) -and 
         (Test-Path (Join-Path $repo 'harness.yml')))

    # ── CLAUDE.md: absent ────────────────────────────────────────────────────
    $repo = New-TargetRepo
    $repos += $repo
    Invoke-Install -Repo $repo | Out-Null
    $claude = Get-Content -LiteralPath (Join-Path $repo 'CLAUDE.md') -Raw
    $agents = Get-Content -LiteralPath (Join-Path $repo 'AGENTS.md') -Raw

    Assert-That 'CLAUDE.md includes C#-only review refusal' ($claude -match 'out of scope for this skill')
    Assert-That 'CLAUDE.md includes evidence threshold' ($claude -match 'Report findings meeting the evidence threshold, up to 15')
    Assert-That 'AGENTS.md includes C#-only review refusal' ($agents -match 'out of scope for this skill')
    Assert-That 'AGENTS.md includes evidence threshold' ($agents -match 'Report findings meeting the evidence threshold, up to 15')

    # ── Generated named agents: all hosts, native syntax ────────────────────
    $expectedAgentNames = @(Get-ChildItem -LiteralPath (Join-Path $harnessRoot '.claude/agents') `
        -File -Filter '*.md' | ForEach-Object { $_.BaseName } | Sort-Object)
    $claudeAgentNames = @(Get-ChildItem -LiteralPath (Join-Path $repo '.claude/agents') `
        -File -Filter '*.md' | ForEach-Object { $_.BaseName } | Sort-Object)
    $cursorAgentNames = @(Get-ChildItem -LiteralPath (Join-Path $repo '.cursor/agents') `
        -File -Filter '*.md' | ForEach-Object { $_.BaseName } | Sort-Object)
    $codexAgentNames = @(Get-ChildItem -LiteralPath (Join-Path $repo '.codex/agents') `
        -File -Filter '*.toml' | ForEach-Object { $_.BaseName } | Sort-Object)

    Assert-That 'all seven canonical agent names reach Claude Code' `
        (($expectedAgentNames -join ',') -eq ($claudeAgentNames -join ','))
    Assert-That 'all seven canonical agent names reach Cursor' `
        (($expectedAgentNames -join ',') -eq ($cursorAgentNames -join ','))
    Assert-That 'all seven canonical agent names reach Codex' `
        (($expectedAgentNames -join ',') -eq ($codexAgentNames -join ','))

    foreach ($agentName in $expectedAgentNames) {
        $sourceAgent = Get-Content -LiteralPath (Join-Path $harnessRoot ".claude/agents/$agentName.md")
        $tier = (($sourceAgent | Where-Object { $_ -match '^tier: ' } | Select-Object -First 1) -replace '^tier:\s*', '')
        $claudeRendered = Get-Content -LiteralPath (Join-Path $repo ".claude/agents/$agentName.md") -Raw
        $cursorRendered = Get-Content -LiteralPath (Join-Path $repo ".cursor/agents/$agentName.md") -Raw
        $codexRendered = Get-Content -LiteralPath (Join-Path $repo ".codex/agents/$agentName.toml") -Raw
        $matchesTier = if ($tier -eq 'fast') {
            ($claudeRendered -match '(?m)^model: claude-haiku-4-5-20251001$') -and
            ($cursorRendered -match '(?m)^model: gpt-5\.6-luna\[effort=low\]$') -and
            ($codexRendered -match '(?m)^model = "gpt-5\.6-terra"$')
        }
        else {
            ($claudeRendered -notmatch '(?m)^model:') -and
            ($cursorRendered -match '(?m)^model: inherit$') -and
            ($codexRendered -notmatch '(?m)^model =')
        }
        Assert-That "tier '$tier' renders on every host for $agentName" $matchesTier
    }

    $claudeFast = Get-Content -LiteralPath (Join-Path $repo '.claude/agents/gate-runner.md') -Raw
    $cursorFast = Get-Content -LiteralPath (Join-Path $repo '.cursor/agents/gate-runner.md') -Raw
    $codexFast = Get-Content -LiteralPath (Join-Path $repo '.codex/agents/gate-runner.toml') -Raw
    Assert-That 'fast tier renders Claude model, effort, and plan permission' `
        (($claudeFast -match '(?m)^model: claude-haiku-4-5-20251001$') -and
         ($claudeFast -match '(?m)^effort: low$') -and
         ($claudeFast -match '(?m)^permissionMode: plan$'))
    Assert-That 'fast tier renders Cursor combined model syntax and readonly' `
        (($cursorFast -match '(?m)^model: gpt-5\.6-luna\[effort=low\]$') -and
         ($cursorFast -match '(?m)^readonly: true$'))
    Assert-That 'fast tier renders Codex model, effort, and sandbox' `
        (($codexFast -match '(?m)^model = "gpt-5\.6-terra"$') -and
         ($codexFast -match '(?m)^model_reasoning_effort = "low"$') -and
         ($codexFast -match '(?m)^sandbox_mode = "read-only"$'))

    $claudeBalanced = Get-Content -LiteralPath (Join-Path $repo '.claude/agents/code-reviewer.md') -Raw
    $cursorBalanced = Get-Content -LiteralPath (Join-Path $repo '.cursor/agents/code-reviewer.md') -Raw
    $codexBalanced = Get-Content -LiteralPath (Join-Path $repo '.codex/agents/code-reviewer.toml') -Raw
    Assert-That 'balanced Claude profile omits inherited model and effort' `
        (($claudeBalanced -notmatch '(?m)^(?:model|effort):') -and
         ($claudeBalanced -match '(?m)^permissionMode: plan$'))
    Assert-That 'balanced Cursor profile renders model inherit without effort' `
        (($cursorBalanced -match '(?m)^model: inherit$') -and
         ($cursorBalanced -notmatch '\[effort='))
    Assert-That 'balanced Codex profile omits inherited model and effort' `
        (($codexBalanced -notmatch '(?m)^model =') -and
         ($codexBalanced -notmatch '(?m)^model_reasoning_effort ='))

    $claudeWritable = Get-Content -LiteralPath (Join-Path $repo '.claude/agents/edit-applier.md') -Raw
    $cursorWritable = Get-Content -LiteralPath (Join-Path $repo '.cursor/agents/edit-applier.md') -Raw
    $codexWritable = Get-Content -LiteralPath (Join-Path $repo '.codex/agents/edit-applier.toml') -Raw
    Assert-That 'writable agents do not receive read-only host controls' `
        (($claudeWritable -notmatch '(?m)^permissionMode:') -and
         ($cursorWritable -match '(?m)^readonly: false$') -and
         ($codexWritable -notmatch '(?m)^sandbox_mode ='))
    Assert-That 'every generated profile carries a harness ownership marker' `
        (($claudeFast -match '(?m)^harnessGenerated: true$') -and
         ($cursorFast -match '(?m)^harnessGenerated: true$') -and
         ($codexFast -match '(?m)^# dotnet-agent-harness: generated agent$'))

    $codexTestWriter = Get-Content -LiteralPath (Join-Path $repo '.codex/agents/test-writer.toml') -Raw
    Assert-That 'Codex agent instructions adapt slash-style skill references' `
        (($codexTestWriter -match '\$convention-learner') -and
         ($codexTestWriter -notmatch '/convention-learner'))
    $agentSkillNames = @(Get-ChildItem -LiteralPath $skillsSource -Directory | ForEach-Object { [regex]::Escape($_.Name) })
    $agentSkillPattern = $agentSkillNames -join '|'
    $legacyCodexAgentRefs = @(Get-ChildItem -LiteralPath (Join-Path $repo '.codex/agents') -File -Filter '*.toml' |
        Select-String -Pattern ('(?<![A-Za-z0-9._-])/(?:' + $agentSkillPattern + '|speckit-[A-Za-z0-9-]+)(?=$|[^A-Za-z0-9_-])'))
    Assert-That 'no slash-style skill invocation survives in any Codex agent field' `
        ($legacyCodexAgentRefs.Count -eq 0) `
        (($legacyCodexAgentRefs | ForEach-Object { "$($_.Path):$($_.LineNumber)" }) -join ', ')

    $claudePipelineDir = Join-Path $repo '.claude/rules/pipeline'
    $claudePipelineFiles = @()
    if (Test-Path -LiteralPath $claudePipelineDir) {
        $claudePipelineFiles = @(Get-ChildItem -LiteralPath $claudePipelineDir -File -Force)
    }
    $expectedScopedPipelineFiles = @(
        'architect-gate.mdc'
        'coding-conventions.mdc'
        'cyclomatic-complexity.mdc'
        'github-workflow.mdc'
        'jetbrains-inspections.mdc'
        'readme-maintenance.mdc'
        'refactor-gate.mdc'
        'roslyn-analyzers.mdc'
    )
    $csGlobPipelineFiles = @(
        'coding-conventions.mdc'
        'cyclomatic-complexity.mdc'
        'jetbrains-inspections.mdc'
        'refactor-gate.mdc'
        'roslyn-analyzers.mdc'
    )
    $skillLoadPipelineFiles = @(
        'architect-gate.mdc'
        'github-workflow.mdc'
        'readme-maintenance.mdc'
    )
    $actualScopedPipelineNames = @($claudePipelineFiles | ForEach-Object { $_.Name })
    $missingPipelineFiles = @($expectedScopedPipelineFiles | Where-Object { $_ -notin $actualScopedPipelineNames })
    $surplusPipelineFiles = @($actualScopedPipelineNames | Where-Object { $_ -notin $expectedScopedPipelineFiles })
    $pipelineNameDiff = @()
    if ($missingPipelineFiles.Count -gt 0) { $pipelineNameDiff += "missing: $($missingPipelineFiles -join ', ')" }
    if ($surplusPipelineFiles.Count -gt 0) { $pipelineNameDiff += "surplus: $($surplusPipelineFiles -join ', ')" }
    Assert-That '.claude/rules/pipeline contains the exact 8 scoped rule filenames' `
        (($missingPipelineFiles.Count -eq 0) -and ($surplusPipelineFiles.Count -eq 0)) `
        ($pipelineNameDiff -join '; ')
    $allAlwaysApplyFalse = $true
    foreach ($pipelineFile in $claudePipelineFiles) {
        $pipelineRaw = Get-Content -LiteralPath $pipelineFile.FullName -Raw
        if ($pipelineRaw -notmatch '(?m)^alwaysApply:\s*false\s*$') {
            $allAlwaysApplyFalse = $false
        }
    }
    Assert-That 'every .claude/rules/pipeline file is alwaysApply: false' `
        (($claudePipelineFiles.Count -eq 8) -and $allAlwaysApplyFalse) `
        'copied files must be the alwaysApply: false pipeline rules'
    $csGlobMismatch = @()
    foreach ($name in $csGlobPipelineFiles) {
        $globPath = Join-Path $claudePipelineDir $name
        if (-not (Test-Path -LiteralPath $globPath)) {
            $csGlobMismatch += "${name}: missing"
            continue
        }
        $pipelineRaw = Get-Content -LiteralPath $globPath -Raw
        $hasQuotedCsGlob = $pipelineRaw -match '(?m)^globs:[ \t]*"\*\*/\*\.cs"[ \t]*$'
        $hasQuotedCsPaths = $pipelineRaw -match '(?m)^paths:[ \t]*\r?\n[ \t]*-[ \t]*"\*\*/\*\.cs"[ \t]*$'
        if (-not $hasQuotedCsGlob -or -not $hasQuotedCsPaths) {
            $reasons = @()
            if (-not $hasQuotedCsGlob) { $reasons += 'missing globs: "**/*.cs"' }
            if (-not $hasQuotedCsPaths) { $reasons += 'missing paths: - "**/*.cs"' }
            $csGlobMismatch += "${name}: $($reasons -join ', ')"
        }
    }
    Assert-That 'five .claude/rules/pipeline glob files carry globs: and paths: "**/*.cs"' `
        ($csGlobMismatch.Count -eq 0) `
        ($csGlobMismatch -join '; ')
    $skillLoadMismatch = @()
    foreach ($name in $skillLoadPipelineFiles) {
        $skillPath = Join-Path $claudePipelineDir $name
        if (-not (Test-Path -LiteralPath $skillPath)) {
            $skillLoadMismatch += "${name}: missing"
            continue
        }
        $pipelineRaw = Get-Content -LiteralPath $skillPath -Raw
        $hasGlobsKey = $pipelineRaw -match '(?m)^globs:'
        $hasPathsKey = $pipelineRaw -match '(?m)^paths:'
        if ($hasGlobsKey -or $hasPathsKey) {
            $unexpected = @()
            if ($hasGlobsKey) { $unexpected += 'globs:' }
            if ($hasPathsKey) { $unexpected += 'paths:' }
            $skillLoadMismatch += "${name}: unexpected $($unexpected -join ', ')"
        }
    }
    Assert-That 'three .claude/rules/pipeline skill-load files have neither globs: nor paths:' `
        ($skillLoadMismatch.Count -eq 0) `
        ($skillLoadMismatch -join '; ')

    Assert-That 'absent CLAUDE.md is created with every import' `
        (@([regex]::Matches($claude, '(?m)^@\.cursor/rules/')).Count -eq $expectedImports)

    # ── CLAUDE.md: exists without imports ────────────────────────────────────
    # The case that mattered: both repos that adopted the harness had their own
    # CLAUDE.md, so the imports were never added and NO rule loaded on Claude Code.
    $ownContent = @(
        '# My project'
        ''
        'Some instructions that must survive untouched.'
    )
    $repo = New-TargetRepo -ClaudeMd $ownContent
    $repos += $repo
    $output = Invoke-Install -Repo $repo
    $claude = Get-Content -LiteralPath (Join-Path $repo 'CLAUDE.md') -Raw

    Assert-That 'existing CLAUDE.md gains every import' `
        (@([regex]::Matches($claude, '(?m)^@\.cursor/rules/')).Count -eq $expectedImports) `
        'without these, Claude Code loads no harness rules at all and says nothing'
    Assert-That 'the repo''s own CLAUDE.md content survives the append' `
        (($claude -match '# My project') -and ($claude -match 'must survive untouched'))
    Assert-That 'appending is reported, not silent' `
        ($output -match 'APPENDED')
    # Guards the parse: a heading rename in the adapter would otherwise append
    # prose with no imports, which looks like success.
    Assert-That 'the appended block carries the do-not-delete-.cursor warning' `
        ($claude -match 'do not delete') `
        'the section parse picked up the wrong content'

    # ── CLAUDE.md: exists with imports (re-install) ──────────────────────────
    $before = Get-Content -LiteralPath (Join-Path $repo 'CLAUDE.md') -Raw
    $output = Invoke-Install -Repo $repo
    $after = Get-Content -LiteralPath (Join-Path $repo 'CLAUDE.md') -Raw

    Assert-That 'a second install does not append the imports twice' `
        ($before -ceq $after) `
        'the idempotency check failed; every re-install would stack another copy'
    Assert-That 'the no-op is reported as SKIPPED' `
        ($output -match 'SKIPPED')

    # ── Constitution: rendered when absent ───────────────────────────────────
    $repo = New-TargetRepo -WithSpecify -Csproj @(
        '<Project Sdk="Microsoft.NET.Sdk">'
        '  <PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup>'
        '</Project>'
    )
    $repos += $repo
    $output = Invoke-Install -Repo $repo
    $constitutionPath = Join-Path $repo '.specify/memory/constitution.md'

    Assert-That 'constitution is rendered when .specify exists and it does not' `
        (Test-Path $constitutionPath)

    if (Test-Path $constitutionPath) {
        $constitution = Get-Content -LiteralPath $constitutionPath -Raw
        Assert-That 'no placeholders survive rendering' `
            ($constitution -notmatch '\{\{') `
            'an unsubstituted {{PLACEHOLDER}} shipped into the project law'
        Assert-That 'the detected target framework is used' `
            ($constitution -match '\.NET 10') `
            'TargetFramework net10.0 was declared but not picked up'
        Assert-That 'the rendered name comes from the repo' `
            ($constitution -match [regex]::Escape((Split-Path $repo -Leaf)))
        Assert-That 'the chosen framework is reported, not applied silently' `
            ($output -match 'RENDERED')
    }

    # ── Constitution: never overwritten ──────────────────────────────────────
    # Guarded on the directory rather than assuming the render happened: when it
    # did not, writing here would throw and abandon every assertion below it. A
    # test that dies mid-run reports less than one that fails.
    $memoryDir = Split-Path $constitutionPath -Parent
    New-Item -ItemType Directory -Path $memoryDir -Force | Out-Null

    $mine = @('# My constitution', '', 'Article I. This must not be touched.')
    Set-Content -LiteralPath $constitutionPath -Value $mine -Encoding UTF8
    $before = Get-Content -LiteralPath $constitutionPath -Raw
    $output = Invoke-Install -Repo $repo
    $after = Get-Content -LiteralPath $constitutionPath -Raw

    Assert-That 'an existing constitution is left byte-identical' `
        ($before -ceq $after) `
        'the project''s own law was overwritten by a template'

    # ── Constitution: no .specify ────────────────────────────────────────────
    $repo = New-TargetRepo
    $repos += $repo
    $output = Invoke-Install -Repo $repo

    Assert-That 'no constitution is invented without .specify' `
        (-not (Test-Path (Join-Path $repo '.specify/memory/constitution.md'))) `
        'specify init would overwrite a directory created here'
    Assert-That 'the missing .specify is reported as PENDING' `
        ($output -match 'PENDING')

    # ── Offered templates ────────────────────────────────────────────────────
    Assert-That 'shipped-but-not-installed templates are surfaced' `
        (($output -match 'codeql\.yml') -and ($output -match 'AVAILABLE')) `
        'a template nothing mentions is a template nobody finds'
    # Anchored to the new sentence, not a bare '-All': the reconcile footer has
    # always printed an -All command, so a loose match would pass against an
    # installer that never gained this hint at all.
    Assert-That 'the baseline hint is printed' `
        ($output -match 'Run them once with -All to get a baseline') `
        'the first no-arg gate run passes having checked nothing; say so'

    # ── Codex adapter: AGENTS.md absent ──────────────────────────────────────
    # AGENTS.md is a self-contained distillation, not a pointer list: Codex has no
    # @import, so if the file does not arrive intact the conventions do not arrive
    # at all - and, as with CLAUDE.md, nothing reports it.
    $repo = New-TargetRepo
    $repos += $repo
    $output = Invoke-Install -Repo $repo
    $agentsPath = Join-Path $repo 'AGENTS.md'

    Assert-That 'absent AGENTS.md is created by the default platform' `
        (Test-Path $agentsPath) `
        'the default is -Platform all; a Codex user gets no conventions without this'

    if (Test-Path $agentsPath) {
        $agents = Get-Content -LiteralPath $agentsPath -Raw
        # Hooks are present, but Codex requires review and trust before they run
        # and exposes no lifecycle event for scanning file reads.
        Assert-That 'AGENTS.md carries the Codex hook trust and file-read limitation' `
            (($agents -match 'reviewed and trusted') -and ($agents -match 'no file-read lifecycle event')) `
            'the user must know both when hooks run and the gap they cannot cover'
        Assert-That 'AGENTS.md carries the gate exit contract' `
            ($agents -match 'Exit 0 = pass, 1 = fail, 2 = SKIPPED')
        Assert-That 'AGENTS.md distils the cost-aware delegation rule in full' `
            (($agents -match 'delegate\s+conclusions; keep required content inline') -and
             ($agents -match 'edit-applier') -and
             ($agents -match 'do not\s+re-brief the cheap agent')) `
            'Codex cannot import delegation.mdc, so a pointer would silently omit the rule'
        Assert-That 'AGENTS.md documents generated Codex named agents' `
            (($agents -match '\.codex/agents/') -and ($agents -match 'seven named profiles'))
        Assert-That 'AGENTS.md freezes loop terms after start and keeps deferred Critical/High as NEEDS FIXES' `
            (($agents -match '(?is)amendment.+?(closing bar|scope).+?new issue') -and
             ($agents -match '(?is)(Critical|High).+?NEEDS FIXES') -and
             ($agents -match '(?is)(READY|PR suggestion)')) `
            'Codex cannot import agent-pipeline.mdc; deferred Critical/High must still block READY'
        Assert-That 'AGENTS.md routes non-bar items to follow-up issues' `
            ($agents -match '(?is)anything else is a follow-up issue, not a finding in this round\.')
        Assert-That 'AGENTS.md uses unqualified Critical/High readiness wording' `
            (($agents -match '(?is)A Critical or High finding') -and
             ($agents -notmatch '(?is)A confirmed Critical or High finding'))
        Assert-That 'rendered AGENTS.md numbers /address-pr-review as list ordinal 11' `
            (($agents -match '(?m)^11\..+/address-pr-review') -and
             ($agents -notmatch '(?m)^9\..+/address-pr-review')) `
            'workflow list is sequential 0..12; /address-pr-review is ordinal 11 (conditional) and must not remain numbered 9 in the Codex adapter copy'
    }

    $renderedClaude = Get-Content -LiteralPath (Join-Path $repo 'CLAUDE.md') -Raw
    Assert-That 'rendered CLAUDE.md contains the agent-pipeline stage-order pointer' `
        ($renderedClaude -match [regex]::Escape('Stage order and gates: see the agent-pipeline rule.')) `
        'Claude adapter must carry the exact pointer ''Stage order and gates: see the agent-pipeline rule.'''

    Assert-That '.codex/config.toml registers both documentation servers' `
        ((Test-Path (Join-Path $repo '.codex/config.toml')) -and
         ((Get-Content -LiteralPath (Join-Path $repo '.codex/config.toml') -Raw) -match 'mcp_servers\.microsoft-learn') -and
         ((Get-Content -LiteralPath (Join-Path $repo '.codex/config.toml') -Raw) -match 'mcp_servers\.context7'))

    $codexHooksPath = Join-Path $repo '.codex/hooks.json'
    $codexHooks = if (Test-Path $codexHooksPath) { Get-Content -LiteralPath $codexHooksPath -Raw } else { '' }
    Assert-That 'the default (-Platform all) installs the Codex hook events and scripts' `
        (($codexHooks -match 'UserPromptSubmit') -and
         ($codexHooks -match 'PreToolUse') -and
         ($codexHooks -match 'PostToolUse') -and
         ($codexHooks -match 'secret-scan\.ps1') -and
         ($codexHooks -match 'guard\.ps1') -and
         ($codexHooks -match 'format-on-edit\.ps1') -and
         ($codexHooks -match 'gate-nudge\.ps1')) `
        'the Codex adapter must wire every shared prompt and tool-use hook'

    $claudeSettingsPath = Join-Path $repo '.claude/settings.json'
    $claudeSettings = if (Test-Path $claudeSettingsPath) { Get-Content -LiteralPath $claudeSettingsPath -Raw } else { '' }
    Assert-That 'installed Claude settings.json wires secret-scan to PreToolUse/Read with ClaudePreTool' `
        (($claudeSettings -match '"matcher":\s*"Read"') -and
         ($claudeSettings -match 'ClaudePreTool')) `
        'Claude PreToolUse/Read hook must carry the ClaudePreTool output contract'

    # ── Claude quick-allow wiring: fresh, upgrade, user-edited ───────────────
    # quick-allow.sh is sourced in front of the guard/format-on-edit/gate-nudge
    # pwsh commands. An upgraded repo that kept its pre-quick-allow commands
    # AND gained the new ones would run every hook twice, so install.ps1 treats
    # the three exact old commands as harness-owned when merging.
    $quickPrefix = 'command . "$CLAUDE_PROJECT_DIR/scripts/hooks/quick-allow.sh"; '
    $newHookCommands = @{}
    $legacyHookCommands = @{}
    foreach ($h in @('guard', 'format-on-edit', 'gate-nudge')) {
        $newHookCommands[$h] = "HOOK=$h; ${quickPrefix}pwsh -NoProfile -ExecutionPolicy Bypass -File `"`$CLAUDE_PROJECT_DIR/scripts/hooks/$h.ps1`""
        $legacyHookCommands[$h] = "pwsh -NoProfile -ExecutionPolicy Bypass -File `"`$CLAUDE_PROJECT_DIR/scripts/hooks/$h.ps1`""
    }

    $freshCommands = @(Get-SettingsHookCommands (Join-Path $repo '.claude/settings.json'))
    foreach ($h in @('guard', 'format-on-edit', 'gate-nudge')) {
        Assert-That "fresh install wires the quick-allow command for $h exactly once" `
            (@($freshCommands | Where-Object { $_ -ceq $newHookCommands[$h] }).Count -eq 1) `
            "expected exactly one new $h command in the fresh .claude/settings.json"
    }
    $installedQuickAllow = Join-Path $repo 'scripts/hooks/quick-allow.sh'
    Assert-That 'fresh install ships scripts/hooks/quick-allow.sh with LF endings' `
        ((Test-Path -LiteralPath $installedQuickAllow) -and
         (([System.IO.File]::ReadAllBytes($installedQuickAllow) -contains 13) -eq $false)) `
        'the sourced .sh must arrive, and CRLF breaks its parse in dash/bash'

    $seedSettings = {
        param([string]$SeedRepo, [string]$GuardCommand)
        $claudeDir = Join-Path $SeedRepo '.claude'
        New-Item -ItemType Directory -Force -Path $claudeDir | Out-Null
        $seed = [ordered]@{
            hooks = [ordered]@{
                PreToolUse = @(
                    [ordered]@{ matcher = 'Bash|Edit|Write|MultiEdit'; hooks = @([ordered]@{ type = 'command'; command = $GuardCommand }) }
                )
                PostToolUse = @(
                    [ordered]@{ matcher = 'Edit|Write|MultiEdit'; hooks = @(
                        [ordered]@{ type = 'command'; command = $legacyHookCommands['format-on-edit'] },
                        [ordered]@{ type = 'command'; command = $legacyHookCommands['gate-nudge'] }
                    ) }
                )
            }
        }
        [System.IO.File]::WriteAllText((Join-Path $claudeDir 'settings.json'), ($seed | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
    }

    $upgradeRepo = New-TargetRepo
    $repos += $upgradeRepo
    & $seedSettings $upgradeRepo $legacyHookCommands['guard']
    Invoke-Install -Repo $upgradeRepo -Platform claude | Out-Null
    $upgradeCommands = @(Get-SettingsHookCommands (Join-Path $upgradeRepo '.claude/settings.json'))
    foreach ($h in @('guard', 'format-on-edit', 'gate-nudge')) {
        Assert-That "upgrade from the old $h command ends with the new command exactly once and the old one gone" `
            ((@($upgradeCommands | Where-Object { $_ -ceq $newHookCommands[$h] }).Count -eq 1) -and
             (@($upgradeCommands | Where-Object { $_ -ceq $legacyHookCommands[$h] }).Count -eq 0)) `
            "old=$($legacyHookCommands[$h]); merged commands: $($upgradeCommands -join ' | ')"
    }

    $editedGuardCommand = 'pwsh -NoProfile -ExecutionPolicy Bypass -File "$CLAUDE_PROJECT_DIR/scripts/hooks/guard.ps1" -OutputContract Cursor'
    $userRepo = New-TargetRepo
    $repos += $userRepo
    & $seedSettings $userRepo $editedGuardCommand
    Invoke-Install -Repo $userRepo -Platform claude | Out-Null
    $userCommands = @(Get-SettingsHookCommands (Join-Path $userRepo '.claude/settings.json'))
    Assert-That "a user's own edited guard command is kept, alongside the new harness command" `
        ((@($userCommands | Where-Object { $_ -ceq $editedGuardCommand }).Count -eq 1) -and
         (@($userCommands | Where-Object { $_ -ceq $newHookCommands['guard'] }).Count -eq 1)) `
        "edited command must survive the merge untouched; merged commands: $($userCommands -join ' | ')"

    # ── Codex skills: generated from the canonical tree ─────────────────────
    $sourceSkillNames = @(Get-ChildItem -LiteralPath $skillsSource -Directory | ForEach-Object { $_.Name })
    $codexSkillsPath = Join-Path $repo '.agents/skills'
    $installedSkillNames = if (Test-Path $codexSkillsPath) {
        @(Get-ChildItem -LiteralPath $codexSkillsPath -Directory | ForEach-Object { $_.Name })
    } else { @() }

    Assert-That 'the default installs every canonical skill for Codex' `
        (($sourceSkillNames.Count -eq 28) -and
         (@($sourceSkillNames | Where-Object { $_ -notin $installedSkillNames }).Count -eq 0)) `
        'a missing .agents/skills directory silently removes part of the workflow'
    Assert-That 'pipeline entry skills including address-pr-review are present for Codex' `
        (@(@('task', 'grill-with-docs', 'verify', 'ship-review', 'address-pr-review') |
             Where-Object { $_ -notin $installedSkillNames }).Count -eq 0)

    # Supporting skill, not a pipeline entry: do not append 'pr-review' to the
    # list above. The installed copies must carry the DEV-114 workflow section.
    $codexPrReviewPath = Join-Path $codexSkillsPath 'pr-review/SKILL.md'
    $claudePrReviewPath = Join-Path $repo '.claude/skills/pr-review/SKILL.md'
    Assert-That 'installed Claude and Codex trees include the pr-review skill' `
        ((Test-Path -LiteralPath $claudePrReviewPath) -and (Test-Path -LiteralPath $codexPrReviewPath)) `
        'pr-review ships as a supporting skill; a missing install copy is invisible at runtime'
    $codexPrReview = ''
    $claudePrReview = ''
    if ((Test-Path -LiteralPath $codexPrReviewPath) -and (Test-Path -LiteralPath $claudePrReviewPath)) {
        $codexPrReview = Get-Content -LiteralPath $codexPrReviewPath -Raw
        $claudePrReview = Get-Content -LiteralPath $claudePrReviewPath -Raw
    }
    Assert-That 'installed Claude pr-review skill includes the user-facing workflow' `
        (($claudePrReview -match '(?s)-Validate.{0,80}-Dedupe.{0,80}-BuildPayload.{0,80}-Preflight.{0,80}-Post') -and
         ($claudePrReview -match 'before any GitHub write') -and
         ($claudePrReview -match 'decline field')) `
        'the Claude/Cursor copy must keep the publish chain, head-move abort, and decline-field check'
    Assert-That 'installed Codex pr-review skill includes the user-facing workflow' `
        (($codexPrReview -match '(?s)-Validate.{0,80}-Dedupe.{0,80}-BuildPayload.{0,80}-Preflight.{0,80}-Post') -and
         ($codexPrReview -match 'before any GitHub write') -and
         ($codexPrReview -match 'decline field')) `
        'the Codex copy must keep the publish chain, head-move abort, and decline-field check'
    $claudePrReviewCommon = Join-Path $repo '.claude/skills/pr-review/scripts/_pr-review-common.ps1'
    $claudePrReviewWorkspace = Join-Path $repo '.claude/skills/pr-review/scripts/_pr-review-workspace.ps1'
    $codexPrReviewCommon = Join-Path $codexSkillsPath 'pr-review/scripts/_pr-review-common.ps1'
    $codexPrReviewWorkspace = Join-Path $codexSkillsPath 'pr-review/scripts/_pr-review-workspace.ps1'
    Assert-That 'installed Claude and Codex trees include _pr-review-common.ps1' `
        ((Test-Path -LiteralPath $claudePrReviewCommon) -and (Test-Path -LiteralPath $codexPrReviewCommon)) `
        'Copy-Tree must land the common library on both host skill paths; a missing file is invisible until runtime'
    Assert-That 'installed Claude and Codex trees include _pr-review-workspace.ps1' `
        ((Test-Path -LiteralPath $claudePrReviewWorkspace) -and (Test-Path -LiteralPath $codexPrReviewWorkspace)) `
        'Copy-Tree must land the workspace library on both host skill paths; a missing file is invisible until runtime'

    $codexTask = Get-Content -LiteralPath (Join-Path $codexSkillsPath 'task/SKILL.md') -Raw
    $claudeTask = Get-Content -LiteralPath (Join-Path $repo '.claude/skills/task/SKILL.md') -Raw
    $codexPipeline = Get-Content -LiteralPath (Join-Path $codexSkillsPath 'pipeline/SKILL.md') -Raw
    Assert-That 'Codex skill handoffs use $name syntax' `
        (($codexTask -match '\$grill-with-docs') -and ($codexTask -notmatch '/grill-with-docs')) `
        'copying slash commands verbatim names commands Codex does not expose'
    Assert-That 'Spec Kit handoffs use the Codex skill syntax too' `
        (($codexPipeline -match '\$speckit-specify') -and ($codexPipeline -notmatch '/speckit-specify'))
    $skillPattern = @($sourceSkillNames | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $legacyCodexRefs = @(Get-ChildItem -LiteralPath $codexSkillsPath -File -Recurse -Filter '*.md' |
        Select-String -Pattern ('(?<![A-Za-z0-9._-])/(?:' + $skillPattern + '|speckit-[A-Za-z0-9-]+)(?=$|[^A-Za-z0-9_-])'))
    Assert-That 'no slash-style harness or Spec Kit invocation survives in Codex skills' `
        ($legacyCodexRefs.Count -eq 0) `
        (($legacyCodexRefs | ForEach-Object { "$($_.Path):$($_.LineNumber)" }) -join ', ')
    $codexSkillFiles = @(Get-ChildItem -LiteralPath $codexSkillsPath -File -Recurse -Filter '*.md')
    $hostControlPlaneRefs = @($codexSkillFiles |
        Select-String -Pattern '\b(?:ToolSearch|ReportFindings)\b|`?Task`?\s+(?:tool|calls?)\b')
    Assert-That 'generated Codex skills contain no host-specific control-plane APIs' `
        ($hostControlPlaneRefs.Count -eq 0) `
        (($hostControlPlaneRefs | ForEach-Object { "$($_.Path):$($_.LineNumber)" }) -join ', ')
    $codexCodeReview = Get-Content -LiteralPath (Join-Path $codexSkillsPath 'code-review/SKILL.md') -Raw
    $claudeCodeReview = Get-Content -LiteralPath (Join-Path $repo '.claude/skills/code-review/SKILL.md') -Raw
    $codexGrill = Get-Content -LiteralPath (Join-Path $codexSkillsPath 'grill-with-docs/SKILL.md') -Raw
    $codexShipReview = Get-Content -LiteralPath (Join-Path $codexSkillsPath 'ship-review/SKILL.md') -Raw
    $claudeShipReview = Get-Content -LiteralPath (Join-Path $repo '.claude/skills/ship-review/SKILL.md') -Raw
    $codexAddressPrReview = Get-Content -LiteralPath (Join-Path $codexSkillsPath 'address-pr-review/SKILL.md') -Raw
    $claudeAddressPrReview = Get-Content -LiteralPath (Join-Path $repo '.claude/skills/address-pr-review/SKILL.md') -Raw
    Assert-That 'Codex grill-with-docs routes non-bar items to follow-up issues' `
        ($codexGrill -match '(?is)anything else is a follow-up issue, not a finding in this round\.')
    Assert-That 'Codex ship-review fails closed when loop terms are missing' `
        (($codexShipReview -match '(?is)FEATURE_DIR') -and
         ($codexShipReview -match '(?is)check-prerequisites\.ps1') -and
         ($codexShipReview -match '(?is)<FEATURE_DIR>/brief\.md') -and
         ($codexShipReview -match '(?is)closing bar') -and
         ($codexShipReview -match '(?is)frozen scope') -and
         ($codexShipReview -match '(?is)round cap') -and
         ($codexShipReview -match '(?is)Could not run') -and
         ($codexShipReview -match 'NEEDS FIXES') -and
         ($codexShipReview -match '(?is)before Step 1')) `
        'missing closing bar, frozen scope, or round cap must stop before fan-out'
    Assert-That 'Codex ship-review routes below-bar and out-of-scope items to Follow-ups' `
        (($codexShipReview -match '(?is)(does not meet the closing bar|below the bar)') -and
         ($codexShipReview -match '(?is)(outside the frozen scope|outside scope)') -and
         ($codexShipReview -match '(?is)Follow-ups') -and
         ($codexShipReview -match '(?is)never silently relabelled `?Non-blocking') -and
         ($codexShipReview -match '(?is)original source and severity')) `
        'below-bar items must keep source and severity, not become Non-blocking'
    Assert-That 'Codex ship-review uses one round counter and stops fix commits past the cap' `
        (($codexShipReview -match '(?is)one round counter') -and
         ($codexShipReview -match '(?is)Blocking') -and
         ($codexShipReview -match '(?is)coverage gaps') -and
         ($codexShipReview -match '(?is)mutation survivors') -and
         ($codexShipReview -match '(?is)no further fix commits')) `
        'Blocking and coverage/mutation routes share the cap; past it, no more fix commits'
    Assert-That 'Codex ship-review READY requires verify, three reviewers, empty Blocking, and no unresolved Critical/High' `
        (($codexShipReview -match '(?is)READY requires') -and
         ($codexShipReview -match '(?is)verify') -and
         ($codexShipReview -match '(?is)all three reviewers') -and
         ($codexShipReview -match '(?is)`?Blocking`? empty') -and
         ($codexShipReview -match '(?is)no unresolved Critical/?High') -and
         ($codexShipReview -notmatch '(?is)no unresolved confirmed Critical/?High') -and
         ($codexShipReview -match '(?is)regardless of bucket') -and
         ($codexShipReview -match '(?is)missing reviewer') -and
         ($codexShipReview -match 'NEEDS FIXES')) `
        'a missing reviewer or deferred Critical/High must keep NEEDS FIXES'
    Assert-That 'Codex ship-review correctness lane invokes $code-review over the filtered rebase delta' `
        (($codexShipReview -match '(?is)Correctness & design') -and
         ($codexShipReview -match '(?is)\$code-review') -and
         ($codexShipReview -match '(?is)Explicit ship-review rebase-delta range: <stage-9-cleared>\.\.HEAD') -and
         ($codexShipReview -match '(?is)patch-id-filtered') -and
         ($codexShipReview -match '(?is)git range-diff') -and
         ($codexShipReview -match '(?is)stage-9-cleared') -and
         ($codexShipReview -notmatch '(?is)Correctness & design \| `code-reviewer`')) `
        'the Codex copy must call $code-review with the discriminated ship-review transport, not a bare code-reviewer correctness row'
    Assert-That 'Claude ship-review correctness lane invokes /code-review over the filtered rebase delta' `
        (($claudeShipReview -match '(?is)Correctness & design') -and
         ($claudeShipReview -match '(?is)/code-review') -and
         ($claudeShipReview -match '(?is)Explicit ship-review rebase-delta range: <stage-9-cleared>\.\.HEAD') -and
         ($claudeShipReview -match '(?is)patch-id-filtered') -and
         ($claudeShipReview -match '(?is)git range-diff') -and
         ($claudeShipReview -match '(?is)stage-9-cleared') -and
         ($claudeShipReview -notmatch '(?is)Correctness & design \| `code-reviewer`')) `
        'the Claude copy must call /code-review with the discriminated ship-review transport, not a bare code-reviewer correctness row'
    Assert-That 'ship-review records an empty rebase delta as a named confirmation' `
        (($codexShipReview -match '(?is)empty rebase delta') -and
         ($codexShipReview -match '(?is)confirmation') -and
         ($codexShipReview -match '(?is)not a skipped lane') -and
         ($claudeShipReview -match '(?is)empty rebase delta') -and
         ($claudeShipReview -match '(?is)confirmation') -and
         ($claudeShipReview -match '(?is)not a skipped lane')) `
        'an empty delta must still appear as a correctness confirmation, not a missing lane'
    Assert-That 'Codex ship-review does not invoke $code-review on an empty rebase delta' `
        (($codexShipReview -match '(?is)First determine whether the rebase delta is empty') -and
         ($codexShipReview -match '(?is)do not invoke `?\$code-review') -and
         ($codexShipReview -match '(?is)non-empty') -and
         ($codexShipReview -match '(?is)Explicit ship-review rebase-delta range:')) `
        'an empty delta must short-circuit before $code-review, whose empty diff fails closed'
    Assert-That 'Claude ship-review does not invoke /code-review on an empty rebase delta' `
        (($claudeShipReview -match '(?is)First determine whether the rebase delta is empty') -and
         ($claudeShipReview -match '(?is)do not invoke `?/code-review') -and
         ($claudeShipReview -match '(?is)non-empty') -and
         ($claudeShipReview -match '(?is)Explicit ship-review rebase-delta range:')) `
        'an empty delta must short-circuit before /code-review, whose empty diff fails closed'
    Assert-That 'ship-review short-circuits an empty rebase delta without invoking code-review' `
        (($codexShipReview -match '(?is)First determine whether the rebase delta is empty') -and
         ($codexShipReview -match '(?is)do not invoke `\$code-review`') -and
         ($codexShipReview -match '(?is)If non-empty') -and
         ($claudeShipReview -match '(?is)First determine whether the rebase delta is empty') -and
         ($claudeShipReview -match '(?is)do not invoke `/code-review`') -and
         ($claudeShipReview -match '(?is)If non-empty')) `
        'an empty delta must not be handed to /code-review, whose empty-diff pin fails'
    Assert-That 'ship-review keeps the stage-9-cleared commit in-session' `
        (($codexShipReview -match '(?is)in-session') -and
         ($codexShipReview -match '(?is)working tree') -and
         ($codexShipReview -match '(?is)receipt') -and
         ($claudeShipReview -match '(?is)in-session') -and
         ($claudeShipReview -match '(?is)working tree') -and
         ($claudeShipReview -match '(?is)receipt')) `
        'the fixed point must not be recovered from state written outside the working tree'
    Assert-That 'ship-review fails closed when the stage-9-cleared commit is missing or ambiguous' `
        (($codexShipReview -match '(?is)missing or ambiguous') -and
         ($codexShipReview -match '(?is)Could not run') -and
         ($codexShipReview -match 'NEEDS FIXES') -and
         ($claudeShipReview -match '(?is)missing or ambiguous') -and
         ($claudeShipReview -match '(?is)Could not run') -and
         ($claudeShipReview -match 'NEEDS FIXES')) `
        'a missing rebase-delta fixed point must be Could not run, not an unscoped review'
    $codexTestEngineer = Get-Content -LiteralPath (Join-Path $codexSkillsPath 'test-engineer/SKILL.md') -Raw
    $claudeTestEngineer = Get-Content -LiteralPath (Join-Path $repo '.claude/skills/test-engineer/SKILL.md') -Raw
    Assert-That 'Codex test-engineer names ship-review fan-out alongside $code-review' `
        (($codexTestEngineer -match '(?is)Invoked by') -and
         ($codexTestEngineer -match '(?is)\$ship-review') -and
         ($codexTestEngineer -match '(?is)alongside `\$code-review`') -and
         ($codexTestEngineer -notmatch '(?is)alongside `code-reviewer`')) `
        'the Codex copy must not keep a bare code-reviewer as a ship-review fan-out peer'
    Assert-That 'Claude test-engineer names ship-review fan-out alongside /code-review' `
        (($claudeTestEngineer -match '(?is)Invoked by') -and
         ($claudeTestEngineer -match '(?is)/ship-review') -and
         ($claudeTestEngineer -match '(?is)alongside `/code-review`') -and
         ($claudeTestEngineer -notmatch '(?is)alongside `code-reviewer`')) `
        'the Claude copy must not keep a bare code-reviewer as a ship-review fan-out peer'
    Assert-That 'Codex code-review fails closed when loop terms are missing' `
        (($codexCodeReview -match '(?is)FEATURE_DIR') -and
         ($codexCodeReview -match '(?is)check-prerequisites\.ps1') -and
         ($codexCodeReview -match '(?is)<FEATURE_DIR>/brief\.md') -and
         ($codexCodeReview -match '(?is)closing bar') -and
         ($codexCodeReview -match '(?is)frozen scope') -and
         ($codexCodeReview -match '(?is)round cap') -and
         ($codexCodeReview -match '(?is)Could not run') -and
         ($codexCodeReview -match 'NEEDS FIXES') -and
         ($codexCodeReview -match '(?is)before Step 1') -and
         ($codexCodeReview -match '(?is)fail closed') -and
         ($codexCodeReview -match '(?is)Do not infer defaults')) `
        'missing closing bar, frozen scope, or round cap must stop before fan-out'
    Assert-That 'Codex code-review accepts the ordinary three-dot explicit diff range' `
        (($codexCodeReview -match '(?is)Explicit diff range: <fixed-point>\.\.\.HEAD') -and
         ($codexCodeReview -match '(?is)reject two-dot ranges') -and
         ($codexCodeReview -match '(?is)Right endpoint is the literal HEAD') -and
         ($codexCodeReview -match '(?is)No endpoint beginning with dash') -and
         ($codexCodeReview -match '(?is)Could not run') -and
         ($codexCodeReview -match '(?is)NEEDS FIXES') -and
         ($codexCodeReview -match '(?is)review only that range')) `
        'the common three-dot transport must stay fail-closed on two-dot typos'
    Assert-That 'Codex code-review accepts the discriminated ship-review rebase-delta range' `
        (($codexCodeReview -match '(?is)Explicit ship-review rebase-delta range: <stage-9-cleared>\.\.HEAD') -and
         ($codexCodeReview -match '(?is)reject three-dot ranges') -and
         ($codexCodeReview -match '(?is)ship-review-only') -and
         ($codexCodeReview -match '(?is)patch-id-filtered') -and
         ($codexCodeReview -match '(?is)git range-diff')) `
        'ship-review must use the discriminated two-dot transport without weakening the common field'
    Assert-That 'Codex code-review routes above-bar findings to $remediate and below-bar to Follow-ups' `
        (($codexCodeReview -match '(?is)Above the bar go to `?\$remediate') -and
         ($codexCodeReview -match '(?is)Below the bar') -and
         ($codexCodeReview -match '(?is)outside the frozen scope') -and
         ($codexCodeReview -match '(?is)Follow-ups') -and
         ($codexCodeReview -match '(?is)never silently relabelled `?Non-blocking') -and
         ($codexCodeReview -match '(?is)original source and severity')) `
        'above-bar findings must go to $remediate; below-bar items must keep source and severity, not become Non-blocking'
    Assert-That 'Codex code review documents a Markdown findings fallback' `
        (($codexCodeReview -match 'native structured-review or inline-comment mechanism') -and
         ($codexCodeReview -match '## Findings') -and
         ($codexCodeReview -match 'Never suppress the findings')) `
        'a review must still return its findings when the host exposes no structured review tool'
    Assert-That 'Claude code-review fails closed when loop terms are missing' `
        (($claudeCodeReview -match '(?is)FEATURE_DIR') -and
         ($claudeCodeReview -match '(?is)Could not run') -and
         ($claudeCodeReview -match 'NEEDS FIXES') -and
         ($claudeCodeReview -match '(?is)fail closed')) `
        'a Claude/Cursor skills-path copy must keep the fail-closed loop terms'
    Assert-That 'Claude code-review accepts the ordinary three-dot explicit diff range' `
        (($claudeCodeReview -match '(?is)Explicit diff range: <fixed-point>\.\.\.HEAD') -and
         ($claudeCodeReview -match '(?is)reject two-dot ranges') -and
         ($claudeCodeReview -match '(?is)Right endpoint is the literal HEAD') -and
         ($claudeCodeReview -match '(?is)No endpoint beginning with dash') -and
         ($claudeCodeReview -match '(?is)Could not run') -and
         ($claudeCodeReview -match '(?is)NEEDS FIXES') -and
         ($claudeCodeReview -match '(?is)review only that range')) `
        'an installer regression on .claude/skills must not drop the common three-dot explicit-range rule'
    Assert-That 'Claude code-review accepts the discriminated ship-review rebase-delta range' `
        (($claudeCodeReview -match '(?is)Explicit ship-review rebase-delta range: <stage-9-cleared>\.\.HEAD') -and
         ($claudeCodeReview -match '(?is)reject three-dot ranges') -and
         ($claudeCodeReview -match '(?is)ship-review-only') -and
         ($claudeCodeReview -match '(?is)patch-id-filtered') -and
         ($claudeCodeReview -match '(?is)git range-diff')) `
        'an installer regression on .claude/skills must not drop the discriminated ship-review transport'
    Assert-That 'Claude code-review routes above-bar findings to /remediate and below-bar to Follow-ups' `
        (($claudeCodeReview -match '(?is)Above the bar go to `?/remediate') -and
         ($claudeCodeReview -match '(?is)Below the bar') -and
         ($claudeCodeReview -match '(?is)Follow-ups') -and
         ($claudeCodeReview -match '(?is)never silently relabelled `?Non-blocking')) `
        'above-bar findings must go to /remediate on the Claude/Cursor skills path'
    $claudeSmellBaseline = Join-Path $repo '.claude/skills/code-review/smell-baseline.md'
    $claudeRiskBrief = Join-Path $repo '.claude/skills/code-review/risk-brief.md'
    $claudeStandardsBrief = Join-Path $repo '.claude/skills/code-review/standards-brief.md'
    $claudeSpecBrief = Join-Path $repo '.claude/skills/code-review/spec-brief.md'
    $codexSmellBaseline = Join-Path $codexSkillsPath 'code-review/smell-baseline.md'
    $codexRiskBrief = Join-Path $codexSkillsPath 'code-review/risk-brief.md'
    $codexStandardsBrief = Join-Path $codexSkillsPath 'code-review/standards-brief.md'
    $codexSpecBrief = Join-Path $codexSkillsPath 'code-review/spec-brief.md'
    Assert-That 'installed Claude and Codex trees include all four code-review companion files' `
        ((Test-Path -LiteralPath $claudeSmellBaseline) -and (Test-Path -LiteralPath $codexSmellBaseline) -and
         (Test-Path -LiteralPath $claudeRiskBrief) -and (Test-Path -LiteralPath $codexRiskBrief) -and
         (Test-Path -LiteralPath $claudeStandardsBrief) -and (Test-Path -LiteralPath $codexStandardsBrief) -and
         (Test-Path -LiteralPath $claudeSpecBrief) -and (Test-Path -LiteralPath $codexSpecBrief)) `
        'Copy-Tree must land smell-baseline.md, risk-brief.md, standards-brief.md, and spec-brief.md on both host skill paths'

    # DEV-123 item 47 (F3): enumerate all 31 reference-skill companions by name
    # at both install paths. SC5 audit: existing exact-match inventories are
    # directory counts ($sourceSkillNames -eq 28), eight pipeline rules, seven
    # agent names, and named code-review / pr-review files — none of those
    # treat extra files in these five skill directories as a mismatch.
    $referenceCompanions = @(
        'k6-load-testing/basics.md'
        'k6-load-testing/test-config.md'
        'k6-load-testing/http-testing.md'
        'k6-load-testing/browser-testing.md'
        'k6-load-testing/websocket-testing.md'
        'k6-load-testing/data-handling.md'
        'k6-load-testing/thresholds.md'
        'k6-load-testing/custom-metrics.md'
        'k6-load-testing/ci-cd.md'
        'k6-load-testing/results.md'
        'k6-load-testing/examples.md'
        'resilience/http-resilience.md'
        'resilience/non-http-pipelines.md'
        'resilience/hedging.md'
        'resilience/telemetry.md'
        'resilience/rate-limiting.md'
        'resilience/anti-patterns.md'
        'testing/integration-tests.md'
        'testing/xunit-basics.md'
        'testing/snapshot-testing.md'
        'testing/test-data-builders.md'
        'testing/time-testing.md'
        'testing/anti-patterns.md'
        'opentelemetry/setup.md'
        'opentelemetry/custom-metrics.md'
        'opentelemetry/tracing.md'
        'opentelemetry/logging.md'
        'opentelemetry/anti-patterns.md'
        'modern-csharp/field-keyword.md'
        'modern-csharp/extension-members.md'
        'modern-csharp/anti-patterns.md'
    )
    $claudeSkillsRoot = Join-Path $repo '.claude/skills'
    $missingReferenceCompanions = @(
        foreach ($rel in $referenceCompanions) {
            if (-not (Test-Path -LiteralPath (Join-Path $claudeSkillsRoot $rel))) { "claude:$rel" }
            if (-not (Test-Path -LiteralPath (Join-Path $codexSkillsPath $rel))) { "codex:$rel" }
        }
    )
    Assert-That 'installed Claude and Codex trees include all 31 named reference-skill companions' `
        (($referenceCompanions.Count -eq 31) -and ($missingReferenceCompanions.Count -eq 0)) `
        ($(if ($referenceCompanions.Count -ne 31) { "inventory count $($referenceCompanions.Count) (expected 31)" } else { $missingReferenceCompanions -join ', ' }))

    $claudeSmellText = if (Test-Path -LiteralPath $claudeSmellBaseline) { Get-Content -LiteralPath $claudeSmellBaseline -Raw } else { '' }
    $codexSmellText = if (Test-Path -LiteralPath $codexSmellBaseline) { Get-Content -LiteralPath $codexSmellBaseline -Raw } else { '' }
    $claudeRiskText = if (Test-Path -LiteralPath $claudeRiskBrief) { Get-Content -LiteralPath $claudeRiskBrief -Raw } else { '' }
    $codexRiskText = if (Test-Path -LiteralPath $codexRiskBrief) { Get-Content -LiteralPath $codexRiskBrief -Raw } else { '' }
    $claudeStandardsText = if (Test-Path -LiteralPath $claudeStandardsBrief) { Get-Content -LiteralPath $claudeStandardsBrief -Raw } else { '' }
    $codexStandardsText = if (Test-Path -LiteralPath $codexStandardsBrief) { Get-Content -LiteralPath $codexStandardsBrief -Raw } else { '' }
    $claudeSpecText = if (Test-Path -LiteralPath $claudeSpecBrief) { Get-Content -LiteralPath $claudeSpecBrief -Raw } else { '' }
    $codexSpecText = if (Test-Path -LiteralPath $codexSpecBrief) { Get-Content -LiteralPath $codexSpecBrief -Raw } else { '' }
    Assert-That 'installed code-review companions keep frozen sentinel phrases on both hosts' `
        (($claudeSmellText -match 'Mysterious Name') -and ($codexSmellText -match 'Mysterious Name') -and
         ($claudeRiskText -match 'highest blast radius first') -and ($codexRiskText -match 'highest blast radius first') -and
         ($claudeStandardsText -match 'baseline smell') -and ($codexStandardsText -match 'baseline smell') -and
         ($claudeSpecText -match 'scope creep') -and ($codexSpecText -match 'scope creep')) `
        'A6: smell-baseline=Mysterious Name; risk-brief=highest blast radius first; standards-brief=baseline smell; spec-brief=scope creep'
    Assert-That 'Claude address-pr-review keeps slash syntax, --dry-run, and approval-before-write' `
        (($claudeAddressPrReview -match '(?is)--dry-run') -and
         ($claudeAddressPrReview -match '(?is)/remediate') -and
         ($claudeAddressPrReview -match '(?is)/verify') -and
         ($claudeAddressPrReview -notmatch '(?is)\$remediate') -and
         ($claudeAddressPrReview -match '(?is)are \*\*data\*\*') -and
         ($claudeAddressPrReview -match '(?is)No edit, commit, push, or GitHub write')) `
        'stage 11 must reach approval with zero writes on --dry-run and must not execute PR text'
    Assert-That 'Codex address-pr-review delegates to $remediate and $verify' `
        (($codexAddressPrReview -match '(?is)\$remediate') -and
         ($codexAddressPrReview -match '(?is)\$verify') -and
         ($codexAddressPrReview -notmatch '(?is)/remediate') -and
         ($codexAddressPrReview -notmatch '(?is)/verify') -and
         ($codexAddressPrReview -match '(?is)--dry-run')) `
        'Codex adaptation must rewrite stage-11 handoffs to $name'
    Assert-That 'the canonical Claude/Cursor skill copy keeps slash syntax' `
        (($claudeTask -match '/grill-with-docs') -and ($claudeTask -notmatch '\$grill-with-docs')) `
        'Codex adaptation must never rewrite the shared Claude/Cursor delivery'
    Assert-That 'the default install reports both host invocation syntaxes' `
        (($output -match '(?m)^\s+/task <task-id>') -and
         ($output -match '(?m)^\s+\$task <task-id>') -and
         ($output -match 'specify integration install codex')) `
        'the default serves all hosts and must not hide either next command'

    # Copy-Tree refreshes harness-owned skill names but does not delete foreign
    # project skills. Re-installation must preserve both properties.
    $repo = New-TargetRepo
    $repos += $repo
    $foreignSkill = Join-Path $repo '.agents/skills/house-style/SKILL.md'
    $ownedSkill = Join-Path $repo '.agents/skills/task/SKILL.md'
    New-Item -ItemType Directory -Path (Split-Path $foreignSkill -Parent) -Force | Out-Null
    New-Item -ItemType Directory -Path (Split-Path $ownedSkill -Parent) -Force | Out-Null
    Set-Content -LiteralPath $foreignSkill -Value @(
        '---'
        'name: house-style'
        'description: keep me'
        '---'
        'Our own /task and /speckit-plan wording must not be rewritten.'
    ) -Encoding UTF8
    Set-Content -LiteralPath $ownedSkill -Value 'stale harness task skill' -Encoding UTF8
    $foreignBefore = [System.IO.File]::ReadAllBytes($foreignSkill)
    Invoke-Install -Repo $repo -Platform 'codex' | Out-Null
    $ownedAfterFirst = (Get-FileHash -LiteralPath $ownedSkill -Algorithm SHA256).Hash
    Invoke-Install -Repo $repo -Platform 'codex' | Out-Null
    $ownedAfterSecond = (Get-FileHash -LiteralPath $ownedSkill -Algorithm SHA256).Hash
    $foreignAfter = [System.IO.File]::ReadAllBytes($foreignSkill)

    Assert-That 'foreign .agents skills survive a Codex install byte-identical' `
        ([System.Linq.Enumerable]::SequenceEqual($foreignBefore, $foreignAfter))
    Assert-That 'a same-name harness skill is refreshed and re-installs deterministically' `
        (($ownedAfterFirst -eq $ownedAfterSecond) -and
         ((Get-Content -LiteralPath $ownedSkill -Raw) -match '\$grill-with-docs'))
    Assert-That '-Platform codex generates only the Codex agent discovery tree' `
        ((@(Get-ChildItem -LiteralPath (Join-Path $repo '.codex/agents') -File -Filter '*.toml').Count -eq 7) -and
         (-not (Test-Path (Join-Path $repo '.claude/agents'))) -and
         (-not (Test-Path (Join-Path $repo '.cursor/agents'))))

    # Generated agents use per-file ownership rather than Copy-Tree. Foreign
    # same-name files are collisions, not permission to overwrite a directory.
    $repo = New-TargetRepo
    $repos += $repo
    $foreignAgents = @(
        (Join-Path $repo '.claude/agents/gate-runner.md')
        (Join-Path $repo '.cursor/agents/code-scout.md')
        (Join-Path $repo '.codex/agents/edit-applier.toml')
    )
    foreach ($path in $foreignAgents) {
        New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
        Set-Content -LiteralPath $path -Value "consumer-owned: $([IO.Path]::GetFileName($path))" -Encoding UTF8
    }
    Set-Content -LiteralPath $foreignAgents[0] -Encoding UTF8 -Value @(
        '---'
        'name: gate-runner'
        '---'
        'Documentation may mention harnessGenerated: true without granting ownership.'
    )
    $foreignBefore = @($foreignAgents | ForEach-Object { ,([IO.File]::ReadAllBytes($_)) })
    $output = Invoke-Install -Repo $repo -Platform 'all'
    for ($i = 0; $i -lt $foreignAgents.Count; $i++) {
        Assert-That "unmarked agent collision $($i + 1) stays byte-identical" `
            ([System.Linq.Enumerable]::SequenceEqual($foreignBefore[$i], [IO.File]::ReadAllBytes($foreignAgents[$i])))
    }
    Assert-That 'agent collisions are reported without blocking other profiles' `
        (($output -match 'COLLISION') -and
         (Test-Path (Join-Path $repo '.claude/agents/code-scout.md')) -and
         (Test-Path (Join-Path $repo '.cursor/agents/gate-runner.md')) -and
         (Test-Path (Join-Path $repo '.codex/agents/code-scout.toml')))

    # An exact 0.2.0 profile is the sole unmarked migration exception.
    $repo = New-TargetRepo
    $repos += $repo
    $legacyPath = Join-Path $repo '.claude/agents/code-reviewer.md'
    New-Item -ItemType Directory -Path (Split-Path $legacyPath -Parent) -Force | Out-Null
    $legacy = Get-Content -LiteralPath (Join-Path $harnessRoot '.claude/agents/code-reviewer.md') -Raw
    $legacy = $legacy -replace '(?m)^tier: balanced\r?$', 'model: inherit'
    [IO.File]::WriteAllText($legacyPath, $legacy, [Text.UTF8Encoding]::new($false))
    $output = Invoke-Install -Repo $repo -Platform 'claude'
    $adopted = Get-Content -LiteralPath $legacyPath -Raw
    Assert-That 'exact v0.2.0 Claude profile is adopted and marked' `
        (($output -match 'ADOPTED') -and ($adopted -match '(?m)^harnessGenerated: true$'))

    $repo = New-TargetRepo
    $repos += $repo
    $modifiedLegacyPath = Join-Path $repo '.claude/agents/code-reviewer.md'
    New-Item -ItemType Directory -Path (Split-Path $modifiedLegacyPath -Parent) -Force | Out-Null
    [IO.File]::WriteAllText($modifiedLegacyPath, $legacy + "`nconsumer change`n", [Text.UTF8Encoding]::new($false))
    $before = [IO.File]::ReadAllBytes($modifiedLegacyPath)
    $output = Invoke-Install -Repo $repo -Platform 'claude'
    Assert-That 'modified v0.2.0 profile remains consumer-owned' `
        (($output -match 'COLLISION') -and
         [System.Linq.Enumerable]::SequenceEqual($before, [IO.File]::ReadAllBytes($modifiedLegacyPath)))

    # Consumer tier overrides render through every selected host.
    $repo = New-TargetRepo
    $repos += $repo
    Set-Content -LiteralPath (Join-Path $repo 'harness.yml') -Encoding UTF8 -Value @(
        'agents:'
        '  tiers:'
        '    fast:'
        '      claude:'
        '        model: custom-claude'
        '        effort: high'
        '      cursor:'
        '        model: custom-cursor'
        '        effort: medium'
        '      codex:'
        '        model: custom-codex'
        '        effort: xhigh'
    )
    Invoke-Install -Repo $repo -Platform 'all' | Out-Null
    Assert-That 'configured fast tier renders into all host copies' `
        (((Get-Content -LiteralPath (Join-Path $repo '.claude/agents/gate-runner.md') -Raw) -match '(?m)^model: custom-claude$') -and
         ((Get-Content -LiteralPath (Join-Path $repo '.cursor/agents/gate-runner.md') -Raw) -match '(?m)^model: custom-cursor\[effort=medium\]$') -and
         ((Get-Content -LiteralPath (Join-Path $repo '.codex/agents/gate-runner.toml') -Raw) -match '(?m)^model = "custom-codex"$'))

    $repo = New-TargetRepo
    $repos += $repo
    $legacyConfigPath = Join-Path $repo 'harness.yml'
    Set-Content -LiteralPath $legacyConfigPath -Encoding UTF8 -Value @(
        'harnessVersion: 0.2.0'
        'agents:'
        '  tiers:'
        '    fast:'
        '      claude: inherit'
    )
    $output = Invoke-Install -Repo $repo -Platform 'claude'
    $installExit = $LASTEXITCODE
    $legacyConfig = Get-Content -LiteralPath $legacyConfigPath -Raw
    $normalizedOutput = [regex]::Replace($output, '[\r\n]+(?:\s+\|)?\s*', ' ')
    $c1Exit = $installExit -eq 1
    $c1Phrase = [bool]($normalizedOutput -match 'legacy scalar agent tier')
    $c2Guidance = [bool]($normalizedOutput -match "nest 'model:' and 'effort:'")
    $c3Preserved = [bool]($legacyConfig -match '(?m)^harnessVersion: 0\.2\.0\r?$')
    $c4Unstamped = [bool]($legacyConfig -notmatch '(?m)^harnessVersion: 0\.3\.0\r?$')
    Assert-That 'legacy scalar config is rejected by the parser (exit 1 and phrase)' `
        ($c1Exit -and $c1Phrase) `
        ("exit=$installExit expected=1; phrase-match=$c1Phrase")
    Assert-That 'legacy scalar error includes migration guidance after normalisation' `
        $c2Guidance `
        "normalised output did not contain nest 'model:' and 'effort:'"
    Assert-That 'legacy scalar config keeps harnessVersion 0.2.0' `
        $c3Preserved `
        'harness.yml no longer has harnessVersion: 0.2.0'
    Assert-That 'legacy scalar config is not stamped to harnessVersion 0.3.0' `
        $c4Unstamped `
        'harness.yml was stamped with harnessVersion: 0.3.0'

    # ── Codex adapter: consumer-owned files already exist ────────────────────
    # Deliberately NOT the append treatment CLAUDE.md gets. Eleven @import lines are a
    # small reversible addition; a whole ruleset dumped under a repo's own agent
    # instructions is neither, and would contradict them silently.
    $repo = New-TargetRepo -AgentsMd @('# House rules', '', 'Our own agent instructions.')
    $repos += $repo
    # Read from disk rather than rebuilt from the array passed in: Set-Content
    # writes CRLF on Windows and LF elsewhere, so an expectation that hardcodes
    # either one fails on the other platform for a reason that has nothing to do
    # with what install.ps1 did. Compare the file against itself instead.
    $agentsPath = Join-Path $repo 'AGENTS.md'
    $before = Get-Content -LiteralPath $agentsPath -Raw
    $output = Invoke-Install -Repo $repo
    $after = Get-Content -LiteralPath $agentsPath -Raw

    Assert-That 'an existing AGENTS.md is left byte-identical' `
        ($before -ceq $after) `
        'the repo''s own agent instructions were overwritten or appended to'
    Assert-That 'the untouched AGENTS.md is reported for a hand merge' `
        ($output -match 'AGENTS\.md' -and $output -match 'SKIPPED')

    # config.toml remains consumer-owned, while hooks.json remains harness-owned.
    # This also proves .codex is created for hooks even when config.toml prevented
    # the config-install branch from creating that directory.
    $repo = New-TargetRepo
    $repos += $repo
    $codexDir = Join-Path $repo '.codex'
    New-Item -ItemType Directory -Path $codexDir -Force | Out-Null
    $codexConfigPath = Join-Path $codexDir 'config.toml'
    Set-Content -LiteralPath $codexConfigPath -Value @('[mcp_servers.house-rules]', 'command = "keep-me"') -Encoding UTF8
    $before = [System.IO.File]::ReadAllBytes($codexConfigPath)
    $output = Invoke-Install -Repo $repo -Platform 'all'
    $after = [System.IO.File]::ReadAllBytes($codexConfigPath)

    Assert-That 'an existing Codex config.toml is byte-identical while hooks install' `
        (([System.Linq.Enumerable]::SequenceEqual($before, $after)) -and
         (Test-Path (Join-Path $codexDir 'hooks.json'))) `
        'config.toml is consumer-owned; hooks.json must still be synchronized'
    Assert-That 'the existing Codex config is reported as SKIPPED' `
        ($output -match 'config\.toml' -and $output -match 'SKIPPED')

    # ── -Platform both keeps its original meaning ────────────────────────────
    # `both` predates Codex. It must still mean cursor + claude, or every pinned
    # invocation silently changes what it installs.
    $repo = New-TargetRepo
    $repos += $repo
    $output = Invoke-Install -Repo $repo -Platform 'both'

    Assert-That '-Platform both writes no Codex skills, hooks, config, or AGENTS.md' `
        ((-not (Test-Path (Join-Path $repo 'AGENTS.md'))) -and
         (-not (Test-Path (Join-Path $repo '.agents/skills'))) -and
         (-not (Test-Path (Join-Path $repo '.codex/agents'))) -and
         (-not (Test-Path (Join-Path $repo '.codex/hooks.json'))) -and
         (-not (Test-Path (Join-Path $repo '.codex/config.toml')))) `
        'both means cursor + claude; widening it would change what a pinned flag does'
    Assert-That '-Platform both generates Claude and Cursor agent profiles' `
        ((@(Get-ChildItem -LiteralPath (Join-Path $repo '.claude/agents') -File -Filter '*.md').Count -eq 7) -and
         (@(Get-ChildItem -LiteralPath (Join-Path $repo '.cursor/agents') -File -Filter '*.md').Count -eq 7))
    Assert-That '-Platform both still writes the Claude adapter' `
        (Test-Path (Join-Path $repo 'CLAUDE.md'))
    Assert-That '-Platform both reports slash syntax and no Codex next step' `
        (($output -match '(?m)^\s+/task <task-id>') -and
         ($output -notmatch '(?m)^\s+\$task <task-id>') -and
         ($output -notmatch 'integration install codex'))

    # ── Security config merge scenarios (a) through (f) ────────────────────────
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)

    # (a) Fresh install (no prior file): merged output matches template, .bak does not exist
    $repo = New-TargetRepo
    $repos += $repo
    Invoke-Install -Repo $repo -Platform 'all' | Out-Null
    $claudeSettingsPath = Join-Path $repo '.claude/settings.json'
    $claudeSettingsBak = "${claudeSettingsPath}.pre-harness.bak"
    $templateClaudeSettings = Get-Content -LiteralPath (Join-Path $harnessRoot 'adapters/claude/settings.json') -Raw | ConvertFrom-Json -AsHashtable
    $installedClaudeSettings = Get-Content -LiteralPath $claudeSettingsPath -Raw | ConvertFrom-Json -AsHashtable
    $aMatch = ($installedClaudeSettings.permissions.allow.Count -eq $templateClaudeSettings.permissions.allow.Count) -and
              ($installedClaudeSettings.Contains('hooks') -and $installedClaudeSettings.hooks.Contains('PreToolUse') -and @($installedClaudeSettings.hooks['PreToolUse']).Count -eq @($templateClaudeSettings.hooks['PreToolUse']).Count)
    Assert-That 'scenario (a): fresh install merged output matches template structure and .bak does not exist' `
        ((-not (Test-Path -LiteralPath $claudeSettingsBak)) -and $aMatch)

    # (b) Reinstall twice clean: harness entries appear exactly once across all 3 adapter files
    Invoke-Install -Repo $repo -Platform 'all' | Out-Null
    $reinstalledClaude = Get-Content -LiteralPath (Join-Path $repo '.claude/settings.json') -Raw | ConvertFrom-Json -AsHashtable
    $reinstalledCursor = Get-Content -LiteralPath (Join-Path $repo '.cursor/hooks.json') -Raw | ConvertFrom-Json -AsHashtable
    $reinstalledCodex  = Get-Content -LiteralPath (Join-Path $repo '.codex/hooks.json') -Raw | ConvertFrom-Json -AsHashtable
    $templateCursor    = Get-Content -LiteralPath (Join-Path $harnessRoot 'adapters/cursor/hooks.json') -Raw | ConvertFrom-Json -AsHashtable
    $templateCodex     = Get-Content -LiteralPath (Join-Path $harnessRoot 'adapters/codex/hooks.json') -Raw | ConvertFrom-Json -AsHashtable
    
    $cursorCountBefore = (@($templateCursor.hooks.Keys | ForEach-Object { $templateCursor.hooks[$_] })).Count
    $cursorCountAfter  = (@($reinstalledCursor.hooks.Keys | ForEach-Object { $reinstalledCursor.hooks[$_] })).Count
    
    $bMatch = ($reinstalledClaude.permissions.allow.Count -eq $templateClaudeSettings.permissions.allow.Count) -and
              ($reinstalledClaude.Contains('hooks') -and $reinstalledClaude.hooks.Contains('PreToolUse') -and @($reinstalledClaude.hooks['PreToolUse']).Count -eq @($templateClaudeSettings.hooks['PreToolUse']).Count) -and
              ($reinstalledCursor.Contains('hooks') -and $cursorCountAfter -eq $cursorCountBefore) -and
              ($reinstalledCodex.Contains('hooks') -and $reinstalledCodex.hooks.Contains('UserPromptSubmit') -and @($reinstalledCodex.hooks['UserPromptSubmit']).Count -eq @($templateCodex.hooks['UserPromptSubmit']).Count)
    Assert-That 'scenario (b): reinstall twice clean keeps harness entries exactly once in all adapter files' $bMatch

    # (c) Pre-seeded custom deny+ask+custom hooks across .claude/.cursor/.codex (incl commandWindows)
    $repo = New-TargetRepo
    $repos += $repo
    $claudeDir = Join-Path $repo '.claude'
    $cursorDir = Join-Path $repo '.cursor'
    $codexDir  = Join-Path $repo '.codex'
    New-Item -ItemType Directory -Path $claudeDir, $cursorDir, $codexDir -Force | Out-Null
    
    $seededClaude = [ordered]@{
        permissions = [ordered]@{
            allow = @('Bash(git status)')
            deny = @('Bash(rm -rf /)')
            ask = @('Bash(sudo *)')
        }
        hooks = [ordered]@{
            PreToolUse = @(
                [ordered]@{
                    matcher = 'Write'
                    hooks = @([ordered]@{ type = 'command'; command = 'pwsh ./custom-claude.ps1' })
                }
            )
        }
    }
    $seededCursor = [ordered]@{
        version = 1
        hooks = [ordered]@{
            PreToolUse = @([ordered]@{ command = 'pwsh ./custom-cursor.ps1' })
        }
    }
    $seededCodex = [ordered]@{
        hooks = [ordered]@{
            UserPromptSubmit = @([ordered]@{ command = 'pwsh ./custom-codex.ps1'; commandWindows = 'powershell.exe ./custom-codex.ps1' })
        }
    }
    [System.IO.File]::WriteAllText((Join-Path $claudeDir 'settings.json'), ($seededClaude | ConvertTo-Json -Depth 10), $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $cursorDir 'hooks.json'), ($seededCursor | ConvertTo-Json -Depth 10), $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $codexDir 'hooks.json'), ($seededCodex | ConvertTo-Json -Depth 10), $utf8NoBom)

    Invoke-Install -Repo $repo -Platform 'all' | Out-Null
    Invoke-Install -Repo $repo -Platform 'all' | Out-Null

    $afterClaude = Get-Content -LiteralPath (Join-Path $claudeDir 'settings.json') -Raw | ConvertFrom-Json -AsHashtable
    $afterCursor = Get-Content -LiteralPath (Join-Path $cursorDir 'hooks.json') -Raw | ConvertFrom-Json -AsHashtable
    $afterCodex  = Get-Content -LiteralPath (Join-Path $codexDir 'hooks.json') -Raw | ConvertFrom-Json -AsHashtable

    $cMatchClaude = ($afterClaude.permissions.deny -contains 'Bash(rm -rf /)') -and ($afterClaude.permissions.ask -contains 'Bash(sudo *)')
    $cMatchCursor = [bool]($afterCursor.hooks.PreToolUse | Where-Object { $_.command -eq 'pwsh ./custom-cursor.ps1' })
    $cMatchCodex  = [bool]($afterCodex.hooks.UserPromptSubmit | Where-Object { $_.command -eq 'pwsh ./custom-codex.ps1' -and $_.commandWindows -eq 'powershell.exe ./custom-codex.ps1' })
    Assert-That 'scenario (c): pre-seeded custom entries and hooks (incl commandWindows) present across hosts after two installs' `
        ([bool]$cMatchClaude -and [bool]$cMatchCursor -and [bool]$cMatchCodex)

    # (d) Consumer deny matching harness allow: WARNING in stdout AND deny entry survives in file
    $repo = New-TargetRepo
    $repos += $repo
    $claudeDir = Join-Path $repo '.claude'
    New-Item -ItemType Directory -Path $claudeDir -Force | Out-Null
    $conflictSettingsPath = Join-Path $claudeDir 'settings.json'
    $templateAllowFirst = $templateClaudeSettings.permissions.allow[0]
    $conflictObj = [ordered]@{
        permissions = [ordered]@{
            deny = @($templateAllowFirst)
        }
    }
    [System.IO.File]::WriteAllText($conflictSettingsPath, ($conflictObj | ConvertTo-Json -Depth 10), $utf8NoBom)
    $conflictOutput = Invoke-Install -Repo $repo -Platform 'claude'
    $conflictRead = Get-Content -LiteralPath $conflictSettingsPath -Raw | ConvertFrom-Json -AsHashtable
    Assert-That 'scenario (d): conflict produces WARNING in stdout and consumer deny survives in file' `
        (($conflictOutput -match 'WARNING:.+permission conflict') -and ($conflictRead.permissions.deny -contains $templateAllowFirst))

    # (e) Malformed JSON: WARNING, live file unchanged, .bak NOT overwritten / created if parse fails prior
    $repo = New-TargetRepo
    $repos += $repo
    $claudeDir = Join-Path $repo '.claude'
    New-Item -ItemType Directory -Path $claudeDir -Force | Out-Null
    $malformedSettingsPath = Join-Path $claudeDir 'settings.json'
    $goodContent = '{"permissions":{"deny":["Bash(good)"]}}'
    $malformedContent = '{ "permissions": { "allow": [ "invalid json without closing brace"'
    
    # Pre-seed with good content and install to create a valid .bak
    [System.IO.File]::WriteAllText($malformedSettingsPath, $goodContent, $utf8NoBom)
    Invoke-Install -Repo $repo -Platform 'claude' | Out-Null
    $bakPath = "${malformedSettingsPath}.pre-harness.bak"
    $goodBakContent = [System.IO.File]::ReadAllText($bakPath)

    # Corrupt the consumer file and run install again
    [System.IO.File]::WriteAllText($malformedSettingsPath, $malformedContent, $utf8NoBom)
    $malformedOutput = Invoke-Install -Repo $repo -Platform 'claude'
    $liveContentAfter = [System.IO.File]::ReadAllText($malformedSettingsPath)
    $bakContentAfter = [System.IO.File]::ReadAllText($bakPath)

    Assert-That 'scenario (e): malformed JSON emits WARNING, leaves live file unchanged, and .bak is NOT overwritten' `
        (($malformedOutput -match 'WARNING: malformed JSON') -and
         ($liveContentAfter -eq $malformedContent) -and
         ($bakContentAfter -eq $goodBakContent))

    # (f) Real write-failure rollback test via Merge-HarnessJsonFile dot-sourcing
    $repo = New-TargetRepo
    $repos += $repo
    $claudeDir = Join-Path $repo '.claude'
    New-Item -ItemType Directory -Path $claudeDir -Force | Out-Null
    $rollbackSettingsPath = Join-Path $claudeDir 'settings.json'
    $initialContent = '{"permissions":{"deny":["Bash(initial)"]}}'
    [System.IO.File]::WriteAllText($rollbackSettingsPath, $initialContent, $utf8NoBom)
    
    # Dot-source install.ps1 functions by setting dummy args if needed or loading script scope
    # Create invalid template file that parses valid initially but fails merge roundtrip or mock invalid output
    $invalidTemplatePath = Join-Path $repo 'invalid-template.json'
    [System.IO.File]::WriteAllText($invalidTemplatePath, '{"permissions":"not-an-object"}', $utf8NoBom)

    # Dot-source install.ps1 helper functions in a child scope or directly
    $scriptBlock = [scriptblock]::Create(". '$installer' -TargetRepo '$repo' -WhatIf; Merge-HarnessJsonFile -TargetPath '$rollbackSettingsPath' -TemplatePath '$invalidTemplatePath' -DisplayName 'test'")
    $rollbackFailed = $false
    try {
        & $scriptBlock
    }
    catch {
        $rollbackFailed = $true
    }

    $restoredContent = [System.IO.File]::ReadAllText($rollbackSettingsPath)
    Assert-That 'scenario (f): real rollback restores live file from .bak on round-trip / merge failure' `
        ($rollbackFailed -and ($restoredContent -eq $initialContent))

    # ── install-gates.ps1 ships the selector self-test ───────────────────────
    # Test-MutationTestSelection.ps1 is the self-test for _mutation-test-selection.ps1.
    # It lived in the pack and ran in this repo's own CI, but was never listed in
    # install-gates.ps1's $gateScripts, so every consumer install silently omitted
    # it while installing the selector it tests.
    $repo = New-TargetRepo
    $repos += $repo
    $gateInstaller = Join-Path $harnessRoot 'packs/dotnet/scripts/install-gates.ps1'
    $gateSource = Join-Path $harnessRoot 'packs/dotnet/scripts/Test-MutationTestSelection.ps1'
    & pwsh -NoProfile -File $gateInstaller $repo *>&1 | Out-String | Out-Null
    $gateSelfTest = Join-Path $repo 'scripts/Test-MutationTestSelection.ps1'
    $selectorInstalled = Join-Path $repo 'scripts/_mutation-test-selection.ps1'
    Assert-That 'install-gates.ps1 copies the static test selector' `
        (Test-Path -LiteralPath $selectorInstalled) `
        "scripts/_mutation-test-selection.ps1 missing from $repo"
    Assert-That 'install-gates.ps1 copies Test-MutationTestSelection.ps1' `
        (Test-Path -LiteralPath $gateSelfTest) `
        "scripts/Test-MutationTestSelection.ps1 missing from $repo"
    Assert-That 'the installed selector self-test matches the pack byte for byte' `
        ((Test-Path -LiteralPath $gateSelfTest) -and
         [System.Linq.Enumerable]::SequenceEqual(
            [System.IO.File]::ReadAllBytes($gateSource),
            [System.IO.File]::ReadAllBytes($gateSelfTest))) `
        'scripts/Test-MutationTestSelection.ps1 differs from the pack copy'

    # Test-PropertyGate.ps1 is the self-test for the shared-build property gate.
    # Like the selector self-test, it must ship with the gate it covers.
    $repo = New-TargetRepo
    $repos += $repo
    & pwsh -NoProfile -File $gateInstaller $repo *>&1 | Out-String | Out-Null
    $propertyGateSource = Join-Path $harnessRoot 'packs/dotnet/scripts/Test-PropertyGate.ps1'
    $propertyGateTest = Join-Path $repo 'scripts/Test-PropertyGate.ps1'
    Assert-That 'install-gates.ps1 copies Test-PropertyGate.ps1' `
        (Test-Path -LiteralPath $propertyGateTest) `
        "scripts/Test-PropertyGate.ps1 missing from $repo"
    Assert-That 'the installed property gate self-test matches the pack byte for byte' `
        ((Test-Path -LiteralPath $propertyGateTest) -and
         [System.Linq.Enumerable]::SequenceEqual(
            [System.IO.File]::ReadAllBytes($propertyGateSource),
            [System.IO.File]::ReadAllBytes($propertyGateTest))) `
        'scripts/Test-PropertyGate.ps1 differs from the pack copy'

    # ── stryker-config.json key order is stable and consumer-owned ────────────
    # The render used a plain hashtable, so the keys it owns were re-appended in
    # an order that varied between processes: re-installs showed a diff with no
    # value change. Two separate install processes must agree byte for byte.
    $repo = New-TargetRepo
    $repos += $repo
    $strykerPath = Join-Path $repo 'stryker-config.json'
    Invoke-Install -Repo $repo | Out-Null
    $firstRender = [System.IO.File]::ReadAllBytes($strykerPath)
    Invoke-Install -Repo $repo | Out-Null
    $secondRender = [System.IO.File]::ReadAllBytes($strykerPath)
    Assert-That 'a reinstall leaves stryker-config.json byte-identical' `
        ([System.Linq.Enumerable]::SequenceEqual($firstRender, $secondRender)) `
        ('the rendered key order changed between two installs: ' +
         (Get-Content -LiteralPath $strykerPath -Raw))

    # Keys the repo already had must keep their position; only genuinely new keys
    # are appended. 'reporters' first and 'thresholds' before 'test-runner' is the
    # opposite of the harness template's order on purpose.
    $repo = New-TargetRepo
    $repos += $repo
    $ownedStrykerPath = Join-Path $repo 'stryker-config.json'
    $ownedStryker = @'
{
  "stryker-config": {
    "reporters": ["progress"],
    "thresholds": { "high": 90, "low": 80, "break": 80 },
    "test-runner": "vstest",
    "since": { "target": "origin/main" },
    "ignore-methods": ["ToString"]
  }
}
'@
    [System.IO.File]::WriteAllText($ownedStrykerPath, $ownedStryker + "`n", [System.Text.UTF8Encoding]::new($false))
    Invoke-Install -Repo $repo | Out-Null
    $ownedNode = (Get-Content -LiteralPath $ownedStrykerPath -Raw | ConvertFrom-Json).'stryker-config'
    $ownedOrder = @($ownedNode.PSObject.Properties | ForEach-Object Name) -join ','
    Assert-That 'a consumer''s own stryker-config.json key order survives install' `
        ($ownedOrder -eq 'reporters,thresholds,test-runner,since,ignore-methods') `
        "key order after install was '$ownedOrder'"
    Assert-That 'the consumer''s own stryker-config.json values are preserved' `
        (($ownedNode.reporters -join ',') -eq 'progress' -and
         ($ownedNode.'ignore-methods' -join ',') -eq 'ToString' -and
         $ownedNode.'test-runner' -eq 'vstest')

    # ── Copy-Tree reports only writes that happened ─────────────────────────
    $repo = New-TargetRepo
    $repos += $repo
    $whatIfInstall = & pwsh -NoProfile -NonInteractive -File $installer $repo -WhatIf *>&1 | Out-String
    $whatIfInstallExit = $LASTEXITCODE
    Assert-That 'install.ps1 -WhatIf does not claim the pipeline rules synced' `
        ($whatIfInstallExit -eq 0 -and $whatIfInstall -notmatch 'github-workflow\.mdc\s+SYNCED') `
        "exit $whatIfInstallExit"
    Assert-That 'install.ps1 -WhatIf marks the pipeline Copy-Tree as WHATIF' `
        ($whatIfInstall -match 'rules -> \.cursor/rules \(Claude @imports these\)\s+WHATIF') `
        'the synced tree must say it was not written'

    $fakeHarness = Join-Path ([System.IO.Path]::GetTempPath()) ("harness-missing-pipeline-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $fakeHarness -Force | Out-Null
    $repos += $fakeHarness
    Get-ChildItem -LiteralPath $harnessRoot -Force |
        Where-Object { $_.Name -notin @('.git', 'artifacts', 'fixtures') } |
        ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $fakeHarness -Recurse -Force }
    Remove-Item -LiteralPath (Join-Path $fakeHarness 'rules/pipeline') -Recurse -Force
    $repo = New-TargetRepo
    $repos += $repo
    $missingPipelineOut = & pwsh -NoProfile -NonInteractive -File (Join-Path $fakeHarness 'install.ps1') $repo *>&1 | Out-String
    $missingPipelineExit = $LASTEXITCODE
    Assert-That 'missing pipeline rules are reported MISSING, not also github-workflow synced' `
        ($missingPipelineExit -eq 0 -and
         $missingPipelineOut -match 'rules -> \.cursor/rules \(Claude @imports these\)\s+MISSING' -and
         $missingPipelineOut -notmatch 'github-workflow\.mdc\s+SYNCED') `
        "exit $missingPipelineExit"

    $declineAnswers = (1..300 | ForEach-Object { 'n' })
    $repo = New-TargetRepo
    $repos += $repo
    $declinedInstallOut = ($declineAnswers | & pwsh -NoProfile -File $installer $repo -Confirm 2>&1 | Out-String)
    Assert-That 'install.ps1 declined -Confirm does not claim pipeline rules synced' `
        ($declinedInstallOut -notmatch 'github-workflow\.mdc\s+SYNCED' -and
         $declinedInstallOut -match 'rules -> \.cursor/rules \(Claude @imports these\)\s+SKIPPED') `
        'a declined Copy-Tree must be reported as skipped'

    # ── Get-TargetFrameworkLabel ignores bin/obj with either separator ──────
    $tokens = $null
    $parseErrors = $null
    $installerAst = [System.Management.Automation.Language.Parser]::ParseFile($installer, [ref]$tokens, [ref]$parseErrors)
    $tfmAst = $installerAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-TargetFrameworkLabel'
        }, $true)
    $tfmFunction = [scriptblock]::Create($tfmAst.Extent.Text)
    $harnessConfigPath = Join-Path $PSScriptRoot '_harness-config.ps1'
    foreach ($separator in @('/', '\')) {
        $fakeRepo = "FakeRoot${separator}repo"
        $fakeFiles = @(
            "FakeRoot${separator}repo${separator}App.csproj",
            "FakeRoot${separator}repo${separator}src${separator}obj${separator}Debug${separator}Obj.csproj",
            "FakeRoot${separator}repo${separator}src${separator}bin${separator}Debug${separator}Bin.csproj"
        )
        $tfmLabel = & {
            param($fakeRepo, $fakeFiles, $harnessConfigPath, $tfmFunction)
            . $harnessConfigPath
            function Get-ChildItem {
                param([string]$LiteralPath, [switch]$Recurse, [switch]$File, [string]$Filter, [object]$ErrorAction)
                $fakeFiles | ForEach-Object { [pscustomobject]@{ FullName = $_ } }
            }
            function Test-Path { param([string]$Path) return ($Path -notlike '*Directory.Build.props') }
            function Get-Content {
                param([string]$LiteralPath, [switch]$Raw)
                if ($LiteralPath -like '*Obj.csproj' -or $LiteralPath -like '*Bin.csproj') {
                    return '<TargetFramework>net48</TargetFramework>'
                }
                return '<TargetFramework>net8.0</TargetFramework>'
            }
            . $tfmFunction
            Get-TargetFrameworkLabel -Repo $fakeRepo
        } $fakeRepo $fakeFiles $harnessConfigPath $tfmFunction
        Assert-That "bin and obj csproj files are excluded with '$separator' separators" `
            ($tfmLabel -eq '.NET 8') `
            "got '$tfmLabel'"
    }

    # ── install-gates.ps1 help, argument validation, and skipped writes ─────
    $gateInstaller = Join-Path $harnessRoot 'packs/dotnet/scripts/install-gates.ps1'
    $gateHelpOut = & pwsh -NoProfile -NonInteractive -File $gateInstaller -Help *>&1 | Out-String
    $gateHelpExit = $LASTEXITCODE
    Assert-That 'install-gates.ps1 -Help works without a TargetRepo' `
        ($gateHelpExit -eq 0 -and $gateHelpOut -match 'Usage: install-gates\.ps1') `
        "exit $gateHelpExit"
    $gateMissingOut = & pwsh -NoProfile -NonInteractive -File $gateInstaller *>&1 | Out-String
    $gateMissingExit = $LASTEXITCODE
    Assert-That 'install-gates.ps1 without TargetRepo fails with a clear message' `
        ($gateMissingExit -ne 0 -and $gateMissingOut -match 'Target repo is required') `
        "exit $gateMissingExit"

    $repo = New-TargetRepo
    $repos += $repo
    $gateWhatIfOut = & pwsh -NoProfile -NonInteractive -File $gateInstaller $repo -WhatIf *>&1 | Out-String
    $gateWhatIfExit = $LASTEXITCODE
    Assert-That 'install-gates.ps1 -WhatIf writes no files' `
        ($gateWhatIfExit -eq 0 -and
         -not (Test-Path (Join-Path $repo 'scripts')) -and
         -not (Test-Path (Join-Path $repo 'Directory.Build.props')) -and
         -not (Test-Path (Join-Path $repo '.editorconfig'))) `
        "exit $gateWhatIfExit"
    Assert-That 'install-gates.ps1 -WhatIf reports gate scripts as WHATIF' `
        ($gateWhatIfOut -match 'scripts/_gate-common\.ps1\s+WHATIF' -and
         $gateWhatIfOut -notmatch 'scripts/_gate-common\.ps1\s+(ADDED|UPDATED)') `
        'a skipped copy must not be reported as added or updated'
    Assert-That 'install-gates.ps1 -WhatIf reports config and editorconfig as WHATIF' `
        ($gateWhatIfOut -match 'Directory\.Build\.props\s+WHATIF' -and
         $gateWhatIfOut -match '\.editorconfig\s+WHATIF' -and
         $gateWhatIfOut -notmatch 'Directory\.Build\.props\s+ADDED' -and
         $gateWhatIfOut -notmatch '\.editorconfig\s+ADDED') `
        'a skipped config write must not be reported as added'

    $repo = New-TargetRepo
    $repos += $repo
    $gateDeclinedOut = ($declineAnswers | & pwsh -NoProfile -File $gateInstaller $repo -Confirm 2>&1 | Out-String)
    Assert-That 'install-gates.ps1 declined -Confirm writes no gate files' `
        (-not (Test-Path (Join-Path $repo 'scripts')))
    Assert-That 'install-gates.ps1 declined -Confirm reports SKIPPED, not ADDED' `
        ($gateDeclinedOut -match 'scripts/_gate-common\.ps1\s+SKIPPED' -and
         $gateDeclinedOut -match 'Directory\.Build\.props\s+SKIPPED' -and
         $gateDeclinedOut -match '\.editorconfig\s+SKIPPED' -and
         $gateDeclinedOut -notmatch 'scripts/_gate-common\.ps1\s+(ADDED|UPDATED)' -and
         $gateDeclinedOut -notmatch 'Directory\.Build\.props\s+ADDED' -and
         $gateDeclinedOut -notmatch '\.editorconfig\s+ADDED') `
        'a declined write must not be reported as added or updated'
}
finally {
    foreach ($r in $repos) {
        Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
if ($failures -gt 0) {
    Write-Host "$failures of $checks checks FAILED." -ForegroundColor Red
    exit 1
}

Write-Host "All $checks checks passed."
exit 0
