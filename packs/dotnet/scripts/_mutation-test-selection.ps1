#!/usr/bin/env pwsh
# Static test selector for the mutation gate.
#
# What it is: a static reverse-reference closure that runs from the changed files of the
# mutated project to the test classes that can reach them. Every .cs file of the universe -
# the mutated project, the eligible test projects, and everything those test projects reach
# through ProjectReference - is parsed once for the identifiers it references and the names
# it exports (types, delegates, classic and C# 14 extension members). A changed file seeds
# the closure with its exports; a file that references a seed is visited and its exports are
# added; the qualified names of the test classes in the visited test files become the
# `FullyQualifiedName~<Ns.Class>` filter the gate hands to Stryker's `test-case-filter`.
#
# Dot-sourced by run-mutation.ps1 immediately after _gate-common.ps1. It only ever reads
# files: no process, no build, no network, no writes, and no global state beyond the
# script-scope caches below.
#
# It is a PowerShell script rather than a Roslyn tool on purpose: the gate must run wherever
# the harness runs, before any restore or build, and over-selection is safe while
# under-selection is not. A name it cannot see (reflection on a computed string, a name
# reached only through generated source) is treated as "not referenced", so the caller keeps
# the full run whenever the closure would otherwise be suspiciously small or absent.
#
# Functions only: dot-source this file.

Set-StrictMode -Version Latest

# C# reserved and contextual keywords. The type-declaration regex below scans masked text,
# where `foreach (var record in items)` reads as `record in` and `where T : class` reads as
# `class` followed by whatever comes next, so it can capture a keyword as a type name. An
# exported `in` or `where` would pull in nearly every file in the universe, which is the one
# direction this selector must not fail in silently.
$script:SelectorKeywords = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@(
        'abstract', 'as', 'async', 'await', 'base', 'bool', 'break', 'byte', 'case', 'catch',
        'char', 'checked', 'class', 'const', 'continue', 'decimal', 'default', 'delegate', 'do',
        'double', 'else', 'enum', 'event', 'explicit', 'extern', 'false', 'finally', 'fixed',
        'float', 'for', 'foreach', 'goto', 'if', 'implicit', 'in', 'int', 'interface', 'internal',
        'is', 'lock', 'long', 'namespace', 'new', 'null', 'object', 'operator', 'out', 'override',
        'params', 'private', 'protected', 'public', 'readonly', 'ref', 'return', 'sbyte', 'sealed',
        'short', 'sizeof', 'stackalloc', 'static', 'string', 'struct', 'switch', 'this', 'throw',
        'true', 'try', 'typeof', 'uint', 'ulong', 'unchecked', 'unsafe', 'ushort', 'using',
        'virtual', 'void', 'volatile', 'while',
        'add', 'alias', 'and', 'args', 'allows', 'ascending', 'by', 'descending', 'dynamic',
        'equals', 'extension', 'field', 'file', 'from', 'get', 'global', 'group', 'init', 'into',
        'join', 'let', 'managed', 'nameof', 'nint', 'not', 'notnull', 'nuint', 'on', 'or',
        'orderby', 'partial', 'record', 'remove', 'required', 'scoped', 'select', 'set',
        'unmanaged', 'value', 'var', 'when', 'where', 'with', 'yield'
    ),
    [System.StringComparer]::Ordinal)

# Every pattern is built once here, compiled. Rebuilding one per file was the prototype's
# dominant cost: it indexed 1,063 files in about 70 s, this file in about 2 s.
$script:SelectorOptions = [System.Text.RegularExpressions.RegexOptions]::Compiled

