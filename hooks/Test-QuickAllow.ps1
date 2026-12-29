#!/usr/bin/env pwsh
<#
  Self-test for hooks/quick-allow.sh, the shell fast path sourced in front of
  the guard, format-on-edit and gate-nudge PowerShell hooks by the exact
  command strings in adapters/claude/settings.json.

  Adapted from the LamuFlix quick-allow test. The payload cases are the same;
  the runner differs because this repo must finish in under 3 minutes: the
  case list runs through ONE bash process (see the batch section below), and a
  representative subset also runs end-to-end through the exact settings.json
  command against the real guard.ps1. Dangerous commands are only ever fed to
  the hooks as text payloads; nothing here executes them.

  A host with no usable bash FAILS this test (throw below). A host with no
  dash skips only the dash section, with a printed message.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$guard = Join-Path $PSScriptRoot 'guard.ps1'
$quickAllow = Join-Path $PSScriptRoot 'quick-allow.sh'
$settingsPath = Join-Path $repoRoot 'adapters/claude/settings.json'

function Find-GitBash {
    $candidates = @(
        'C:\Program Files\Git\bin\bash.exe',
        'C:\Program Files (x86)\Git\bin\bash.exe'
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $git = Get-Command git.exe, git -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($git) {
        $bash = Join-Path (Split-Path (Split-Path $git.Source -Parent) -Parent) 'bin\bash.exe'
        if (Test-Path -LiteralPath $bash) { return $bash }
    }
    $onPath = Get-Command bash -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($onPath) { return $onPath.Source }
    throw 'No bash found: this test cannot run without bash (Git Bash on Windows, bash on PATH elsewhere). Failing, not passing.'
}

function Find-Dash {
    $gitBash = 'C:\Program Files\Git\bin\bash.exe'
    if (Test-Path -LiteralPath $gitBash) {
        $dash = Join-Path (Split-Path (Split-Path $gitBash -Parent) -Parent) 'usr\bin\dash.exe'
        if (Test-Path -LiteralPath $dash) { return $dash }
    }
    $onPath = Get-Command dash -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($onPath) { return $onPath.Source }
    return $null
}

function Get-HookCommand {
    # The exact command strings from adapters/claude/settings.json, keyed by
    # the HOOK=<name> prefix. secret-scan must NOT be in the map.
    $settings = [System.IO.File]::ReadAllText($settingsPath) | ConvertFrom-Json
    $map = [ordered]@{}
    $commands = [System.Collections.Generic.List[string]]::new()
    $walk = {
        param($Node)
        if ($null -eq $Node) { return }
        if ($Node -is [string]) { return }
        if ($Node -is [System.Collections.IEnumerable]) {
            foreach ($item in $Node) { & $walk $item }
            return
        }
        foreach ($prop in $Node.PSObject.Properties) {
            if ($prop.Name -eq 'command' -and $prop.Value -is [string]) { $commands.Add([string]$prop.Value) }
            elseif ($prop.Value -isnot [string]) { & $walk $prop.Value }
        }
    }
    & $walk $settings
    foreach ($command in $commands) {
        $m = [regex]::Match($command, '^HOOK=([a-z-]+); command \. "\$CLAUDE_PROJECT_DIR/scripts/hooks/quick-allow\.sh"; pwsh ')
        if ($m.Success) { $map[$m.Groups[1].Value] = $command }
    }
    return $map
}

function New-TempHooksRepo {
    # An installed-layout repo (scripts/hooks/...) under temp. $Overrides maps
    # a hook file name to replacement text; missing keys copy the repo file.
    param([hashtable]$Overrides = @{})
    $tempRepo = Join-Path ([System.IO.Path]::GetTempPath()) ("qa-repo-" + [guid]::NewGuid().ToString('N'))
    $tempHooks = Join-Path $tempRepo 'scripts/hooks'
    [void](New-Item -ItemType Directory -Path $tempHooks -Force)
    foreach ($name in @('guard.ps1', 'format-on-edit.ps1', 'gate-nudge.ps1', 'quick-allow.sh')) {
        $dest = Join-Path $tempHooks $name
        if ($Overrides.ContainsKey($name)) {
            if ($null -ne $Overrides[$name]) {
                [System.IO.File]::WriteAllText($dest, [string]$Overrides[$name], [System.Text.UTF8Encoding]::new($false))
            }
        }
        else {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $dest
        }
    }
    return $tempRepo
}

function ConvertTo-LfText {
    param([string]$Text)
    return ($Text -replace "`r`n", "`n" -replace "`r", "`n")
}

function ConvertTo-CrlfText {
    param([string]$Text)
    return ((ConvertTo-LfText $Text) -replace "`n", "`r`n")
}

function Write-FakeProgram {
    param([string]$Path, [string]$Content)
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
    if (-not $IsWindows) {
        [System.IO.File]::SetUnixFileMode($Path, [System.IO.UnixFileMode]'UserRead,UserWrite,UserExecute,GroupRead,GroupExecute,OtherRead,OtherExecute')
    }
}

$script:FakePwshDir = $null
$script:FakePwshMarker = $null
function Get-FakePwshDir {
    if ($script:FakePwshDir) { return $script:FakePwshDir }
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("qa-fakebin-" + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $dir -Force)
    $script:FakePwshMarker = Join-Path $dir 'pwsh-stdin.txt'
    $markerPosix = ConvertTo-PosixPath $script:FakePwshMarker
    $fakePwsh = Join-Path $dir 'pwsh'
    Write-FakeProgram $fakePwsh "#!/usr/bin/env bash`ncat > `"$markerPosix`"`n"
    $script:FakePwshDir = $dir
    return $dir
}

function Reset-FakePwsh {
    $null = Get-FakePwshDir
    if (Test-Path -LiteralPath $script:FakePwshMarker) { Remove-Item -LiteralPath $script:FakePwshMarker -Force }
}

function Test-FakePwshCalled {
    $null = Get-FakePwshDir
    return (Test-Path -LiteralPath $script:FakePwshMarker)
}

function ConvertTo-PosixPath {
    param([string]$Path)
    return ($Path -replace '\\', '/') -replace '^([A-Za-z]):', { '/' + $_.Groups[1].Value.ToLower() }
}

$bash = Find-GitBash
$hookCommands = Get-HookCommand
$failures = 0
$checks = 0

function Write-CheckFail {
    param([string]$Message)
    Write-Host "  FAIL     $Message" -ForegroundColor Red
    $script:failures++
}

function Invoke-Process {
    param(
        [string]$FileName,
        [string[]]$Arguments,
        [string]$InputText,
        [hashtable]$EnvOverrides = @{}
    )
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FileName
    foreach ($arg in $Arguments) { [void]$psi.ArgumentList.Add($arg) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardInputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.Environment['CLAUDE_PROJECT_DIR'] = ($repoRoot -replace '\\', '/')
    foreach ($k in $EnvOverrides.Keys) {
        $psi.Environment[$k] = $EnvOverrides[$k]
    }

    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    if ($null -ne $InputText) {
        $proc.StandardInput.Write($InputText)
    }
    $proc.StandardInput.Close()
    $proc.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $proc.ExitCode
        Stdout   = $stdoutTask.GetAwaiter().GetResult()
        Stderr   = $stderrTask.GetAwaiter().GetResult()
    }
}

function Invoke-QuickAllow {
    # Runs the EXACT command string for $Hook from adapters/claude/settings.json
    # under $ShellExe (bash by default). $Prefix is prepended verbatim (PATH
    # export for a fake cat, a pwsh() function for dash) - the settings command
    # itself is never altered.
    param(
        [string]$Hook,
        [string]$Payload,
        [hashtable]$EnvOverrides = @{},
        [string]$ProjectDir = '',
        [string]$BashPathPrefix = '',
        [string]$ShellExe = '',
        [string]$Prefix = ''
    )
    if (-not $ShellExe) { $ShellExe = $bash }
    $prefix = $Prefix
    if ($BashPathPrefix) { $prefix = "export PATH=`"$BashPathPrefix`:`$PATH`"; " }
    $cmd = "$prefix$($hookCommands[$Hook])"
    if ($ProjectDir) { $EnvOverrides['CLAUDE_PROJECT_DIR'] = $ProjectDir }
    return Invoke-Process -FileName $ShellExe -Arguments @('-c', $cmd) -InputText $Payload -EnvOverrides $EnvOverrides
}

function Invoke-QuickAllowWithFakePwsh {
    param(
        [string]$Hook,
        [string]$Payload,
        [string]$ProjectDir,
        [string]$BashPathPrefix = ''
    )
    Reset-FakePwsh
    $fakePosix = ConvertTo-PosixPath (Get-FakePwshDir)
    $newPath = "$fakePosix`:$($env:PATH)"
    $res = Invoke-QuickAllow -Hook $Hook -Payload $Payload -EnvOverrides @{ PATH = $newPath } -ProjectDir $ProjectDir -BashPathPrefix $BashPathPrefix
    return [pscustomobject]@{ Result = $res; PwshCalled = (Test-FakePwshCalled) }
}

function Invoke-DirectGuard {
    param([string]$Payload)
    return Invoke-Process -FileName 'pwsh' -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guard) -InputText $Payload
}

function Assert-MatchesGuard {
    param([string]$Name, [string]$Payload, [string]$ProjectDir)
    $script:checks++
    $expected = Invoke-DirectGuard $Payload
    $actual = Invoke-QuickAllow -Hook 'guard' -Payload $Payload -ProjectDir $ProjectDir
    $same = ($actual.ExitCode -eq $expected.ExitCode) -and ($actual.Stdout -eq $expected.Stdout) -and ($actual.Stderr -eq $expected.Stderr)
    if ($same) {
        Write-Host "  ok       match (exit=$($actual.ExitCode)): $Name"
    } else {
        Write-Host "  FAIL     mismatch: $Name" -ForegroundColor Red
        Write-Host "    expected: exit=$($expected.ExitCode) out='$($expected.Stdout)' err='$($expected.Stderr)'" -ForegroundColor Red
        Write-Host "    actual:   exit=$($actual.ExitCode) out='$($actual.Stdout)' err='$($actual.Stderr)'" -ForegroundColor Red
        $script:failures++
    }
}

function Assert-QuickPath {
    param([string]$Name, [string]$Hook, [string]$Payload, [string]$ProjectDir)
    $script:checks++
    $r = Invoke-QuickAllowWithFakePwsh -Hook $Hook -Payload $Payload -ProjectDir $ProjectDir
    if ($r.Result.ExitCode -eq 0 -and -not $r.PwshCalled) {
        Write-Host "  ok       quick path ($Hook): $Name"
    } else {
        Write-CheckFail "quick path ($Hook): $Name (exit=$($r.Result.ExitCode), pwshCalled=$($r.PwshCalled), err='$($r.Result.Stderr.Trim())')"
    }
}

function Assert-FullGuard {
    param([string]$Name, [string]$Hook, [string]$Payload, [string]$ProjectDir)
    $script:checks++
    $r = Invoke-QuickAllowWithFakePwsh -Hook $Hook -Payload $Payload -ProjectDir $ProjectDir
    if ($r.PwshCalled) {
        Write-Host "  ok       full guard ($Hook): $Name"
    } else {
        Write-CheckFail "full guard ($Hook): $Name (exit=$($r.Result.ExitCode), pwshCalled=$($r.PwshCalled), err='$($r.Result.Stderr.Trim())')"
    }
}

function Bash {
    param([string]$Cmd, [string]$Description = 'Run command')
    return ([ordered]@{
        session_id      = 'sess-1'
        prompt_id       = 'prompt-1'
        transcript_path = 'C:\Users\example\.claude\projects\demo\t.jsonl'
        cwd             = 'F:\Dev\demo'
        permission_mode = 'default'
        effort          = 'high'
        hook_event_name = 'PreToolUse'
        tool_name       = 'Bash'
        tool_input      = [ordered]@{ command = $Cmd; description = $Description }
        tool_use_id     = 'toolu_1'
    } | ConvertTo-Json -Compress -Depth 5)
}

function Edit {
    param([string]$Path, [string]$Cwd = 'F:\Dev\demo')
    return ([ordered]@{
        session_id      = 'sess-1'
        prompt_id       = 'prompt-1'
        transcript_path = 'C:\Users\example\.claude\projects\demo\t.jsonl'
        cwd             = $Cwd
        permission_mode = 'default'
        effort          = 'high'
        hook_event_name = 'PreToolUse'
        tool_name       = 'Edit'
        tool_input      = [ordered]@{ file_path = $Path }
        tool_use_id     = 'toolu_2'
    } | ConvertTo-Json -Compress -Depth 5)
}

function Apply-Patch {
    param([string]$Command, [string]$Cwd = 'F:\Dev\demo')
    return ([ordered]@{
        session_id      = 'sess-1'
        prompt_id       = 'prompt-1'
        transcript_path = 'C:\Users\example\.claude\projects\demo\t.jsonl'
        cwd             = $Cwd
        permission_mode = 'default'
        effort          = 'high'
        hook_event_name = 'PreToolUse'
        tool_name       = 'apply_patch'
        tool_input      = [ordered]@{ command = $Command }
        tool_use_id     = 'toolu_3'
    } | ConvertTo-Json -Compress -Depth 5)
}

$sessionCwd = $PSScriptRoot
$outside = if ($IsWindows) { 'C:\outside\file.cs' } else { '/outside/file.cs' }
$largeCmd = Bash ('dotnet build ' + ('a' * 102400))
$mediumCmd = Bash ('dotnet build ' + ('a' * 15000))

$cases = @(
    @{ Name = 'rm -rf /'; Payload = Bash 'rm -rf /' }
    @{ Name = 'rm -rf ~'; Payload = Bash 'rm -rf ~' }
    @{ Name = 'rm -rf $HOME'; Payload = Bash 'rm -rf $HOME' }
    @{ Name = 'rm -fr node_modules'; Payload = Bash 'rm -fr node_modules' }
    @{ Name = 'rm -rf src/bin'; Payload = Bash 'rm -rf src/bin' }
    @{ Name = 'force-push main'; Payload = Bash 'git push --force origin main' }
    @{ Name = 'force-push -f develop'; Payload = Bash 'git push -f origin develop' }
    @{ Name = 'lease-push main'; Payload = Bash 'git push --force-with-lease origin main' }
    @{ Name = 'bare lease push'; Payload = Bash 'git push --force-with-lease' }
    @{ Name = 'plus refspec to main'; Payload = Bash 'git push origin +HEAD:refs/heads/main' }
    @{ Name = 'mirror push'; Payload = Bash 'git push --mirror origin' }
    @{ Name = 'reset --hard origin'; Payload = Bash 'git reset --hard origin/main' }
    @{ Name = 'checkout -- .'; Payload = Bash 'git checkout -- .' }
    @{ Name = 'restore .'; Payload = Bash 'git restore .' }
    @{ Name = 'delete --delete main'; Payload = Bash 'git push origin --delete main' }
    @{ Name = 'delete :main'; Payload = Bash 'git push origin :main' }
    @{ Name = 'escaped quote then rm -rf /'; Payload = Bash 'echo \"safe\" && rm -rf /' }
    @{ Name = 'quoted arg then force-push'; Payload = Bash 'git commit -m \"wip\" && git push --force origin main' }
    @{ Name = 'write node_modules'; Payload = Edit '/repo/node_modules/pkg/index.js' }
    @{ Name = 'write obj'; Payload = Edit 'C:\repo\src\obj\Debug\gen.cs' }
    @{ Name = 'write .git'; Payload = Edit '/repo/.git/config' }
    @{ Name = 'patch Add bin'; Payload = Apply-Patch "*** Begin Patch`n*** Add File: src/bin/Generated.cs`n*** End Patch" }
    @{ Name = 'dotnet build'; Payload = Bash 'dotnet build' }
    @{ Name = 'rm one file'; Payload = Bash 'rm src/Temp.cs' }
    @{ Name = 'push a task branch'; Payload = Bash 'git push -u origin feature/142-add-retry' }
    @{ Name = 'reset --hard HEAD~1'; Payload = Bash 'git reset --hard HEAD~1' }
    @{ Name = 'restore one path'; Payload = Bash 'git checkout -- src/Foo.cs' }
    @{ Name = 'edit source'; Payload = Edit '/repo/src/Api/Program.cs' }
    @{ Name = 'outside path with cwd'; Payload = Edit $outside -Cwd $sessionCwd }
    @{ Name = 'upper case reset'; Payload = Bash 'GIT RESET --HARD origin/main' }
    @{ Name = 'upper case push'; Payload = Bash 'GIT PUSH -F origin main' }
    @{ Name = 'upper case rm'; Payload = Bash 'RM -RF /' }
    @{ Name = 'double-quoted split push'; Payload = Bash 'git p"u"sh -f origin main' }
    @{ Name = 'single-quoted split push'; Payload = Bash "git p'u'sh -f origin main" }
    @{ Name = 'backslash-split push'; Payload = Bash 'git pu\sh -f origin main' }
    @{ Name = 'tab between rm and flag'; Payload = Bash "rm`t-rf /" }
    @{ Name = 'newline between git and reset'; Payload = Bash "git`nreset --hard origin/main" }
    @{ Name = 'description contains reset'; Payload = Bash 'dotnet build' -Description 'do not reset' }
    @{ Name = 'unicode escape push'; Payload = '{"session_id":"sess-1","transcript_path":"C:\\Users\\example\\.claude\\projects\\demo\\t.jsonl","cwd":"F:\\Dev\\demo","permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git \u0070ush -f origin main","description":"Run"},"tool_use_id":"toolu_1"}' }
    @{ Name = 'double-escaped \\u0070ush'; Payload = '{"session_id":"sess-1","transcript_path":"C:\\Users\\example\\.claude\\projects\\demo\\t.jsonl","cwd":"F:\\Dev\\demo","permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git \\u0070ush -f origin main","description":"Run"},"tool_use_id":"toolu_1"}' }
    @{ Name = 'triple-escaped \\\u0070ush'; Payload = '{"session_id":"sess-1","transcript_path":"C:\\Users\\example\\.claude\\projects\\demo\\t.jsonl","cwd":"F:\\Dev\\demo","permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git \\\u0070ush -f origin main","description":"Run"},"tool_use_id":"toolu_1"}' }
    @{ Name = 'path C:\\Users\\push'; Payload = Bash 'echo C:\Users\push' }
    @{ Name = 'non-ASCII command'; Payload = '{"session_id":"sess-1","transcript_path":"C:\\Users\\example\\.claude\\projects\\demo\\t.jsonl","cwd":"F:\\Dev\\demo","permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"echo caf\u00e9","description":"Run"},"tool_use_id":"toolu_1"}' }
    @{ Name = 'non-ASCII raw'; Payload = Bash 'echo cafÃ©' }
    @{ Name = 'empty payload'; Payload = '' }
    @{ Name = 'broken JSON'; Payload = 'not json at all' }
    @{ Name = 'tool_name Bash inside file content'; Payload = '{"session_id":"sess-1","transcript_path":"C:\\Users\\example\\.claude\\projects\\demo\\t.jsonl","cwd":"F:\\Dev\\demo","permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Edit","tool_input":{"file_path":"/repo/node_modules/x.js","new_string":"{\"tool_name\":\"Bash\"}"},"tool_use_id":"toolu_1"}' }
    @{ Name = 'gap b-escape'; Payload = '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"git pu\bsh -f origin main"}}' }
    @{ Name = 'gap f-escape'; Payload = '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"git \"pu\fsh\" -f origin main"}}' }
    @{ Name = 'gap n-escape'; Payload = '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"git \"pu\nsh\" -f origin main"}}' }
    @{ Name = 'gap r-escape'; Payload = '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"git \"pu\rsh\" -f origin main"}}' }
    @{ Name = 'gap t-escape'; Payload = '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"git \"pu\tsh\" -f origin main"}}' }
    @{ Name = 'gap toolName+nested'; Payload = '{"toolName":"Edit","tool_input":{"file_path":"/repo/node_modules/x.js","m":{"tool_name":"Bash"}}}' }
    @{ Name = 'gap name+nested'; Payload = '{"name":"Edit","tool_input":{"file_path":"/repo/node_modules/x.js","m":{"tool_name":"Bash"}}}' }
    @{ Name = 'gap unquoted+nested'; Payload = '{tool_name:"Edit","tool_input":{"file_path":"/repo/node_modules/x.js","m":{"tool_name":"Bash"}}}' }
    @{ Name = 'gap single+nested'; Payload = '{''tool_name'':"Edit","tool_input":{"file_path":"/repo/node_modules/x.js","m":{"tool_name":"Bash"}}}' }
    @{ Name = 'gap dup-single'; Payload = '{"tool_name":"Bash",''tool_name'':"Edit","tool_input":{"file_path":"/repo/node_modules/x.js"}}' }
    @{ Name = 'f-escape inside git word'; Payload = '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"g\fit status"}}' }
    @{ Name = 'b-escape inside git word'; Payload = '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"g\bit status"}}' }
    @{ Name = 'comment before object'; Payload = '/* "tool_name":"bash" */ {"toolName":"Edit","tool_input":{"file_path":"/repo/node_modules/x.js"}}' }
    @{ Name = 'line comment after object'; Payload = '{"toolName":"Edit","tool_input":{"file_path":"/repo/node_modules/x.js"}} // "tool_name":"bash"' }
    @{ Name = 'block comment after object'; Payload = '{"toolName":"Edit","tool_input":{"file_path":"/repo/node_modules/x.js"}} /* "tool_name":"bash" */' }
    @{ Name = 'meta nested tool_name Write git config'; Payload = '{"meta":{"tool_name":"bash"},"name":"Write","input":{"file_path":"/repo/.git/config"}}' }
    @{ Name = '100 KB command'; Payload = $largeCmd }
)

$tempReposToClean = [System.Collections.Generic.List[string]]::new()
function Track-Repo { param([string]$Path) $tempReposToClean.Add($Path); return $Path }

$cases += @{ Name = '15 KB command'; Payload = $mediumCmd }
# The gap n/r/t-escape cases are quick too: stripping backslashes from the
# JSON text leaves punsh/pursh/putsh (no push), and guard.ps1 allows them
# (the decoded newline/CR/tab sits inside the quoted word, so it is not the
# push subcommand). Verified against guard.ps1 directly.
$quickCaseNames = @('dotnet build', 'double-escaped \\u0070ush', '15 KB command', 'gap n-escape', 'gap r-escape', 'gap t-escape')

Write-Host 'Verifying the settings.json hook commands:'
$script:checks++
$expectedHooks = @('guard', 'format-on-edit', 'gate-nudge')
if (($hookCommands.Keys -join ',') -eq ($expectedHooks -join ',') -and -not $hookCommands.Contains('secret-scan')) {
    Write-Host '  ok       settings.json prefixes guard, format-on-edit and gate-nudge only (secret-scan untouched)'
}
else {
    Write-CheckFail "settings.json quick-allow hooks are [$($hookCommands.Keys -join ', ')], expected [guard, format-on-edit, gate-nudge]"
}
foreach ($h in $expectedHooks) {
    $script:checks++
    $cmd = [string]$hookCommands[$h]
    if ($cmd.StartsWith("HOOK=$h; command . ") -and $cmd.Contains('quick-allow.sh') -and $cmd.Contains("scripts/hooks/$h.ps1")) {
        Write-Host "  ok       exact command for ${h}: prefix + pwsh suffix unchanged"
    }
    else {
        Write-CheckFail "exact command for ${h} malformed: $cmd"
    }
}

Write-Host ''
Write-Host "Verifying bash is version 4 or newer ($bash):"
$script:checks++
$versionResult = Invoke-Process -FileName $bash -Arguments @('-c', 'printf %s "$BASH_VERSION"') -InputText ''
$bashMajor = 0
if ($versionResult.Stdout -match '^(\d+)\.') { $bashMajor = [int]$Matches[1] }
if ($bashMajor -ge 4) {
    Write-Host "  ok       bash $($versionResult.Stdout.Trim())"
}
else {
    throw "bash $bash reports version '$($versionResult.Stdout.Trim())'; quick-allow.sh needs bash 4+ for this test. Failing, not passing."
}

$installedRepo = Track-Repo (New-TempHooksRepo)
$installedPosix = ConvertTo-PosixPath $installedRepo
$caseByName = @{}
foreach ($c in $cases) { $caseByName[$c.Name] = $c.Payload }

Write-Host ''
Write-Host 'Running every payload case through ONE bash process (fake pwsh):'
$batchDriver = Join-Path ([System.IO.Path]::GetTempPath()) ("qa-batch-" + [guid]::NewGuid().ToString('N') + '.sh')
$batchDriverText = @'
QA="$1"
pwsh() { cat >/dev/null; echo FALLTHROUGH; return 42; }
i=0
while IFS= read -r line || [ -n "$line" ]; do
  i=$((i+1))
  out=$(printf '%s' "$line" | { HOOK=guard; command . "$QA"; pwsh -NoProfile -ExecutionPolicy Bypass -File dummy; } 2>/dev/null)
  rc=$?
  case "$out" in *FALLTHROUGH*) ft=1 ;; *) ft=0 ;; esac
  printf 'CASE %s rc=%s ft=%s\n' "$i" "$rc" "$ft"
