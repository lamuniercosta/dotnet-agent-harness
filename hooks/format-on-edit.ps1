#!/usr/bin/env pwsh
<#
  PostToolUse hook: format the file that was just edited.

  Keeps the working tree formatted as the agent works, so `dotnet format
  --verify-no-changes` (verify phase 8) does not fail at the end of a session
  over whitespace nobody chose. It fixes whitespace only; style fixes stay
  with `dotnet format --verify-no-changes` in `/verify` phase 8 and CI.

  Non-blocking by design: always exits 0. A formatter that can fail a turn is a
  formatter that gets disabled.
#>

param(
    [ValidateSet('Legacy', 'Cursor')]
    [string]$OutputContract = 'Legacy'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

function Allow {
    if ($OutputContract -eq 'Cursor') { [Console]::Out.WriteLine('{}') }
    exit 0
}

# Hosts send the payload as UTF-8 JSON; a Windows child inheriting an OEM
# console code page would mojibake non-ASCII paths and skip those files.
try { [Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
$raw = [Console]::In.ReadToEnd()
if ([string]::IsNullOrWhiteSpace($raw)) { Allow }

try { $payload = ConvertFrom-Json -InputObject $raw } catch { Allow }
if (-not $payload) { Allow }

function Get-Prop {
    param($Object, [string[]]$Names)
    if (-not $Object) { return $null }
    $available = @($Object.PSObject.Properties.Name)
    foreach ($name in $Names) {
        if ($available -contains $name) { return $Object.$name }
    }
    return $null
}

function Get-EditedFiles {
    param($Payload, $ToolInput)
    $direct = Get-Prop $ToolInput @('file_path', 'filePath', 'path', 'target_file')
    if (-not [string]::IsNullOrWhiteSpace($direct)) { return @($direct) }

    $command = Get-Prop $ToolInput @('command', 'cmd')
    if ([string]::IsNullOrWhiteSpace($command)) { return @() }

    $paths = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($command -split "`r?`n")) {
        if ($line -match '^\*\*\*\s+(?:Add|Update|Delete) File:\s*(.+?)\s*$' -or
            $line -match '^\*\*\*\s+Move to:\s*(.+?)\s*$') {
            [void]$paths.Add($Matches[1])
        }
    }
    return $paths
}

function Resolve-HookPath {
    param([string]$Path, $Payload, $ToolInput)
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    $cwd = Get-Prop $Payload @('cwd', 'working_directory', 'workingDirectory')
    if (-not $cwd) { $cwd = Get-Prop $ToolInput @('cwd', 'working_directory', 'workingDirectory') }
    if (-not $cwd) { return $Path }
    return [System.IO.Path]::GetFullPath($Path, $cwd)
}

$toolInput = Get-Prop $payload @('tool_input', 'toolInput', 'input', 'arguments')

$filesByProject = @{}

foreach ($candidate in (Get-EditedFiles $payload $toolInput)) {
    $file = Resolve-HookPath $candidate $payload $toolInput
    if (-not (Test-Path -LiteralPath $file)) { continue }
    if ([System.IO.Path]::GetExtension($file) -ne '.cs') { continue }

    # Never format generated or vendored output.
    if (($file -replace '\\', '/') -match '/(bin|obj|node_modules)/') { continue }

    # `dotnet format` needs a project or solution; find the nearest one upward.
    try {
        $dir = Split-Path -LiteralPath $file -Parent
    } catch {
        $dir = Split-Path -LiteralPath $file
    }
    $project = $null
    while ($dir -and -not $project) {
        $found = @(Get-ChildItem -LiteralPath $dir -Filter '*.csproj' -File -ErrorAction SilentlyContinue)
        if ($found.Count -gt 0) { $project = $found[0].FullName; break }
        try {
            $parent = Split-Path -LiteralPath $dir -Parent
        } catch {
            $parent = Split-Path -LiteralPath $dir
        }
        if ($parent -eq $dir) { break }
        $dir = $parent
    }
    if (-not $project) { continue }

    if (-not $filesByProject.ContainsKey($project)) {
        $filesByProject[$project] = [System.Collections.Generic.HashSet[string]]::new()
    }
    [void]$filesByProject[$project].Add($file)
}

# Resolve dotnet runner. Test seam: if FORMAT_ON_EDIT_DOTNET_SEAM=1, prefer a PATH shim.
$dotnetRunner = $null
if ($env:FORMAT_ON_EDIT_DOTNET_SEAM -eq '1') {
    $pathSep = if ($IsWindows) { ';' } else { ':' }
    foreach ($dir in ($env:PATH -split [regex]::Escape($pathSep))) {
        if ([string]::IsNullOrWhiteSpace($dir)) { continue }
        $shimCandidate = if ($IsWindows) { Join-Path $dir 'dotnet.ps1' } else { Join-Path $dir 'dotnet' }
        if ((Test-Path -LiteralPath $shimCandidate) -and -not (Test-Path -LiteralPath $shimCandidate -PathType Container)) {
            $dotnetRunner = $shimCandidate
            break
        }
    }
}

if (-not $dotnetRunner) {
    $dotnetApp = Get-Command dotnet -ErrorAction SilentlyContinue -CommandType Application
    if (-not $dotnetApp) { Allow }
    $dotnetRunner = $dotnetApp.Source
}

foreach ($kvp in $filesByProject.GetEnumerator()) {
    $project = $kvp.Key
    $includeFiles = @($kvp.Value)

    # --include scopes the run to the edited files; formatting the whole
    # project on every keystroke would be unusably slow on a large solution.
    $global:LASTEXITCODE = $null
    $projectDir = Split-Path -Parent $project
    $includeRelFiles = foreach ($f in $includeFiles) {
        [System.IO.Path]::GetRelativePath($projectDir, $f)
    }
    $dotnetArgs = @('format', 'whitespace', $projectDir, '--folder', '--include') + $includeRelFiles + @('--verbosity', 'quiet')
    $origLocation = Get-Location
    try {
        Set-Location -LiteralPath $projectDir
        & $dotnetRunner @dotnetArgs 1>$null 2>$null
    } finally {
        Set-Location -LiteralPath $origLocation
    }
    $exit = $LASTEXITCODE
    if ($null -ne $exit -and $exit -ne 0) {
        [Console]::Error.WriteLine("format-on-edit: dotnet format failed for $project (exit $exit)")
    }
}

Allow