# Reference stripping. One pass, left to right, so a `//` inside a string is consumed by the
# string alternative before the comment alternative can see it. Comments and char literals
# become a space, and so does a *plain* string literal - regular, verbatim or raw, with no `$`
# before its first quote. Plain string text is not a reference: a message such as
# "Movie id must be greater than zero." used to make MovieId.cs reference Movie, which pulled
# in 185 files, and measured against past LamuFlix gate reports that string text was the
# largest remaining source of over-selection. An interpolated string literal keeps only the
# identifiers inside its interpolation holes: the `i` group marks such a literal, so the
# harvest below can find its holes and then blank the whole literal. Char literals
# deliberately yield none: harvesting `'\n'` would add the reference `n` to nearly every file
# and collapse the closure into over-selection. Over-selection only costs time: an extra test
# can only bring the narrowed run closer to a full one. So a hole read loosely is
# acceptable: `{{x}}` escapes and `$$` raw holes both come out
# as a hole containing `x`, and a format specifier such as `:N2` may add a junk identifier.
$script:SelectorStripPattern = @'
(?<lc>//[^\r\n]*)|(?<bc>/\*[\s\S]*?\*/)|(?<chr>'(?:\\.|[^'\\\r\n])*')|(?<s>(?<i>\$+(?<rq>"{3,})[\s\S]*?\k<rq>|(?:@\$+|\$+@)"(?:[^"]|"")*"|\$+"(?:\\.|[^"\\\r\n])*")|(?<prq>"{3,})[\s\S]*?\k<prq>|@"(?:[^"]|"")*"|"(?:\\.|[^"\\\r\n])*")
'@.Trim()
$script:SelectorStripRegex = [regex]::new($script:SelectorStripPattern, $script:SelectorOptions)

# Interpolated string literals, as `i` marks them in the strip pattern. Only ever matched
# against text whose comments and plain strings are already blanked, so a literal inside a
# comment or inside a plain string cannot be read as interpolated. The hole pattern allows
# one level of nested braces, which covers a hole that itself contains an interpolated
# string, and is precise enough for a reference set.
$script:SelectorInterpolatedRegex = [regex]::new(
    '(?<iraw>\$+(?<irq>"{3,})[\s\S]*?\k<irq>)|(?<iverb>(?:@\$+|\$+@)"(?:[^"]|"")*")|(?<ireg>\$+"(?:\\.|[^"\\\r\n])*")',
    $script:SelectorOptions)
$script:SelectorInterpolationHoleRegex = [regex]::new(
    '\{(?<h>[^{}]*(?:\{[^{}]*\}[^{}]*)*)\}',
    $script:SelectorOptions)

# Declaration masking. Comments, string literals and char literals all become one space, so
# `class` text inside a literal cannot create a phantom type and a brace inside one cannot
# unbalance the pair map. Positions are only ever compared with other positions of this
# masked text, so it does not have to keep the original length.
$script:SelectorMaskPattern = @'
(?<lc>//[^\r\n]*)|(?<bc>/\*[\s\S]*?\*/)|(?<raw>\$*(?<rq>"{3,})[\s\S]*?\k<rq>)|(?<verb>(?:@\$*|\$+@)"(?:[^"]|"")*")|(?<reg>\$*"(?:\\.|[^"\\\r\n])*")|(?<chr>'(?:\\.|[^'\\\r\n])*')
'@.Trim()
$script:SelectorMaskRegex = [regex]::new($script:SelectorMaskPattern, $script:SelectorOptions)

$script:SelectorTypeDeclRegex = [regex]::new(
    '\b(?<kind>class|struct|interface|enum|record(?:\s+(?:class|struct))?)\s+(?<name>@?[A-Za-z_][A-Za-z0-9_]*)',
    $script:SelectorOptions)
$script:SelectorDelegateRegex = [regex]::new(
    '\bdelegate\s+[^;{}]*?(?<name>@?[A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^<>(){};]*>)?\s*\(',
    $script:SelectorOptions)
$script:SelectorExtensionRegex = [regex]::new(
    '(?<name>@?[A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^<>(){};]*>)?\s*\(\s*this\s',
    $script:SelectorOptions)
$script:SelectorExtensionBlockRegex = [regex]::new(
    '\bextension\s*(?:<[^<>]*>)?\s*\(',
    $script:SelectorOptions)
$script:SelectorExtensionMemberRegex = [regex]::new(
    '(?m)^[ \t]*(?:\[[^\r\n]*\]\s*)*(?:public|internal|protected|private)\b[^\r\n;{}]*?(?<name>@?[A-Za-z_][A-Za-z0-9_]*)\s*(?=\(|\{|=>)',
    $script:SelectorOptions)
$script:SelectorNamespaceRegex = [regex]::new(
    '\bnamespace\s+(?<name>[A-Za-z_][A-Za-z0-9_.]*)\s*(?<term>[;{])',
    $script:SelectorOptions)
$script:SelectorIdentifierRegex = [regex]::new('@?[A-Za-z_][A-Za-z0-9_]*', $script:SelectorOptions)
$script:SelectorNonIdentifierRegex = [regex]::new('[^A-Za-z0-9_]+', $script:SelectorOptions)
# A type declaration is followed by its body brace or, if it has no body, by a semicolon.
$script:SelectorBodyProbeCharacters = [char[]]'{;'

function Resolve-SelectorPath {
    <#
    .SYNOPSIS
        Resolves a path against a base directory and normalises it.
    .DESCRIPTION
        Returns the absolute path with forward slashes replaced by the platform separator.
        Does not require the path to exist.
    .PARAMETER BasePath
        Directory used for relative paths.
    .PARAMETER Path
        Absolute or relative path.
    #>
    param(
        [Parameter(Mandatory)][string]$BasePath,
        [Parameter(Mandatory)][string]$Path
    )

    $candidate = if ([System.IO.Path]::IsPathRooted($Path)) { $Path } else { Join-Path $BasePath $Path }
    return [System.IO.Path]::GetFullPath($candidate)
}

function Get-SelectorProjectReferences {
    <#
    .SYNOPSIS
        Returns the existing project paths referenced by a .csproj file.
    .DESCRIPTION
        Reads ProjectReference Include attributes with a regex so both slash styles and
        unusual XML formatting are handled. Relative paths resolve against the folder of
        the referencing project. References that do not exist on disk are dropped.
    .PARAMETER ProjectPath
        Absolute path of the .csproj file.
    #>
    param(
        [Parameter(Mandatory)][string]$ProjectPath
    )

    $result = [System.Collections.Generic.List[string]]::new()
    if (-not (Test-Path -LiteralPath $ProjectPath -PathType Leaf)) {
        return $result
    }

    $text = [System.IO.File]::ReadAllText($ProjectPath)
    $projectDir = [System.IO.Path]::GetDirectoryName($ProjectPath)
    foreach ($match in [regex]::Matches($text, 'ProjectReference\b[^>]*?\bInclude\s*=\s*(?:"([^"]+)"|''([^'']+)'')', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
        $include = if ($match.Groups[1].Success) { $match.Groups[1].Value } else { $match.Groups[2].Value }
        $resolved = Resolve-SelectorPath -BasePath $projectDir -Path $include
        if (Test-Path -LiteralPath $resolved -PathType Leaf) {
            $result.Add($resolved)
        }
    }

    return $result
}

function Get-SelectorBracePairs {
    <#
    .SYNOPSIS
        Maps each opening brace position to its matching closing brace position.
    .DESCRIPTION
        The supplied text must already have comments and string/char literals blanked.
        Only the brace positions are walked, never every character. Unbalanced braces are
        tolerated; unmatched opens map to the end of the text.
    .PARAMETER Text
        Masked source text.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text
    )

    $pairs = [System.Collections.Generic.Dictionary[int, int]]::new()
    $stack = [System.Collections.Generic.Stack[int]]::new()
    $length = $Text.Length
    $position = 0
    while ($position -lt $length) {
        $open = $Text.IndexOf([char]'{', $position)
        $close = $Text.IndexOf([char]'}', $position)
        if ($open -lt 0 -and $close -lt 0) { break }
        if ($close -lt 0 -or ($open -ge 0 -and $open -lt $close)) {
            $stack.Push($open)
            $position = $open + 1
        }
        else {
            if ($stack.Count -gt 0) { $pairs[$stack.Pop()] = $close }
            $position = $close + 1
        }
    }
    while ($stack.Count -gt 0) {
        $pairs[$stack.Pop()] = $Text.Length
    }
    return $pairs
}

function Get-SelectorTypeBaseText {
    <#
    .SYNOPSIS
        Extracts the base-list text that follows a declared type name.
    .DESCRIPTION
        Skips generic type parameters and a primary-constructor parameter list, then reads
        from the first colon up to a body brace, semicolon or `where` constraint clause.
        Returns the trimmed text or an empty string.
    .PARAMETER Text
        Masked source text.
    .PARAMETER StartIndex
        Index immediately after the declared type name.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][int]$StartIndex
    )

    $length = $Text.Length
    $i = $StartIndex
    while ($i -lt $length -and [char]::IsWhiteSpace($Text[$i])) { $i++ }

    if ($i -lt $length -and $Text[$i] -eq [char]'<') {
        $depth = 0
        while ($i -lt $length) {
            if ($Text[$i] -eq [char]'<') { $depth++ }
            elseif ($Text[$i] -eq [char]'>') {
                $depth--
                if ($depth -le 0) { $i++; break }
            }
            $i++
        }
    }

    while ($i -lt $length -and [char]::IsWhiteSpace($Text[$i])) { $i++ }

    if ($i -lt $length -and $Text[$i] -eq [char]'(') {
        $depth = 0
        while ($i -lt $length) {
            if ($Text[$i] -eq [char]'(') { $depth++ }
            elseif ($Text[$i] -eq [char]')') {
                $depth--
                if ($depth -le 0) { $i++; break }
            }
            $i++
        }
    }

    while ($i -lt $length -and [char]::IsWhiteSpace($Text[$i])) { $i++ }
    if ($i -ge $length -or $Text[$i] -ne [char]':') { return '' }

    $start = $i + 1
    $j = $start
    $depth = 0
    while ($j -lt $length) {
        $ch = $Text[$j]
        if ($ch -eq [char]'<' -or $ch -eq [char]'(' -or $ch -eq [char]'[') {
            $depth++
        }
        elseif ($ch -eq [char]'>' -or $ch -eq [char]')' -or $ch -eq [char]']') {
            if ($depth -gt 0) { $depth-- }
        }
        elseif ($depth -eq 0 -and ($ch -eq [char]'{' -or $ch -eq [char]';')) {
            break
        }
        elseif ($depth -eq 0 -and $ch -eq [char]'w') {
            if ($j + 5 -le $length -and $Text.Substring($j, 5) -eq 'where') {
                $before = if ($j -gt 0) { $Text[$j - 1] } else { ' ' }
                if (-not ([char]::IsLetterOrDigit($before) -or $before -eq [char]'_')) { break }
            }
        }
        $j++
    }

    return $Text.Substring($start, $j - $start).Trim()
}