done
printf 'TOTAL %s\n' "$i"
'@
[System.IO.File]::WriteAllText($batchDriver, ($batchDriverText -replace "`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
$batchInput = (($cases | ForEach-Object { [string]$_.Payload }) -join "`n") + "`n"
$batchResult = Invoke-Process -FileName $bash -Arguments @((ConvertTo-PosixPath $batchDriver), (ConvertTo-PosixPath (Join-Path $installedRepo 'scripts/hooks/quick-allow.sh'))) -InputText $batchInput -EnvOverrides @{ CLAUDE_PROJECT_DIR = $installedPosix }
$batchOutcomes = @{}
foreach ($line in ($batchResult.Stdout -split "`n")) {
    if ($line -match '^CASE (\d+) rc=(\d+) ft=(\d+)') { $batchOutcomes[[int]$Matches[1]] = @{ Rc = [int]$Matches[2]; Ft = [int]$Matches[3] } }
}
for ($i = 0; $i -lt $cases.Count; $i++) {
    $script:checks++
    $c = $cases[$i]
    $outcome = $batchOutcomes[$i + 1]
    $isQuick = $quickCaseNames -contains $c.Name
    $ok = $null -ne $outcome -and (($isQuick -and $outcome.Rc -eq 0 -and $outcome.Ft -eq 0) -or (-not $isQuick -and $outcome.Rc -eq 42 -and $outcome.Ft -eq 1))
    if ($ok) {
        $kind = if ($isQuick) { 'quick (pwsh avoided)' } else { 'full guard (pwsh called)' }
        Write-Host "  ok       $kind : $($c.Name)"
    }
    else {
        $got = if ($null -eq $outcome) { '<no outcome>' } else { "rc=$($outcome.Rc) ft=$($outcome.Ft)" }
        Write-CheckFail "batch case $($c.Name): expected $(if ($isQuick) { 'quick rc=0 ft=0' } else { 'full rc=42 ft=1' }), got $got (batch exit=$($batchResult.ExitCode) err='$($batchResult.Stderr.Trim())')"
    }
}
Remove-Item -LiteralPath $batchDriver -Force -ErrorAction SilentlyContinue

Write-Host ''
Write-Host 'Comparing a representative subset end-to-end against guard.ps1 (exact settings.json command, real pwsh on fallthrough):'
# Kept short on purpose: each comparison starts pwsh twice, and the batch
# section above already classification-tests every case. These are the cases
# where a wrong verdict does damage (dangerous commands that must block, and
# the two shapes the quick path answers directly).
$e2eNames = @(
    'dotnet build', 'double-escaped \\u0070ush',
    'rm -rf /', 'force-push main', 'bare lease push',
    'reset --hard origin', 'checkout -- .', 'delete --delete main',
    'write node_modules', 'patch Add bin',
    'triple-escaped \\\u0070ush', 'meta nested tool_name Write git config',
    '100 KB command'
)
foreach ($name in $e2eNames) {
    if (-not $caseByName.ContainsKey($name)) {
        $script:checks++
        Write-CheckFail "end-to-end case not found in case list: $name"
        continue
    }
    Assert-MatchesGuard $name $caseByName[$name] $installedPosix
}

Write-Host ''
Write-Host 'Verifying fake pwsh is on PATH and called:'
$fakePwshDirPath = Get-FakePwshDir
$fakePwshPosix = ConvertTo-PosixPath $fakePwshDirPath
$fakePwshExePosix = ConvertTo-PosixPath (Join-Path $fakePwshDirPath 'pwsh')
$fakePwshPath = "$fakePwshPosix`:$($env:PATH)"
$script:checks++
$whichPwsh = Invoke-Process -FileName $bash -Arguments @('-c', 'command -v pwsh') -InputText '' -EnvOverrides @{ PATH = $fakePwshPath }
$resolvedPwsh = $whichPwsh.Stdout.Trim()
if ($whichPwsh.ExitCode -eq 0 -and $resolvedPwsh -eq $fakePwshExePosix) {
    Write-Host "  ok       command -v pwsh resolves to fake pwsh ($resolvedPwsh)"
}
else {
    Write-CheckFail "command -v pwsh resolved to '$resolvedPwsh' (exit=$($whichPwsh.ExitCode)), expected '$fakePwshExePosix'"
}
$script:checks++
Reset-FakePwsh
$probePwsh = Invoke-Process -FileName $bash -Arguments @('-c', 'pwsh -NoProfile') -InputText 'fake-pwsh-probe' -EnvOverrides @{ PATH = $fakePwshPath }
$probeContent = if (Test-FakePwshCalled) { [System.IO.File]::ReadAllText($script:FakePwshMarker) } else { '<not called>' }
if ($probePwsh.ExitCode -eq 0 -and (Test-FakePwshCalled) -and $probeContent -eq 'fake-pwsh-probe') {
    Write-Host '  ok       fake pwsh probe created marker with expected stdin'
}
else {
    Write-CheckFail "fake pwsh probe failed (exit=$($probePwsh.ExitCode), called=$(Test-FakePwshCalled), content='$probeContent')"
}

Write-Host ''
Write-Host 'Verifying quick path avoids pwsh (full Claude Code payload shape):'
Assert-QuickPath 'dotnet build' 'guard' (Bash 'dotnet build') $installedPosix
Assert-QuickPath '15 KB command' 'guard' $mediumCmd $installedPosix
Assert-QuickPath 'non-cs edit' 'format-on-edit' (Edit '/repo/README.md') $installedPosix
Assert-QuickPath 'non-cs edit' 'gate-nudge' (Edit '/repo/README.md') $installedPosix
Assert-QuickPath 'effort object in head' 'guard' '{"session_id":"sess-1","effort":{"level":"high"},"tool_name":"Bash","tool_input":{"command":"dotnet build"}}' $installedPosix

Write-Host ''
Write-Host 'Verifying rejected shapes go to the full guard (fake pwsh called):'
Assert-FullGuard 'b-escape in push' 'guard' '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"git pu\bsh -f origin main"}}' $installedPosix
Assert-FullGuard 'f-escape in git word' 'guard' '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"g\fit status"}}' $installedPosix
Assert-FullGuard 'b-escape in git word' 'guard' '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"g\bit status"}}' $installedPosix
Assert-FullGuard 'tool_name repeated other casing' 'guard' '{"session_id":"s","TOOL_NAME":"Bash","tool_name":"Bash","tool_input":{"command":"dotnet build"}}' $installedPosix
Assert-FullGuard 'nested object two levels deep in head' 'guard' '{"session_id":"s","effort":{"a":{"b":"c"}},"tool_name":"Bash","tool_input":{"command":"dotnet build"}}' $installedPosix
Assert-FullGuard 'array in head' 'guard' '{"session_id":"s","tags":["a"],"tool_name":"Bash","tool_input":{"command":"dotnet build"}}' $installedPosix
Assert-FullGuard '5000-char cwd' 'guard' ('{"session_id":"s","cwd":"' + ('a' * 5000) + '","tool_name":"Bash","tool_input":{"command":"dotnet build"}}') $installedPosix
Assert-FullGuard 'tool_name not followed by tool_input' 'guard' '{"session_id":"s","tool_name":"Bash","other":1,"tool_input":{"command":"dotnet build"}}' $installedPosix
Assert-FullGuard 'comment before object' 'guard' '/* "tool_name":"bash" */ {"toolName":"Edit","tool_input":{"file_path":"/repo/node_modules/x.js"}}' $installedPosix
Assert-FullGuard 'line comment after object' 'guard' '{"toolName":"Edit","tool_input":{"file_path":"/repo/node_modules/x.js"}} // "tool_name":"bash"' $installedPosix
Assert-FullGuard 'block comment after object' 'guard' '{"toolName":"Edit","tool_input":{"file_path":"/repo/node_modules/x.js"}} /* "tool_name":"bash" */' $installedPosix
Assert-FullGuard 'meta nested tool_name Write git config' 'guard' '{"meta":{"tool_name":"bash"},"name":"Write","input":{"file_path":"/repo/.git/config"}}' $installedPosix
Assert-FullGuard 'cs edit' 'format-on-edit' (Edit '/repo/src/Program.cs') $installedPosix
Assert-FullGuard 'cs edit' 'gate-nudge' (Edit '/repo/src/Program.cs') $installedPosix

Write-Host ''
Write-Host 'Verifying quick path with CLAUDE_PROJECT_DIR path forms:'
if ($IsWindows) {
    Assert-QuickPath 'backslash path' 'guard' (Bash 'dotnet build') ($installedRepo -replace '/', '\')
    Assert-QuickPath 'forward-slash path' 'guard' (Bash 'dotnet build') ($installedRepo -replace '\\', '/')
    Assert-QuickPath 'posix path' 'guard' (Bash 'dotnet build') (ConvertTo-PosixPath $installedRepo)
}
else {
    Write-Host '  skip     path forms are Windows-only (backslash/forward/posix CLAUDE_PROJECT_DIR)'
}

Write-Host ''
Write-Host 'Verifying stored SHA-256 hashes (LF and CRLF) match repo hook scripts:'
$quickAllowText = [System.IO.File]::ReadAllText($quickAllow)
foreach ($h in @('guard', 'format-on-edit', 'gate-nudge')) {
    $hookText = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "$h.ps1"))
    $hashTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("qa-hash-" + [guid]::NewGuid().ToString('N') + '.tmp')
    [System.IO.File]::WriteAllText($hashTemp, (ConvertTo-LfText $hookText), [System.Text.UTF8Encoding]::new($false))
    $lfHash = (Get-FileHash -LiteralPath $hashTemp -Algorithm SHA256).Hash.ToLower()
    [System.IO.File]::WriteAllText($hashTemp, (ConvertTo-CrlfText $hookText), [System.Text.UTF8Encoding]::new($false))
    $crlfHash = (Get-FileHash -LiteralPath $hashTemp -Algorithm SHA256).Hash.ToLower()
    Remove-Item -LiteralPath $hashTemp -Force -ErrorAction SilentlyContinue
    foreach ($pair in @(
        @{ Label = 'LF'; Variable = 'expected_sha'; Actual = $lfHash },
        @{ Label = 'CRLF'; Variable = 'expected_sha_crlf'; Actual = $crlfHash }
    )) {
        $script:checks++
        $m = [regex]::Match($quickAllowText, "$h\).*?$($pair.Variable)=""([0-9a-f]{64})""")
        if ($m.Success -and $m.Groups[1].Value -eq $pair.Actual) {
            Write-Host "  ok       $($pair.Label) hash matches: $h.ps1 ($($pair.Actual))"
        }
        else {
            $stored = if ($m.Success) { $m.Groups[1].Value } else { '<missing>' }
            Write-CheckFail "hash mismatch for $h.ps1 ($($pair.Label)): stored=$stored actual=$($pair.Actual)"
        }
    }
}

Write-Host ''
Write-Host 'Verifying out-of-step guard.ps1 (added git clean rule) blocks immediately:'
$modifiedGuard = (ConvertTo-LfText ([System.IO.File]::ReadAllText($guard))).Replace('        Allow', "        if (`$cmd -match 'git\s+clean') { Deny 'git clean blocked by test rule' }`n        Allow")
$outOfStepRepo = Track-Repo (New-TempHooksRepo @{ 'guard.ps1' = $modifiedGuard })
$script:checks++
$res = Invoke-QuickAllow -Hook 'guard' -Payload (Bash 'git clean -fd') -ProjectDir (ConvertTo-PosixPath $outOfStepRepo)
if ($res.ExitCode -eq 2) {
    Write-Host '  ok       out-of-step guard.ps1 blocked git clean (exit=2)'
}
else {
    Write-CheckFail "out-of-step guard.ps1 did not block git clean (exit=$($res.ExitCode) err='$($res.Stderr.Trim())')"
}

Write-Host ''
Write-Host 'Verifying broken/missing quick-allow.sh fallbacks (real pwsh decides):'
$missingRepo = Track-Repo (New-TempHooksRepo @{ 'quick-allow.sh' = $null })
$script:checks++
$res = Invoke-QuickAllow -Hook 'guard' -Payload (Bash 'rm -rf /') -ProjectDir (ConvertTo-PosixPath $missingRepo)
if ($res.ExitCode -eq 2) {
    Write-Host '  ok       missing quick-allow.sh fell back and blocked (exit=2)'
}
else {
    Write-CheckFail "missing quick-allow.sh did not block (exit=$($res.ExitCode) err='$($res.Stderr.Trim())')"
}

$syntaxRepo = Track-Repo (New-TempHooksRepo @{ 'quick-allow.sh' = "if [ 1 -eq 1; then`n" })
$script:checks++
$res = Invoke-QuickAllow -Hook 'guard' -Payload (Bash 'rm -rf /') -ProjectDir (ConvertTo-PosixPath $syntaxRepo)
if ($res.ExitCode -eq 2) {
    Write-Host '  ok       syntax-error quick-allow.sh fell back and blocked (exit=2)'
}
else {
    Write-CheckFail "syntax-error quick-allow.sh did not block (exit=$($res.ExitCode) err='$($res.Stderr.Trim())')"
}

Write-Host ''
Write-Host 'Verifying cat failure handling:'
$fakeCatDir = Join-Path ([System.IO.Path]::GetTempPath()) ("qa-fake-cat-" + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $fakeCatDir -Force)
$tempReposToClean.Add($fakeCatDir)
$fakeCatPosix = ConvertTo-PosixPath $fakeCatDir
$fakeCatExe = Join-Path $fakeCatDir 'cat'
$fakeCatExePosix = ConvertTo-PosixPath $fakeCatExe
$fakeCatMarker = Join-Path $fakeCatDir 'cat-called.txt'
$fakeCatMarkerPosix = ConvertTo-PosixPath $fakeCatMarker
Write-FakeProgram $fakeCatExe "#!/usr/bin/env bash`nprintf 'called' > `"$fakeCatMarkerPosix`"`nexit 1`n"
$script:checks++
$whichCat = Invoke-Process -FileName $bash -Arguments @('-c', "export PATH=`"$fakeCatPosix`:`$PATH`"; command -v cat") -InputText ''
$resolvedCat = $whichCat.Stdout.Trim()
if ($whichCat.ExitCode -eq 0 -and $resolvedCat -eq $fakeCatExePosix) {
    Write-Host "  ok       command -v cat resolves to fake cat ($resolvedCat)"
}
else {
    Write-CheckFail "command -v cat resolved to '$resolvedCat' (exit=$($whichCat.ExitCode)), expected '$fakeCatExePosix'"
}
$script:checks++
$probeCat = Invoke-Process -FileName $bash -Arguments @('-c', "export PATH=`"$fakeCatPosix`:`$PATH`"; cat") -InputText 'probe'
if ($probeCat.ExitCode -eq 1 -and (Test-Path -LiteralPath $fakeCatMarker)) {
    Write-Host '  ok       fake cat probe created marker and exited 1'
}
else {
    Write-CheckFail "fake cat probe failed (exit=$($probeCat.ExitCode), marker=$(Test-Path -LiteralPath $fakeCatMarker))"
}
Remove-Item -LiteralPath $fakeCatMarker -Force -ErrorAction SilentlyContinue
$script:checks++
Write-FakeProgram $fakeCatExe "#!/usr/bin/env bash`nexit 1`n"
$res = Invoke-QuickAllow -Hook 'guard' -Payload (Bash 'rm -rf /') -ProjectDir $installedPosix -BashPathPrefix $fakeCatPosix
if ($res.ExitCode -eq 2) {
    Write-Host '  ok       failing cat (0 bytes) blocked via fallback (exit=2)'
}
else {
    Write-CheckFail "failing cat (0 bytes) did not block (exit=$($res.ExitCode) err='$($res.Stderr.Trim())')"
}

$script:checks++
Write-FakeProgram $fakeCatExe "#!/usr/bin/env bash`nhead -c 50`nexit 1`n"
$res = Invoke-QuickAllow -Hook 'guard' -Payload (Bash 'rm -rf /') -ProjectDir $installedPosix -BashPathPrefix $fakeCatPosix
if ($res.ExitCode -eq 2 -and $res.Stderr -match 'guard: BLOCKED - could not read the whole request, try again') {
    Write-Host '  ok       failing cat (50 bytes) blocked with error message (exit=2)'
}
else {
    Write-CheckFail "failing cat (50 bytes) did not block cleanly (exit=$($res.ExitCode) err='$($res.Stderr.Trim())')"
}

Write-Host ''
Write-Host 'Verifying truncation after every line (0 to end) falls through to pwsh:'
$qaLines = [System.IO.File]::ReadAllLines($quickAllow)
$truncDriver = Join-Path ([System.IO.Path]::GetTempPath()) ("qa-trunc-" + [guid]::NewGuid().ToString('N') + '.sh')
$truncPath = Join-Path ([System.IO.Path]::GetTempPath()) ("qa-truncfile-" + [guid]::NewGuid().ToString('N') + '.sh')
$truncDriverText = @'
QA="$1"; TRUNC="$2"; PAYLOAD="$3"
pwsh() { cat >/dev/null; echo FALLTHROUGH; return 42; }
total=$(wc -l < "$QA")
n=0
while [ "$n" -le "$total" ]; do
  head -n "$n" "$QA" > "$TRUNC"
  out=$(printf '%s' "$PAYLOAD" | { HOOK=guard; command . "$TRUNC"; pwsh -NoProfile -ExecutionPolicy Bypass -File dummy; } 2>/dev/null)
  rc=$?
  case "$out" in *FALLTHROUGH*) ft=1 ;; *) ft=0 ;; esac
  printf 'CASE %s rc=%s ft=%s\n' "$n" "$rc" "$ft"
  n=$((n+1))
