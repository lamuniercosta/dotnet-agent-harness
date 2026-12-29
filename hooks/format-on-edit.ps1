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

function Test-HasPreprocessorIf {
    param([string]$FilePath)
    try {
        $text = [System.IO.File]::ReadAllText($FilePath)
        return ($text -match '(?m)^\s*#\s*(if|elif)\b')
    } catch {
        return $true
    }
}

function Test-BuildFileRequiresProjectMode {
    param([string]$BuildFilePath)
    try {
        $text = [System.IO.File]::ReadAllText($BuildFilePath)
    } catch {
        return $true
    }
    if ($text -match 'GlobalAnalyzerConfigFiles') { return $true }
    if (($text -match '(?is)<\s*Compile\b') -and ($text -match '(?is)\bRemove\s*=')) { return $true }
    if ($text -match '\b(EnableDefaultCompileItems|EnableDefaultItems)\b') { return $true }
    $withoutHarmlessImports = [regex]::Replace(
        $text,
        '(?is)<\s*Import\b[^>]*\bProject\s*=\s*(?:"[^"]*GetPathOfFileAbove[^"]*"|''[^'']*GetPathOfFileAbove[^'']*'')[^>]*>',
        ''
    )
    if ($withoutHarmlessImports -match '(?is)<\s*Import\b') { return $true }
    return $false
}

function Test-HasGlobalConfig {
    param([string]$ProjectPath, [string[]]$Files)
    if (Test-BuildFileRequiresProjectMode -BuildFilePath $ProjectPath) { return $true }

    $checkedDirs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($f in $Files) {
        $d = [System.IO.Path]::GetDirectoryName($f)
        while ($d -and $checkedDirs.Add($d)) {
            if (Test-Path -LiteralPath (Join-Path $d '.globalconfig') -PathType Leaf) { return $true }
            $parent = [System.IO.Path]::GetDirectoryName($d)
            if ($parent -eq $d) { break }
            $d = $parent
        }
    }

    $pd = [System.IO.Path]::GetDirectoryName($ProjectPath)
    while ($pd) {
        foreach ($name in @('Directory.Build.props', 'Directory.Build.targets')) {
            $candidate = Join-Path $pd $name
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                if (Test-BuildFileRequiresProjectMode -BuildFilePath $candidate) { return $true }
            }
        }
        $parent = [System.IO.Path]::GetDirectoryName($pd)
        if ($parent -eq $pd) { break }
        $pd = $parent
    }
    return $false
}

function Invoke-DotnetFormat {
    param([string]$Runner, [string]$WorkDir, [string[]]$FormatArgs, [string]$Project)
    $global:LASTEXITCODE = $null
    $origLocation = Get-Location
    try {
        Set-Location -LiteralPath $WorkDir
        & $Runner @FormatArgs 1>$null 2>$null
    } finally {
        Set-Location -LiteralPath $origLocation
    }
    $exit = $LASTEXITCODE
    if ($null -ne $exit -and $exit -ne 0) {
        [Console]::Error.WriteLine("format-on-edit: dotnet format failed for $Project (exit $exit)")
    }
}

foreach ($kvp in $filesByProject.GetEnumerator()) {
    $project = $kvp.Key
    $includeFiles = @($kvp.Value)
    $projectDir = Split-Path -Parent $project

    # --include scopes the run to the edited files; formatting the whole
    # project on every keystroke would be unusably slow on a large solution.
    # --folder skips MSBuild, so fall back to the project when preprocessor
    # branches or a global config can change the result.
    if (Test-HasGlobalConfig -ProjectPath $project -Files $includeFiles) {
        $projectRelFiles = foreach ($f in $includeFiles) { [System.IO.Path]::GetRelativePath($projectDir, $f) }
        $folderRelFiles = @()
    } else {
        $projectRelFiles = [System.Collections.Generic.List[string]]::new()
        $folderRelFiles = [System.Collections.Generic.List[string]]::new()
        foreach ($f in $includeFiles) {
            $rel = [System.IO.Path]::GetRelativePath($projectDir, $f)
            if (Test-HasPreprocessorIf -FilePath $f) {
                [void]$projectRelFiles.Add($rel)
            } else {
                [void]$folderRelFiles.Add($rel)
            }
        }
    }

    if (@($folderRelFiles).Count -gt 0) {
        $dotnetArgs = @('format', 'whitespace', $projectDir, '--folder', '--include') + @($folderRelFiles) + @('--verbosity', 'quiet')
        Invoke-DotnetFormat -Runner $dotnetRunner -WorkDir $projectDir -FormatArgs $dotnetArgs -Project $project
    }
    if (@($projectRelFiles).Count -gt 0) {
        $dotnetArgs = @('format', 'whitespace', $project, '--include') + @($projectRelFiles) + @('--verbosity', 'quiet')
        Invoke-DotnetFormat -Runner $dotnetRunner -WorkDir $projectDir -FormatArgs $dotnetArgs -Project $project
    }
}

Allow