function Get-SelectorFileFacts {
    <#
    .SYNOPSIS
        Parses one C# source text into references, exports and type declarations.
    .DESCRIPTION
        Compiled regexes only, and no loop over characters or tokens: the strip pass yields
        every identifier as one `string[]` handed straight to the HashSet constructor, the mask
        pass feeds every declaration regex, and the brace pass walks only brace positions.
        References are comments, char literals and plain string literals removed, then split on
        non-identifier runs, so `@` is dropped; the only loop is over the interpolated string
        literals, of which there are few, and only their interpolation holes contribute. Plain
        string text deliberately contributes nothing: it was the largest remaining source of
        over-selection. Exports are declared type names (an `Attribute` suffix also exports the
        bare name), delegate names, classic extension method names and, when a C# 14 extension
        block is present, its member names. A captured C# keyword is never exported, and a type
        name that is only ever declared nested in this file is not exported either. Type
        declarations carry name, kind, base-list text, namespace and a nested flag.
    .PARAMETER Text
        C# source text.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text
    )

    # Pass one keeps interpolated literals in place and blanks everything else, so pass two
    # (and the hole harvest) can only ever see real interpolated literals.
    $commentFree = $script:SelectorStripRegex.Replace($Text, ' ${i} ')
    $holes = [System.Text.StringBuilder]::new()
    foreach ($literal in $script:SelectorInterpolatedRegex.Matches($commentFree)) {
        foreach ($hole in $script:SelectorInterpolationHoleRegex.Matches($literal.Value)) {
            [void]$holes.Append(' ').Append($hole.Groups['h'].Value)
        }
    }
    $stripped = $script:SelectorInterpolatedRegex.Replace($commentFree, ' ')
    $references = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]$script:SelectorNonIdentifierRegex.Split($stripped + $holes.ToString()),
        [System.StringComparer]::Ordinal)

    $mask = $script:SelectorMaskRegex.Replace($Text, ' ')

    $exports = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

    # Names a delegate or extension member claimed, so the nested-type rule below never
    # removes one of those exports.
    $nonTypeExports = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

    $typeMatches = $script:SelectorTypeDeclRegex.Matches($mask)
    foreach ($match in $typeMatches) {
        $name = $match.Groups['name'].Value
        if ($name.Length -gt 0 -and $name[0] -eq [char]'@') { $name = $name.Substring(1) }
        if ($script:SelectorKeywords.Contains($name)) { continue }
        [void]$exports.Add($name)
        if ($name.EndsWith('Attribute', [System.StringComparison]::Ordinal) -and $name.Length -gt 9) {
            [void]$exports.Add($name.Substring(0, $name.Length - 9))
        }
    }

    # Each of the next three scans is skipped unless the literal word it needs is present:
    # measured over the LamuFlix universe, the extension-method scan alone cost 1.6 s of a
    # 11 s index over 1,063 files and matched 43 of them. A substring test is sound because
    # every one of these constructs contains its keyword (and an extension method always
    # contains the token `this`).
    if ($mask.IndexOf('delegate', [System.StringComparison]::Ordinal) -ge 0) {
        foreach ($match in $script:SelectorDelegateRegex.Matches($mask)) {
            $name = $match.Groups['name'].Value
            if ($name.Length -gt 0 -and $name[0] -eq [char]'@') { $name = $name.Substring(1) }
            if ($name.Length -eq 0 -or $script:SelectorKeywords.Contains($name)) { continue }
            [void]$nonTypeExports.Add($name)
            [void]$exports.Add($name)
        }
    }

    if ($mask.IndexOf('this', [System.StringComparison]::Ordinal) -ge 0) {
        foreach ($match in $script:SelectorExtensionRegex.Matches($mask)) {
            $name = $match.Groups['name'].Value
            if ($name.Length -gt 0 -and $name[0] -eq [char]'@') { $name = $name.Substring(1) }
            if ($name.Length -eq 0 -or $script:SelectorKeywords.Contains($name)) { continue }
            [void]$nonTypeExports.Add($name)
            [void]$exports.Add($name)
        }
    }

    $bracePairs = Get-SelectorBracePairs -Text $mask

    if ($mask.IndexOf('extension', [System.StringComparison]::Ordinal) -ge 0 -and $script:SelectorExtensionBlockRegex.IsMatch($mask)) {
        $blocks = [System.Collections.Generic.List[object]]::new()
        $incomplete = $false
        foreach ($match in $script:SelectorExtensionBlockRegex.Matches($mask)) {
            $open = $mask.IndexOf('{', $match.Index + $match.Length)
            if ($open -lt 0 -or -not $bracePairs.ContainsKey($open) -or $bracePairs[$open] -ge $mask.Length) {
                $incomplete = $true
                break
            }
            $blocks.Add([pscustomobject]@{ Start = $open; End = $bracePairs[$open] })
        }

        $memberMatches = [System.Collections.Generic.List[object]]::new()
        if ($incomplete) {
            foreach ($match in $script:SelectorExtensionMemberRegex.Matches($mask)) {
                $memberMatches.Add($match)
            }
        }
        else {
            foreach ($block in $blocks) {
                $slice = $mask.Substring($block.Start, $block.End - $block.Start + 1)
                foreach ($match in $script:SelectorExtensionMemberRegex.Matches($slice)) {
                    $memberMatches.Add($match)
                }
            }
        }

        foreach ($match in $memberMatches) {
            $name = $match.Groups['name'].Value
            if ($name.Length -gt 0 -and $name[0] -eq [char]'@') { $name = $name.Substring(1) }
            if ($name.Length -eq 0 -or $script:SelectorKeywords.Contains($name)) { continue }
            [void]$nonTypeExports.Add($name)
            [void]$exports.Add($name)
        }
    }

    $fileScopedNamespaces = [System.Collections.Generic.List[object]]::new()
    $blockNamespaces = [System.Collections.Generic.List[object]]::new()
    $namespaceMatches = if ($mask.IndexOf('namespace', [System.StringComparison]::Ordinal) -ge 0) {
        $script:SelectorNamespaceRegex.Matches($mask)
    }
    else { @() }
    foreach ($match in $namespaceMatches) {
        $name = $match.Groups['name'].Value
        if ($match.Groups['term'].Value -eq ';') {
            $fileScopedNamespaces.Add([pscustomobject]@{ Name = $name; Start = $match.Index; End = $mask.Length })
        }
        else {
            $open = $mask.IndexOf('{', $match.Index)
            $close = if ($open -ge 0 -and $bracePairs.ContainsKey($open)) { $bracePairs[$open] } else { $mask.Length }
            $blockNamespaces.Add([pscustomobject]@{ Name = $name; Start = $match.Index; End = $close })
        }
    }

    $typeDecls = [System.Collections.Generic.List[object]]::new()
    foreach ($match in $typeMatches) {
        $kind = $match.Groups['kind'].Value -replace '\s+', ' '
        $name = $match.Groups['name'].Value
        if ($name.Length -gt 0 -and $name[0] -eq [char]'@') { $name = $name.Substring(1) }
        # The export loop already skips a captured keyword; this one has to as well, or
        # `where T : class where U : struct` becomes a TypeDecls entry named `where`, which
        # would add a junk test term and a bogus body that flags real types as nested.
        if ($name.Length -eq 0 -or $script:SelectorKeywords.Contains($name)) { continue }

        $baseText = Get-SelectorTypeBaseText -Text $mask -StartIndex ($match.Index + $match.Length)

        $namespaceParts = [System.Collections.Generic.List[string]]::new()
        foreach ($ns in $fileScopedNamespaces) {
            if ($ns.Start -le $match.Index -and $match.Index -le $ns.End) { $namespaceParts.Add($ns.Name) }
        }
        for ($nsIndex = 0; $nsIndex -lt $blockNamespaces.Count; $nsIndex++) {
            $ns = $blockNamespaces[$nsIndex]
            if ($ns.Start -le $match.Index -and $match.Index -le $ns.End) { $namespaceParts.Add($ns.Name) }
        }
        $namespace = $namespaceParts -join '.'

        # A type without a body has no body: `record R(int X);` is a declaration statement,
        # so the next brace after its name can belong to a later type or to a block
        # namespace, and taking it would flag that namespace's types as nested inside R.
        $bodyProbe = $mask.IndexOfAny($script:SelectorBodyProbeCharacters, $match.Index + $match.Length)
        $bodyOpen = if ($bodyProbe -ge 0 -and $mask[$bodyProbe] -eq [char]'{') { $bodyProbe } else { -1 }
        $bodyClose = if ($bodyOpen -lt 0) { -1 }
        elseif ($bracePairs.ContainsKey($bodyOpen)) { $bracePairs[$bodyOpen] }
        else { $bodyOpen }

        $typeDecls.Add([pscustomobject]@{
                Name      = $name
                Kind      = $kind
                BaseText  = $baseText
                Namespace = $namespace
                Nested    = $false
                Index     = $match.Index
                BodyOpen  = $bodyOpen
                BodyClose = $bodyClose
            })
    }

    foreach ($decl in $typeDecls) {
        foreach ($other in $typeDecls) {
            if ([object]::ReferenceEquals($decl, $other)) { continue }
            if ($other.BodyOpen -ge 0 -and $other.BodyOpen -lt $decl.Index -and $decl.Index -lt $other.BodyClose) {
                $decl.Nested = $true
                break
            }
        }
    }

    # A nested type name is not exported. Nesting is common and unqualified: `Log`,
    # `Candidate` or `Failed` is declared inside many unrelated files, and exporting the name
    # linked every one of them - `Log` alone pulled 19 to 22 files into every closure. This is
    # sound at file level because code outside the outer type can only name a nested type as
    # `Outer.Inner`, through `using static` or an alias naming `Outer`, from a partial
    # declaration of `Outer`, or from a type derived directly or transitively from `Outer`.
    # Each of those files references `Outer` or a type the closure already reaches from
    # `Outer`, and `Outer` is exported, so the nested file is still reached from `Outer`. A
    # name that is also declared at top level in this same file stays exported, and TypeDecls
    # is left untouched because test terms still need nested declarations.
    $topLevelNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($decl in $typeDecls) {
        if (-not $decl.Nested -and $decl.Name.Length -gt 0) { [void]$topLevelNames.Add($decl.Name) }
    }
    foreach ($decl in $typeDecls) {
        if (-not $decl.Nested -or $decl.Name.Length -eq 0) { continue }
        if ($topLevelNames.Contains($decl.Name)) { continue }
        if ($nonTypeExports.Contains($decl.Name)) { continue }
        [void]$exports.Remove($decl.Name)
        if ($decl.Name.EndsWith('Attribute', [System.StringComparison]::Ordinal) -and $decl.Name.Length -gt 9) {
            $bare = $decl.Name.Substring(0, $decl.Name.Length - 9)
            if (-not $topLevelNames.Contains($bare)) { [void]$exports.Remove($bare) }
        }
    }

    return [pscustomobject]@{
        References = $references
        Exports    = $exports
        TypeDecls  = $typeDecls
    }
}