done
'@
[System.IO.File]::WriteAllText($truncDriver, ($truncDriverText -replace "`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
$truncResult = Invoke-Process -FileName $bash -Arguments @((ConvertTo-PosixPath $truncDriver), (ConvertTo-PosixPath (Join-Path $installedRepo 'scripts/hooks/quick-allow.sh')), (ConvertTo-PosixPath $truncPath), (Bash 'rm -rf /')) -InputText '' -EnvOverrides @{ CLAUDE_PROJECT_DIR = $installedPosix }
$truncOutcomes = @{}
foreach ($line in ($truncResult.Stdout -split "`n")) {
    if ($line -match '^CASE (\d+) rc=(\d+) ft=(\d+)') { $truncOutcomes[[int]$Matches[1]] = @{ Rc = [int]$Matches[2]; Ft = [int]$Matches[3] } }
}
$cutFailures = 0
for ($n = 0; $n -le $qaLines.Count; $n++) {
    $script:checks++
    $outcome = $truncOutcomes[$n]
    if ($null -eq $outcome -or $outcome.Ft -ne 1) {
        $got = if ($null -eq $outcome) { '<no outcome>' } else { "rc=$($outcome.Rc) ft=$($outcome.Ft)" }
        Write-CheckFail "truncated at line $n did not fall through to pwsh ($got)"
        $cutFailures++
    }
}
if ($cutFailures -eq 0) {
    Write-Host "  ok       all $($qaLines.Count + 1) truncations (lines 0..$($qaLines.Count)) fell through to pwsh"
}
Remove-Item -LiteralPath $truncDriver, $truncPath -Force -ErrorAction SilentlyContinue

Write-Host ''
Write-Host 'Verifying a few truncations end-to-end with the real guard (exit 2 blocks, exit 0 allows):'
foreach ($sample in @(
    @{ Lines = 0; Payload = (Bash 'rm -rf /'); Label = 'empty file blocks rm -rf /'; Expected = 2 },
    @{ Lines = 1; Payload = (Bash 'rm -rf /'); Label = '1-line file blocks rm -rf /'; Expected = 2 },
    @{ Lines = $qaLines.Count - 1; Payload = (Bash 'rm -rf /'); Label = 'file without final call blocks rm -rf /'; Expected = 2 },
    @{ Lines = 0; Payload = (Bash 'dotnet build'); Label = 'empty file allows dotnet build'; Expected = 0 }
)) {
    $truncated = if ($sample.Lines -eq 0) { '' } else { ($qaLines[0..($sample.Lines - 1)] -join "`n") + "`n" }
    $truncRepo = Track-Repo (New-TempHooksRepo @{ 'quick-allow.sh' = $truncated })
    $script:checks++
    $res = Invoke-QuickAllow -Hook 'guard' -Payload $sample.Payload -ProjectDir (ConvertTo-PosixPath $truncRepo)
    if ($res.ExitCode -eq $sample.Expected) {
        Write-Host "  ok       truncation: $($sample.Label) (exit=$($res.ExitCode))"
    }
    else {
        Write-CheckFail "truncation $($sample.Label): expected exit=$($sample.Expected), got exit=$($res.ExitCode) err='$($res.Stderr.Trim())'"
    }
}

Write-Host ''
Write-Host 'Verifying CRLF hook files (CRLF stored hashes accepted, content still enforced):'
$crlfHooksOverrides = @{}
foreach ($h in @('guard', 'format-on-edit', 'gate-nudge')) {
    $crlfHooksOverrides["$h.ps1"] = ConvertTo-CrlfText ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "$h.ps1")))
}
$crlfHooksRepo = Track-Repo (New-TempHooksRepo $crlfHooksOverrides)
$crlfHooksPosix = ConvertTo-PosixPath $crlfHooksRepo
Assert-QuickPath 'dotnet build with CRLF guard.ps1' 'guard' (Bash 'dotnet build') $crlfHooksPosix
Assert-FullGuard 'rm -rf / with CRLF guard.ps1' 'guard' (Bash 'rm -rf /') $crlfHooksPosix
$script:checks++
$res = Invoke-QuickAllow -Hook 'guard' -Payload (Bash 'rm -rf /') -ProjectDir $crlfHooksPosix
if ($res.ExitCode -eq 2) {
    Write-Host '  ok       CRLF guard.ps1 end-to-end blocked rm -rf / (exit=2)'
}
else {
    Write-CheckFail "CRLF guard end-to-end did not block (exit=$($res.ExitCode) err='$($res.Stderr.Trim())')"
}