function New-SelectorSourceIndex {
    <#
    .SYNOPSIS
        Builds the project/file universe and a reverse reference index for selection.
    .DESCRIPTION
        The universe contains the mutated project, all test projects, and every project
        reachable transitively through ProjectReference from the test projects. Every
        non bin/obj C# file of those projects is parsed once. A file belongs to the
        deepest project folder that contains it. The reverse index is built in two
        passes - every file's exports first, then, per file, its references intersected
        with that export set - so only an identifier some file declares can seed or
        extend the closure.
    .PARAMETER RepoRoot
        Repository root used for repo-relative paths.
    .PARAMETER MutatedProject
        Path of the .csproj being mutated (absolute or repo-relative).
    .PARAMETER TestProject
        Paths of the eligible test projects (absolute or repo-relative).
    .EXAMPLE
        $index = New-SelectorSourceIndex -RepoRoot F:\Dev\LamuFlix -MutatedProject src\LamuFlix.Core\LamuFlix.Core.csproj -TestProject tests\LamuFlix.UnitTests\LamuFlix.UnitTests.csproj
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$MutatedProject,
        [Parameter(Mandatory)][string[]]$TestProject
    )

    $buildWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)

    $mutatedPath = Resolve-SelectorPath -BasePath $RepoRoot -Path $MutatedProject
    $testPaths = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $TestProject) {
        $resolved = Resolve-SelectorPath -BasePath $RepoRoot -Path $item
        if (-not $testPaths.Contains($resolved)) { $testPaths.Add($resolved) }
    }

    $projectSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $queue = [System.Collections.Generic.Queue[string]]::new()
    if (Test-Path -LiteralPath $mutatedPath -PathType Leaf) {
        if ($projectSet.Add($mutatedPath)) { $queue.Enqueue($mutatedPath) }
    }
    foreach ($testPath in $testPaths) {
        if (Test-Path -LiteralPath $testPath -PathType Leaf) {
            if ($projectSet.Add($testPath)) { $queue.Enqueue($testPath) }
        }
    }

    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        foreach ($reference in (Get-SelectorProjectReferences -ProjectPath $current)) {
            if ($projectSet.Add($reference)) { $queue.Enqueue($reference) }
        }
    }

    $projectList = @($projectSet)
    $projectDirs = [System.Collections.Generic.List[object]]::new()
    foreach ($project in $projectList) {
        $dir = [System.IO.Path]::GetDirectoryName($project)
        $projectDirs.Add([pscustomobject]@{
                Project = $project
                Dir     = $dir.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
            })
    }
    $projectDirs = @($projectDirs | Sort-Object { $_.Dir.Length } -Descending)

    $testSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($testPath in $testPaths) { [void]$testSet.Add($testPath) }

    $files = [System.Collections.Generic.List[object]]::new()
    $seenFullPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $excludedSegment = [regex]'(^|[\\/])(bin|obj)([\\/]|$)'

    foreach ($project in $projectList) {
        $dir = [System.IO.Path]::GetDirectoryName($project)
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        foreach ($file in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.cs') {
            $full = $file.FullName
            if ($excludedSegment.IsMatch($full)) { continue }
            if (-not $seenFullPaths.Add($full)) { continue }

            $owner = $null
            foreach ($candidate in $projectDirs) {
                if ($full.StartsWith($candidate.Dir + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase) -or
                    $full.StartsWith($candidate.Dir + [System.IO.Path]::AltDirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $owner = $candidate.Project
                    break
                }
            }
            if ($null -eq $owner) { $owner = $project }

            $rel = [System.IO.Path]::GetRelativePath($RepoRoot, $full).Replace([System.IO.Path]::DirectorySeparatorChar, '/')
            $files.Add([pscustomobject]@{
                    Id       = $files.Count
                    FullPath = $full
                    RelPath  = $rel
                    Project  = $owner
                    IsTest   = $testSet.Contains($owner)
                    Facts    = $null
                })
        }
    }

    $allExports = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($file in $files) {
        $facts = Get-SelectorFileFacts -Text ([System.IO.File]::ReadAllText($file.FullPath))
        $file.Facts = $facts
        foreach ($export in $facts.Exports) { [void]$allExports.Add($export) }
    }

    $reverse = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[int]]]::new([System.StringComparer]::Ordinal)
    foreach ($file in $files) {
        # Only an identifier some file exports can seed or extend the closure, so the copy is
        # intersected with the export set before it reaches the index.
        $referenced = [System.Collections.Generic.HashSet[string]]::new($file.Facts.References, [System.StringComparer]::Ordinal)
        $referenced.IntersectWith($allExports)
        foreach ($reference in $referenced) {
            $list = $null
            if (-not $reverse.TryGetValue($reference, [ref]$list)) {
                $list = [System.Collections.Generic.List[int]]::new()
                $reverse[$reference] = $list
            }
            $list.Add($file.Id)
        }
    }

    $fileByRelPath = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $files) {
        $fileByRelPath[$file.RelPath] = $file
    }

    $testTerms = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($file in $files) {
        if (-not $file.IsTest) { continue }
        foreach ($decl in $file.Facts.TypeDecls) {
            if ($decl.Kind -in @('class', 'record', 'record class', 'record struct')) {
                $term = if ([string]::IsNullOrEmpty($decl.Namespace)) { $decl.Name } else { "$($decl.Namespace).$($decl.Name)" }
                [void]$testTerms.Add($term)
            }
        }
    }

    $buildWatch.Stop()

    $universeProjects = @($projectList | ForEach-Object {
            [System.IO.Path]::GetRelativePath($RepoRoot, $_).Replace([System.IO.Path]::DirectorySeparatorChar, '/')
        } | Sort-Object)

    return [pscustomobject]@{
        RepoRoot         = $RepoRoot
        MutatedProject   = $mutatedPath
        TestProjects     = @($testPaths)
        UniverseProjects = $universeProjects
        Files            = $files
        FileByRelPath    = $fileByRelPath
        ReverseIndex     = $reverse
        AllExports       = $allExports
        AllTestTerms     = @($testTerms)
        BuildMs          = [int]$buildWatch.ElapsedMilliseconds
    }
}