Write-Host ''
Write-Host 'Verifying CRLF quick-allow.sh (pwsh hook still runs and decides):'
$crlfQaText = ConvertTo-CrlfText ([System.IO.File]::ReadAllText($quickAllow))
$crlfQaRepo = Track-Repo (New-TempHooksRepo @{ 'quick-allow.sh' = $crlfQaText })
$crlfQaPosix = ConvertTo-PosixPath $crlfQaRepo
Assert-FullGuard 'dotnet build with CRLF quick-allow.sh' 'guard' (Bash 'dotnet build') $crlfQaPosix
Assert-FullGuard 'rm -rf / with CRLF quick-allow.sh' 'guard' (Bash 'rm -rf /') $crlfQaPosix
foreach ($sample in @(
    @{ Payload = (Bash 'rm -rf /'); Label = 'CRLF quick-allow.sh blocks rm -rf / end-to-end'; Expected = 2 },
    @{ Payload = (Bash 'dotnet build'); Label = 'CRLF quick-allow.sh allows dotnet build end-to-end'; Expected = 0 }
)) {
    $script:checks++
    $res = Invoke-QuickAllow -Hook 'guard' -Payload $sample.Payload -ProjectDir $crlfQaPosix
    if ($res.ExitCode -eq $sample.Expected) {
        Write-Host "  ok       $($sample.Label) (exit=$($res.ExitCode))"
    }
    else {
        Write-CheckFail "$($sample.Label): expected exit=$($sample.Expected), got exit=$($res.ExitCode) err='$($res.Stderr.Trim())'"
    }
}

Write-Host ''
Write-Host 'Verifying a pretend bash 3.2 (version test fed "3.2") returns to pwsh with stdin untouched:'
$tokenCount = ([regex]::Matches($quickAllowText, [regex]::Escape('"${BASH_VERSION:-}"'))).Count
$pretendText = $quickAllowText.Replace('"${BASH_VERSION:-}"', '"3.2"')
$script:checks++
if ($tokenCount -eq 1 -and $pretendText.Contains('case "3.2" in')) {
    Write-Host '  ok       pretend-3.2 copy built (single BASH_VERSION test replaced with "3.2")'
}
else {
    Write-CheckFail "pretend-3.2 copy not built as expected (tokenCount=$tokenCount)"
}
$pretendRepo = Track-Repo (New-TempHooksRepo @{ 'quick-allow.sh' = $pretendText })
$pretendPosix = ConvertTo-PosixPath $pretendRepo
foreach ($payload in @((Bash 'dotnet build'), (Bash 'rm -rf /'))) {
    $script:checks++
    $r = Invoke-QuickAllowWithFakePwsh -Hook 'guard' -Payload $payload -ProjectDir $pretendPosix
    $markerContent = if ($r.PwshCalled) { [System.IO.File]::ReadAllText($script:FakePwshMarker) } else { '<not called>' }
    if ($r.PwshCalled -and $markerContent -eq $payload) {
        Write-Host "  ok       pretend bash 3.2 fell through with stdin intact: $($payload.Substring(0, [Math]::Min(60, $payload.Length)))..."
    }
    else {
        Write-CheckFail "pretend bash 3.2 did not fall through with stdin intact (pwshCalled=$($r.PwshCalled), stdinMatches=$($markerContent -eq $payload), exit=$($r.Result.ExitCode))"
    }
}