function Get-SelectorGenericIdentifiers {
    <#
    .SYNOPSIS
        Returns the identifiers found inside angle-bracket groups of a base list.
    .DESCRIPTION
        Used by the exports+generic seed mode. Only text inside <...> groups counts;
        nested groups are included. Identifiers outside angle brackets are ignored.
    .PARAMETER Text
        Base-list text.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text
    )

    $result = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    if ([string]::IsNullOrEmpty($Text)) { return $result }

    $depth = 0
    $offset = 0
    for ($i = 0; $i -lt $Text.Length; $i++) {
        if ($Text[$i] -eq [char]'<') {
            if ($depth -eq 0) { $offset = $i + 1 }
            $depth++
        }
        elseif ($Text[$i] -eq [char]'>') {
            if ($depth -gt 0) {
                $depth--
                if ($depth -eq 0) {
                    $inner = $Text.Substring($offset, $i - $offset)
                    foreach ($match in $script:SelectorIdentifierRegex.Matches($inner)) {
                        $name = $match.Value
                        if ($name.Length -gt 0 -and $name[0] -eq [char]'@') { $name = $name.Substring(1) }
                        [void]$result.Add($name)
                    }
                }
            }
        }
    }
    return $result
}

function Get-MutationTestSelection {
    <#
    .SYNOPSIS
        Selects test classes that could reach the changed source files.
    .DESCRIPTION
        Seeds come from the exports of changed source files. A reverse-reference closure
        visits every file that references a seed and pushes that file's exports. Test
        classes declared in visited test files (and changed test files) become
        FullyQualifiedName~ terms. If the selected share reaches -MaxShare, or no source
        file changed, Mode is 'full' and the filter is empty.
    .PARAMETER Index
        Index returned by New-SelectorSourceIndex.
    .PARAMETER ChangedFile
        Repo-relative changed paths (either separator, case-insensitive).
    .PARAMETER SeedMode
        exports (default), exports+generic, or exports+bases.
    .PARAMETER MaxShare
        Selected/all test-class term ratio at or above which the run falls back to full.
    .EXAMPLE
        $result = Get-MutationTestSelection -Index $index -ChangedFile src/LamuFlix.Core/Options/RecommendationOptions.cs
    #>
    param(
        [Parameter(Mandatory)][object]$Index,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ChangedFile,
        [ValidateSet('exports', 'exports+generic', 'exports+bases')][string]$SeedMode = 'exports',
        [double]$MaxShare = 0.6
    )

    $watch = [System.Diagnostics.Stopwatch]::StartNew()

    $changedSource = [System.Collections.Generic.List[object]]::new()
    $changedTest = [System.Collections.Generic.List[object]]::new()
    $ignored = [System.Collections.Generic.List[string]]::new()
    $changedSourceRel = [System.Collections.Generic.List[string]]::new()
    $changedTestRel = [System.Collections.Generic.List[string]]::new()

    foreach ($raw in $ChangedFile) {
        if ($null -eq $raw) { continue }
        $normalised = $raw.Replace('\', '/')
        $file = $null
        if ($Index.FileByRelPath.TryGetValue($normalised, [ref]$file)) {
            if ($file.IsTest) {
                $changedTest.Add($file)
                $changedTestRel.Add($file.RelPath)
            }
            elseif ($file.Project -eq $Index.MutatedProject) {
                $changedSource.Add($file)
                $changedSourceRel.Add($file.RelPath)
            }
            else {
                $ignored.Add($normalised)
            }
        }
        else {
            $ignored.Add($normalised)
        }
    }

    $seeds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($file in $changedSource) {
        foreach ($export in $file.Facts.Exports) { [void]$seeds.Add($export) }
    }

    if ($SeedMode -ne 'exports') {
        foreach ($file in $changedSource) {
            foreach ($decl in $file.Facts.TypeDecls) {
                if ([string]::IsNullOrEmpty($decl.BaseText)) { continue }
                if ($SeedMode -eq 'exports+generic') {
                    foreach ($name in (Get-SelectorGenericIdentifiers -Text $decl.BaseText)) {
                        if ($null -eq $name) { continue }
                        if ($Index.AllExports.Contains($name)) { [void]$seeds.Add($name) }
                    }
                }
                else {
                    foreach ($match in $script:SelectorIdentifierRegex.Matches($decl.BaseText)) {
                        $name = $match.Value
                        if ($name.Length -gt 0 -and $name[0] -eq [char]'@') { $name = $name.Substring(1) }
                        if ($Index.AllExports.Contains($name)) { [void]$seeds.Add($name) }
                    }
                }
            }
        }
    }

    $visited = [System.Collections.Generic.HashSet[int]]::new()
    $pulledBy = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $queue = [System.Collections.Generic.Queue[string]]::new()
    $queued = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

    foreach ($file in $changedSource) { [void]$visited.Add($file.Id) }
    foreach ($seed in $seeds) {
        if ($queued.Add($seed)) { $queue.Enqueue($seed) }
    }

    while ($queue.Count -gt 0) {
        $identifier = $queue.Dequeue()
        $list = $null
        if (-not $Index.ReverseIndex.TryGetValue($identifier, [ref]$list)) { continue }
        foreach ($fileId in $list) {
            if (-not $visited.Add($fileId)) { continue }
            $file = $Index.Files[$fileId]
            $pulledBy[$file.RelPath] = $identifier
            foreach ($export in $file.Facts.Exports) {
                if ($queued.Add($export)) { $queue.Enqueue($export) }
            }
        }
    }

    $selected = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($fileId in $visited) {
        $file = $Index.Files[$fileId]
        if (-not $file.IsTest) { continue }
        foreach ($decl in $file.Facts.TypeDecls) {
            if ($decl.Kind -in @('class', 'record', 'record class', 'record struct')) {
                $term = if ([string]::IsNullOrEmpty($decl.Namespace)) { $decl.Name } else { "$($decl.Namespace).$($decl.Name)" }
                [void]$selected.Add($term)
            }
        }
    }
    foreach ($file in $changedTest) {
        foreach ($decl in $file.Facts.TypeDecls) {
            if ($decl.Kind -in @('class', 'record', 'record class', 'record struct')) {
                $term = if ([string]::IsNullOrEmpty($decl.Namespace)) { $decl.Name } else { "$($decl.Namespace).$($decl.Name)" }
                [void]$selected.Add($term)
            }
        }
    }

    $terms = [string[]]@($selected)
    [array]::Sort($terms, [System.StringComparer]::Ordinal)

    $allTerms = [int]$Index.AllTestTerms.Count
    $share = if ($allTerms -eq 0) { 0.0 } else { [double]$terms.Count / [double]$allTerms }

    $mode = 'filtered'
    if ($changedSource.Count -eq 0 -or $share -ge $MaxShare) {
        $mode = 'full'
    }

    $filter = ''
    if ($mode -eq 'filtered' -and $terms.Count -gt 0) {
        $filter = ($terms | ForEach-Object { "FullyQualifiedName~$_" }) -join '|'
    }

    $seedArray = [string[]]@($seeds)
    [array]::Sort($seedArray, [System.StringComparer]::Ordinal)

    $visitedRel = [System.Collections.Generic.List[string]]::new()
    foreach ($fileId in $visited) { $visitedRel.Add($Index.Files[$fileId].RelPath) }
    $visitedRelSorted = [string[]]@($visitedRel)
    [array]::Sort($visitedRelSorted, [System.StringComparer]::Ordinal)

    $watch.Stop()

    return [pscustomobject]@{
        Mode               = $mode
        Filter             = $filter
        Terms              = $terms
        Share              = [math]::Round($share, 6)
        SeedMode           = $SeedMode
        Seeds              = $seedArray
        ChangedSourceFiles = [string[]]@($changedSourceRel)
        ChangedTestFiles   = [string[]]@($changedTestRel)
        IgnoredFiles       = [string[]]@($ignored)
        UniverseProjects   = $Index.UniverseProjects
        UniverseFileCount  = $Index.Files.Count
        VisitedFileCount   = $visited.Count
        VisitedFiles       = $visitedRelSorted
        PulledInBy         = $pulledBy
        ElapsedMs          = [int]$watch.ElapsedMilliseconds
    }
}

function Get-MutationRunTestSelection {
    <#
    .SYNOPSIS
        Decides the test selection one mutation-gate project run uses.
    .DESCRIPTION
        The one entry point run-mutation.ps1 calls. It indexes the universe, selects the test
        classes that can reach the project's changed files, and returns either a filter or a
        full-suite fallback with the reason for it. A filter is only used when it selects at
        least one test class and covers less than -MaxShare of them; everything else is a
        full run, so the gate can never be narrowed by an empty or suspicious selection.

        It never throws: a parser or I/O failure comes back as a full run whose reason starts
        with 'selector error:', because a gate that cannot select tests must still be able to
        measure every one of them.
    .PARAMETER RepoRoot
        Repository root.
    .PARAMETER MutatedProject
        Full path of the .csproj being mutated.
    .PARAMETER TestProject
        Full paths of the eligible test projects.
    .PARAMETER ChangedFile
        Repo-relative changed files of the diff, forward slashes.
    .PARAMETER MaxShare
        Selected/all test-class ratio at or above which the whole suite runs.
    .EXAMPLE
        $selection = Get-MutationRunTestSelection -RepoRoot $repoRoot -MutatedProject $projectPaths[$proj] -TestProject @($testProjectsByProject[$proj]) -ChangedFile $changedFiles
    #>
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$MutatedProject,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$TestProject,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ChangedFile,
        [double]$MaxShare = 0.6
    )

    $watch = [System.Diagnostics.Stopwatch]::StartNew()

    $result = [ordered]@{
        Mode            = 'full'
        Filter          = ''
        Reason          = ''
        SelectedClasses = 0
        TotalClasses    = 0
        Share           = 0.0
        VisitedFiles    = 0
        UniverseFiles   = 0
        ElapsedMs       = 0
    }

    try {
        $mutatedPath = Resolve-SelectorPath -BasePath $RepoRoot -Path $MutatedProject
        if (-not (Test-Path -LiteralPath $mutatedPath -PathType Leaf)) {
            throw "mutated project not found: $MutatedProject"
        }

        $index = New-SelectorSourceIndex -RepoRoot $RepoRoot -MutatedProject $mutatedPath -TestProject $TestProject
        $selection = Get-MutationTestSelection -Index $index -ChangedFile $ChangedFile -MaxShare $MaxShare

        $result.SelectedClasses = @($selection.Terms).Count
        $result.TotalClasses = @($index.AllTestTerms).Count
        $result.Share = [double]$selection.Share
        $result.VisitedFiles = [int]$selection.VisitedFileCount
        $result.UniverseFiles = [int]$index.Files.Count

        if (@($selection.ChangedSourceFiles).Count -eq 0) {
            $result.Reason = 'no changed file in the mutated project'
        }
        elseif (@($selection.Terms).Count -eq 0) {
            $result.Reason = 'no test class references the changed code'
        }
        elseif ([double]$selection.Share -ge $MaxShare) {
            $result.Reason = "selection covers $([int][math]::Round([double]$selection.Share * 100.0))% of test classes"
        }
        else {
            $result.Mode = 'filtered'
            $result.Filter = $selection.Filter
            $result.Reason = 'reverse-reference closure from the changed files'
        }
    }
    catch {
        $result.Mode = 'full'
        $result.Filter = ''
        $result.Reason = "selector error: $($_.Exception.Message)"
    }

    $watch.Stop()
    $result.ElapsedMs = [int]$watch.ElapsedMilliseconds

    return [pscustomobject]$result
}