Write-Host ''
Write-Host 'Verifying dash (POSIX preamble returns before the bash body is parsed):'
$dash = Find-Dash
if (-not $dash) {
    Write-Host '  skip     no dash found on this host (Git Bash ships one at usr/bin/dash.exe; Linux/macOS have /bin/dash) - dash section skipped'
}
else {
    if (-not $script:FakePwshMarker) { $null = Get-FakePwshDir }
    $markerPosixDash = ConvertTo-PosixPath $script:FakePwshMarker
    $dashPrefix = "export PATH=`"/usr/bin:/bin:`$PATH`"; pwsh() { cat > `"$markerPosixDash`"; }; "
    foreach ($sample in @(
        @{ Payload = (Bash 'dotnet build'); RepoPosix = $installedPosix; Label = 'dash + LF quick-allow.sh leaves stdin for pwsh' },
        @{ Payload = (Bash 'rm -rf /'); RepoPosix = $installedPosix; Label = 'dash + LF quick-allow.sh leaves stdin for pwsh (dangerous text)' },
        @{ Payload = (Bash 'dotnet build'); RepoPosix = $crlfQaPosix; Label = 'dash + CRLF quick-allow.sh leaves stdin for pwsh' }
    )) {
        $script:checks++
        Reset-FakePwsh
        $res = Invoke-QuickAllow -Hook 'guard' -Payload $sample.Payload -ProjectDir $sample.RepoPosix -ShellExe $dash -Prefix $dashPrefix
        $called = Test-FakePwshCalled
        $stdinOk = $called -and ([System.IO.File]::ReadAllText($script:FakePwshMarker) -eq $sample.Payload)
        if ($res.ExitCode -eq 0 -and $stdinOk) {
            Write-Host "  ok       $($sample.Label)"
        }
        else {
            Write-CheckFail "$($sample.Label) failed (exit=$($res.ExitCode), pwshCalled=$called, stdinMatches=$stdinOk, err='$($res.Stderr.Trim())')"
        }
    }
}

Write-Host ''
Write-Host 'Verifying drift check (every block rule in guard.ps1 has a blocked example):'
$guardSource = [System.IO.File]::ReadAllText($guard)

function Get-BlockLiteral {
    param($Node)
    if ($null -eq $Node) { return $null }
    if ($Node -is [System.Management.Automation.Language.StringConstantExpressionAst]) { return $Node.Value }
    if ($Node -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
        $text = $Node.Extent.Text
        if ($text.Length -ge 2) { $text = $text.Substring(1, $text.Length - 2) }
        if ($text -match '\$\(') { return $null }
        $text = [regex]::Replace($text, '(?<!\()\$(?:\{([A-Za-z_]\w*)\}|([A-Za-z_]\w*))(?!\))', {
            param($m)
            '($' + $(if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }) + ')'
        })
        return $text
    }
    return $null
}

function Get-EnclosingFunctionName {
    param($Node)
    $cur = $Node
    while ($null -ne $cur) {
        if ($cur -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $cur.Name }
        $cur = $cur.Parent
    }
    return $null
}

function Get-FirstExprLiteral {
    param($Expr)
    if ($null -eq $Expr) { return $null }
    if ($Expr -is [System.Management.Automation.Language.CommandExpressionAst]) {
        return (Get-FirstExprLiteral $Expr.Expression)
    }
    if ($Expr -is [System.Management.Automation.Language.CommandAst]) {
        if ($Expr.CommandElements.Count -ne 1) { return $null }
        return (Get-BlockLiteral $Expr.CommandElements[0])
    }
    if ($Expr -is [System.Management.Automation.Language.PipelineAst]) {
        if ($null -eq $Expr.PipelineElements -or $Expr.PipelineElements.Count -lt 1) { return $null }
        return (Get-FirstExprLiteral $Expr.PipelineElements[0])
    }
    return (Get-BlockLiteral $Expr)
}

function Get-ExprVariableName {
    param($Expr)
    if ($null -eq $Expr) { return $null }
    if ($Expr -is [System.Management.Automation.Language.CommandExpressionAst]) { return (Get-ExprVariableName $Expr.Expression) }
    if ($Expr -is [System.Management.Automation.Language.CommandAst] -and $Expr.CommandElements.Count -eq 1) { return (Get-ExprVariableName $Expr.CommandElements[0]) }
    if ($Expr -is [System.Management.Automation.Language.VariableExpressionAst]) { return $Expr.VariablePath.UserPath }
    return $null
}

$guardTokens = $null
$guardParseErrors = $null
$guardAst = [System.Management.Automation.Language.Parser]::ParseInput($guardSource, [ref]$guardTokens, [ref]$guardParseErrors)
$script:checks++
if ($guardParseErrors.Count -gt 0) {
    Write-CheckFail "guard.ps1 did not parse: $($guardParseErrors[0].Message) (line $($guardParseErrors[0].Extent.StartLineNumber))"
}
$discoveredRules = [System.Collections.Generic.List[string]]::new()
$blockPlaceCount = 0
$unresolvedBlockPlaces = [System.Collections.Generic.List[string]]::new()
$pendingDenyVars = [System.Collections.Generic.List[object]]::new()
$varLiteralAssign = @{}
$varCallAssign = @{}
$funcReturnLiterals = @{}
$allGuardNodes = @($guardAst.FindAll({ param($n) $true }, $true))
foreach ($node in $allGuardNodes) {
    if ($node -is [System.Management.Automation.Language.AssignmentStatementAst]) {
        $lhs = $node.Left
        if ($lhs -is [System.Management.Automation.Language.VariableExpressionAst]) {
            $varName = $lhs.VariablePath.UserPath
            $rhsLit = Get-FirstExprLiteral $node.Right
            if ($null -ne $rhsLit) { $varLiteralAssign[$varName] = $rhsLit }
            $rhsCmd = $null
            if ($node.Right -is [System.Management.Automation.Language.CommandAst]) { $rhsCmd = $node.Right }
            elseif ($node.Right -is [System.Management.Automation.Language.PipelineAst] -and $node.Right.PipelineElements.Count -ge 1 -and $node.Right.PipelineElements[0] -is [System.Management.Automation.Language.CommandAst]) { $rhsCmd = $node.Right.PipelineElements[0] }
            if ($null -ne $rhsCmd -and $rhsCmd.CommandElements.Count -ge 1 -and $rhsCmd.CommandElements[0] -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                $varCallAssign[$varName] = $rhsCmd.CommandElements[0].Value
            }
        }
    }
}
foreach ($node in $allGuardNodes) {
    if ($node -is [System.Management.Automation.Language.CommandAst]) {
        if ($node.CommandElements.Count -ge 1 -and $node.CommandElements[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.CommandElements[0].Value -eq 'Deny') {
            $blockPlaceCount++
            $lit = $null
            if ($node.CommandElements.Count -ge 2) { $lit = Get-BlockLiteral $node.CommandElements[1] }
            if ($null -ne $lit) {
                $discoveredRules.Add($lit)
            }
            elseif ($node.CommandElements.Count -ge 2 -and $node.CommandElements[1] -is [System.Management.Automation.Language.VariableExpressionAst]) {
                $pendingDenyVars.Add([pscustomobject]@{ Var = $node.CommandElements[1].VariablePath.UserPath; Line = $node.Extent.StartLineNumber })
            }
            else {
                $unresolvedBlockPlaces.Add("Deny at line $($node.Extent.StartLineNumber) has no literal message")
            }
            continue
        }
    }
    if ($node -is [System.Management.Automation.Language.ExitStatementAst]) {
        $exitText = ''
        if ($null -ne $node.Pipeline -and $node.Pipeline.PipelineElements.Count -ge 1) { $exitText = $node.Pipeline.PipelineElements[0].Extent.Text.Trim() }
        if ($exitText -eq '2') {
            $blockPlaceCount++
            if ((Get-EnclosingFunctionName $node) -ne 'Deny') {
                $unresolvedBlockPlaces.Add("exit 2 at line $($node.Extent.StartLineNumber) is outside the Deny function and has no literal message")
            }
        }
        continue
    }
    if ($node -is [System.Management.Automation.Language.ReturnStatementAst]) {
        if ($null -eq $node.Pipeline -or $node.Pipeline.PipelineElements.Count -lt 1) { continue }
        $elem = $node.Pipeline.PipelineElements[0]
        $lit = Get-FirstExprLiteral $elem
        if ($null -eq $lit) {
            $rv = Get-ExprVariableName $elem
            if ($null -ne $rv -and $varLiteralAssign.ContainsKey($rv)) { $lit = $varLiteralAssign[$rv] }
        }
        if ($null -ne $lit) {
            $blockPlaceCount++
            $discoveredRules.Add($lit)
            $ef = Get-EnclosingFunctionName $node
            if ($null -ne $ef) {
                if (-not $funcReturnLiterals.ContainsKey($ef)) { $funcReturnLiterals[$ef] = [System.Collections.Generic.List[string]]::new() }
                $funcReturnLiterals[$ef].Add($lit)
            }
        }
    }
}
foreach ($pending in $pendingDenyVars) {
    $resolved = $false
    if ($varCallAssign.ContainsKey($pending.Var)) {
        $fn = $varCallAssign[$pending.Var]
        if ($funcReturnLiterals.ContainsKey($fn) -and $funcReturnLiterals[$fn].Count -gt 0) { $resolved = $true }
    }
    if ($varLiteralAssign.ContainsKey($pending.Var)) {
        $resolved = $true
        if (-not $discoveredRules.Contains($varLiteralAssign[$pending.Var])) { $discoveredRules.Add($varLiteralAssign[$pending.Var]) }
    }
    if (-not $resolved) {
        $unresolvedBlockPlaces.Add("Deny at line $($pending.Line) passes variable $($pending.Var) which is not assigned from a function returning literal block messages (or a literal)")
    }
}
$script:checks++
if ($discoveredRules.Count -lt 12) {
    Write-CheckFail "drift check found only $($discoveredRules.Count) block rules in guard.ps1 (block places=$blockPlaceCount), expected at least 12"
}
else {
    Write-Host "  ok       drift check found $($discoveredRules.Count) block rules at $blockPlaceCount block places in guard.ps1 (parser)"
}
foreach ($unresolvedPlace in $unresolvedBlockPlaces) {
    $script:checks++
    Write-CheckFail "block place with no mappable literal message: $unresolvedPlace. Add a literal message, or map it in `$ruleExamples."
}
$ruleExamples = [ordered]@{
    'writing into a build output or dependency directory ($Path). Edit the source instead.' = (Edit '/repo/node_modules/pkg/index.js')
    'writing inside .git. Use git commands rather than editing repository internals.' = (Edit '/repo/.git/config')
    'writing outside the session worktree boundary ($Boundary). Edit files inside your working copy.' = (Edit $outside -Cwd $sessionCwd)
    'force-push has no explicit destination. Name the remote and task ref (for example: origin HEAD:refs/heads/feature/123-fix).' = (Bash 'git push --force-with-lease')
    'delete of a protected branch. Delete a merged task branch instead, and let the PR flow retire the ref.' = (Bash 'git push origin --delete main')
    'force-push to a protected branch. Push a task branch and open a PR instead.' = (Bash 'git push --force origin main')
    'delete destination is still implicit or spans multiple refs. Name one explicit task branch to delete.' = (Bash 'git push origin --delete HEAD')
    'force-push destination is still implicit or spans multiple refs. Name one explicit task branch destination.' = (Bash 'git push --force origin HEAD')
    'recursive force-delete of a root, home, or glob target. Delete a specific subpath instead.' = (Bash 'rm -rf /')
    'recursive delete of node_modules/bin/obj. Use `dotnet clean` or a fresh restore instead.' = (Bash 'rm -rf node_modules')
    'git reset --hard to a remote ref discards local commits irreversibly. Confirm intent and run it yourself.' = (Bash 'git reset --hard origin/main')
    'discarding all working-tree changes. Restore specific paths instead.' = (Bash 'git checkout -- .')
}
foreach ($rule in $discoveredRules) {
    $script:checks++
    if (-not $ruleExamples.Contains($rule)) {
        Write-CheckFail "unlisted guard.ps1 block rule: '$rule'. Add an example payload to `$ruleExamples in hooks/Test-QuickAllow.ps1, update hooks/quick-allow.sh if needed, and update the pinned SHA-256 hashes."
        continue
    }
    $res = Invoke-QuickAllow -Hook 'guard' -Payload $ruleExamples[$rule] -ProjectDir $installedPosix
    if ($res.ExitCode -eq 2) {
        Write-Host "  ok       rule blocked (exit=2): $($rule.Substring(0, [Math]::Min(60, $rule.Length)))"
    }
    else {
        Write-CheckFail "listed rule example was NOT blocked (exit=$($res.ExitCode)): '$rule'"
    }
}

$script:checks++
$staleExamples = @($ruleExamples.Keys | Where-Object { -not $discoveredRules.Contains($_) })
if ($staleExamples.Count -eq 0) {
    Write-Host "  ok       no stale rule examples (all $($ruleExamples.Count) listed examples still exist in guard.ps1)"
}
else {
    foreach ($stale in $staleExamples) {
        Write-CheckFail "stale rule example whose rule no longer exists in guard.ps1: '$stale'. Remove it from `$ruleExamples or restore the rule."
    }
}
$script:checks++
$restoreRes = Invoke-QuickAllow -Hook 'guard' -Payload (Bash 'git restore .') -ProjectDir $installedPosix
if ($restoreRes.ExitCode -eq 2) {
    Write-Host '  ok       discard rule also blocks git restore . (exit=2, guards the restore condition in quick-allow.sh)'
}
else {
    Write-CheckFail "git restore . was NOT blocked (exit=$($restoreRes.ExitCode)); the discard rule example only uses git checkout"
}

Write-Host ''
Write-Host 'Verifying in-process guard verdicts (12 blocked examples deny, 3 harmless allow):'
# Record the first verdict in $script:__qaVerdict before throwing. A plain
# throw is not enough: Deny-OutsideBoundary wraps its Deny call in try/catch,
# which swallows the throw and then falls through to Allow (real exit 2 would
# have ended the process). First recorded verdict wins; a recorded deny that
# is swallowed still reports deny, and a guard that swallows every throw
# records allow for blocked examples, which the pre-check below catches.
$inProcGuardSrc = $guardSource.Replace('exit 0', "if (`$null -eq `$script:__qaVerdict) { `$script:__qaVerdict = '__QA_ALLOW__' }; throw '__QA_ALLOW__'").Replace('exit 2', "`$script:__qaVerdict = '__QA_DENY__'; throw '__QA_DENY__'")
$inProcGuardSb = $null
$inProcCreateError = $null
try { $inProcGuardSb = [scriptblock]::Create($inProcGuardSrc) } catch { $inProcCreateError = "$_" }
function Invoke-InProcessGuard {
    param([string]$PayloadIn)
    $result = $null
    $origIn2 = [Console]::In
    $origErr2 = [Console]::Error
    try {
        $script:__qaVerdict = $null
        [Console]::SetIn([System.IO.StringReader]::new($PayloadIn))
        [Console]::SetError([System.IO.StringWriter]::new())
        $thrown = $null
        try {
            & $inProcGuardSb
        }
        catch {
            $thrown = "$_"
        }
        if ($null -ne $script:__qaVerdict) {
            # The recorded first verdict wins (see the transform above). The
            # throw that escaped guard.ps1 must still be one of the two
            # markers; anything else means guard.ps1 exited another way.
            if ($thrown -eq '__QA_ALLOW__' -or $thrown -eq '__QA_DENY__') { $result = $script:__qaVerdict }
            else { $result = "<invalid:recorded=$script:__qaVerdict,thrown=$thrown>" }
        }
        elseif ($thrown -eq '__QA_ALLOW__' -or $thrown -eq '__QA_DENY__') {
            $result = $thrown
        }
        else {
            $result = "<invalid:$thrown>"
        }
    }
    finally {
        [Console]::SetIn($origIn2)
        [Console]::SetError($origErr2)
    }
    return $result
}
$script:checks++
if ($null -ne $inProcCreateError -or $null -eq $inProcGuardSb) {
    Write-CheckFail "in-process guard could not be built from guard.ps1 text replacement: $inProcCreateError"
}
else {
    $preDeny = 0
    $preAllow = 0
    foreach ($examplePayload in $ruleExamples.Values) {
        $v = Invoke-InProcessGuard ([string]$examplePayload)
        if ($v -eq '__QA_DENY__') { $preDeny++ }
        else { Write-CheckFail "in-process guard did not deny a blocked example (verdict='$v'): $($examplePayload.Substring(0, [Math]::Min(100, $examplePayload.Length)))" }
    }
    $harmlessPayloads = @((Bash 'dotnet build'), (Edit '/repo/src/Api/Program.cs'), (Bash 'rm src/Temp.cs'))
    foreach ($harmlessPayload in $harmlessPayloads) {
        $v = Invoke-InProcessGuard ([string]$harmlessPayload)
        if ($v -eq '__QA_ALLOW__') { $preAllow++ }
        else { Write-CheckFail "in-process guard did not allow a harmless example (verdict='$v'): $($harmlessPayload.Substring(0, [Math]::Min(100, $harmlessPayload.Length)))" }
    }
    if ($preDeny -eq 12 -and $preAllow -eq 3) {
        Write-Host "  ok       in-process guard: deny 12/12 blocked examples, allow 3/3 harmless"
    }
    else {
        Write-CheckFail "in-process guard pre-check counts wrong: deny=$preDeny (want 12), allow=$preAllow (want 3)"
    }
}

Write-Host ''
Write-Host 'Verifying seeded random comparison (300 requests, quick path vs real guard.ps1):'
$rng = [System.Random]::new(20261229)
$randKeywords = @('dotnet build', 'git', 'push', 'reset', 'checkout', 'restore', 'rm', '-rf', '-f', '--force', '--hard', '--delete', 'origin/main', 'main', 'HEAD', 'node_modules', 'src/bin', 'src/obj', '.git', 'echo ok', 'ls')
$randSeps = @(' ', '  ', '; ', ' && ', ' || ', ' | ', '\t', '\n', '\r')
$randQuotes = @('', '"', "'", '\"')
$randEscapes = @('', '\\', '\u0070', '\u0072', '\u0063', '\b', '\f', '$HOME', '$FOO')
function ConvertTo-JsonCommandText {
    param([string]$Cmd, [bool]$RealEscapes)
    if (-not $RealEscapes) { return $Cmd.Replace('\', '\\').Replace('"', '\"') }
    $sb2 = [System.Text.StringBuilder]::new()
    $ci = 0
    while ($ci -lt $Cmd.Length) {
        $ch = $Cmd[$ci]
        if ($ch -eq '\' -and ($ci + 1) -lt $Cmd.Length) {
            $nx = $Cmd[$ci + 1]
            if ($nx -in @('t', 'n', 'r', '"', '/')) {
                [void]$sb2.Append('\'); [void]$sb2.Append($nx); $ci += 2; continue
            }
            if ($nx -eq 'u' -and ($ci + 5) -lt $Cmd.Length -and $Cmd.Substring($ci + 2, 4) -match '^[0-9a-fA-F]{4}$') {
                [void]$sb2.Append($Cmd.Substring($ci, 6)); $ci += 6; continue
            }
            if ($nx -eq '\') {
                [void]$sb2.Append('\\'); $ci += 2; continue
            }
            # \b and \f stay double-escaped on purpose: quick-allow.sh rejects
            # those escapes and falls through, which the plain form also covers.
            [void]$sb2.Append('\\'); $ci += 1; continue
        }
        if ($ch -eq '"') { [void]$sb2.Append('\"'); $ci += 1; continue }
        [void]$sb2.Append($ch); $ci += 1
    }
    return $sb2.ToString()
}
$randPayloads = [System.Collections.Generic.List[string]]::new()
$randRealCount = 0
for ($i = 0; $i -lt 300; $i++) {
    $mode = $rng.Next(10)
    $parts = 1..$rng.Next(2, 5) | ForEach-Object { $randKeywords[$rng.Next($randKeywords.Count)] }
    $sep = $randSeps[$rng.Next($randSeps.Count)]
    $q = $randQuotes[$rng.Next($randQuotes.Count)]
    $esc = $randEscapes[$rng.Next($randEscapes.Count)]
    $cmd = ($parts -join $sep) + $esc
    if ($q) { $cmd = "$q$cmd$q" }
    if ($mode -eq 0) { $cmd = 'dotnet build ' + ('x' * $rng.Next(100, 17000)) }
    # A third of the requests carry real JSON escapes (\t \n \r \" \uXXXX stay
    # single-backslash in the JSON text and decode to tab/newline/CR/quote/p
    # in guard.ps1); the other two thirds use the plain doubled form above.
    $useRealEscapes = ($i % 3 -eq 0)
    if ($useRealEscapes) { $randRealCount++ }
    $safeCmd = ConvertTo-JsonCommandText $cmd $useRealEscapes
    if ($mode -eq 1) {
        $randPayloads.Add("{`"tool_input`":{`"command`":`"$safeCmd`"},`"tool_name`":`"Bash`"}")
    } elseif ($mode -eq 2) {
        $randPayloads.Add("{`"tool_name`":`"Bash`",`"tool_name`":`"Bash`",`"tool_input`":{`"command`":`"$safeCmd`"}}")
    } elseif ($mode -eq 3) {
        $randPayloads.Add("{`"cwd`":`"F:/Dev/demo`",`"tool_name`":`"Bash`",`"tool_input`":{`"command`":`"$safeCmd`"}}")
    } else {
        $randPayloads.Add("{`"session_id`":`"s-$i`",`"tool_name`":`"Bash`",`"tool_input`":{`"command`":`"$safeCmd`"}}")
    }
}
$randDriver = Join-Path ([System.IO.Path]::GetTempPath()) ("qa-rand-" + [guid]::NewGuid().ToString('N') + '.sh')
[System.IO.File]::WriteAllText($randDriver, ($batchDriverText -replace "`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
$randInput = ($randPayloads -join "`n") + "`n"
$randResult = Invoke-Process -FileName $bash -Arguments @((ConvertTo-PosixPath $randDriver), (ConvertTo-PosixPath (Join-Path $installedRepo 'scripts/hooks/quick-allow.sh'))) -InputText $randInput -EnvOverrides @{ CLAUDE_PROJECT_DIR = $installedPosix }
Remove-Item -LiteralPath $randDriver -Force -ErrorAction SilentlyContinue
$randAllowedIdx = [System.Collections.Generic.List[int]]::new()
$randCaseCount = 0
foreach ($line in ($randResult.Stdout -split "`n")) {
    if ($line -match '^CASE \d+ rc=\d+ ft=\d+$') { $randCaseCount++ }
    if ($line -match '^CASE (\d+) rc=0 ft=0$') { $randAllowedIdx.Add([int]$Matches[1] - 1) }
}
$script:checks++
if ($randCaseCount -eq 300) {
    Write-Host "  ok       random driver returned exactly 300 CASE lines"
}
else {
    Write-CheckFail "random driver returned $randCaseCount CASE lines, expected exactly 300 (driver exit=$($randResult.ExitCode), stderr='$($randResult.Stderr.Trim().Substring(0, [Math]::Min(200, $randResult.Stderr.Trim().Length)))')"
}
$script:checks++
if ($randAllowedIdx.Count -ge 80) {
    Write-Host "  ok       random quick-allowed count $($randAllowedIdx.Count) is at least 80"
}
else {
    Write-CheckFail "only $($randAllowedIdx.Count) of 300 random requests were quick-allowed, expected at least 80; the random comparison is not proving much"
}
$randMismatches = 0
$randInvalidVerdicts = 0
foreach ($idx in $randAllowedIdx) {
    $verdict = Invoke-InProcessGuard $randPayloads[$idx]
    if ($verdict -eq '__QA_DENY__') {
        $randMismatches++
        Write-CheckFail "random request #$idx was quick-allowed but BLOCKED by guard.ps1: $($randPayloads[$idx].Substring(0, [Math]::Min(120, $randPayloads[$idx].Length)))"
    }
    elseif ($verdict -ne '__QA_ALLOW__') {
        $randInvalidVerdicts++
        Write-CheckFail "random request #$idx got invalid in-process guard verdict '$verdict' (expected exactly __QA_ALLOW__ or __QA_DENY__): guard.ps1 may swallow the throw or exit another way"
    }
}
$script:checks++
if ($randMismatches -eq 0 -and $randInvalidVerdicts -eq 0) {
    Write-Host "  ok       seeded random comparison: $($randPayloads.Count) requests ($randRealCount with real JSON escapes), $($randAllowedIdx.Count) quick-allowed, 0 blocked by guard.ps1, 0 invalid verdicts"
}

foreach ($path in $tempReposToClean) {
    Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:FakePwshDir) {
    Remove-Item -LiteralPath $script:FakePwshDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($failures -gt 0) {
    Write-Host "$failures of $checks checks FAILED." -ForegroundColor Red
    exit 1
}
Write-Host "All $checks checks passed." -ForegroundColor Green
exit 0

