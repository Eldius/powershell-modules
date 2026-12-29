# FancyGit-Pwsh - a Git-aware PowerShell prompt inspired by fancy-git.
# License: GPL-2.0 (see LICENSE in this directory).
# Importing this module enables the FancyGit prompt (without -Force, so an
# active Oh My Posh or Starship is only warned about). Disable-FancyGitPrompt
# restores the previous prompt. Settings, including AliasesEnabled, are read
# from config.json next to this module.

$script:FancyGitThemes         = @{}
$script:FancyGitStatusCache    = @{
    Path   = $null
    Time   = [datetime]::MinValue
    Status = $null
}
$script:FancyGitPreviousPrompt = $null
$script:FancyGitAliasBackup    = @{}
$script:FancyGitEnabledAliases = @()
$script:FancyGitGitPath        = $null
$script:FancyGitIsAdmin        = $null
$script:FancyGitHome           = $null
$script:FancyGitConfigPath     = [System.IO.Path]::Combine($PSScriptRoot, 'config.json')
$script:FancyGitSettingNames   = @(
    'Theme'
    'ShowUserHost'
    'ShowAdmin'
    'ShowExitCode'
    'PathStyle'
    'UseColor'
    'ShowGitStatus'
    'StatusCacheMilliseconds'
    'AliasesEnabled'
)

function Read-FancyGitConfig {
    if (-not [System.IO.File]::Exists($script:FancyGitConfigPath)) {
        return @{}
    }

    try {
        $raw = [System.IO.File]::ReadAllText($script:FancyGitConfigPath)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return @{}
        }
        # Avoid loading the JSON cmdlet for the fresh-install/empty config.
        if ($raw.Trim() -eq '{}') {
            return @{}
        }
        $data = $raw | ConvertFrom-Json
        if ($null -eq $data) {
            return @{}
        }
    }
    catch {
        Write-Warning "Failed to read FancyGit config '$($script:FancyGitConfigPath)': $($_.Exception.Message)"
        return @{}
    }

    $config = @{}
    foreach ($property in $data.PSObject.Properties) {
        $config[$property.Name] = $property.Value
    }
    return $config
}

function Save-FancyGitConfig {
    $existing = Read-FancyGitConfig
    $config = [ordered]@{}
    foreach ($name in $script:FancyGitSettingNames) {
        $config[$name] = $global:FancyGitSettings.$name
    }
    foreach ($key in $existing.Keys) {
        if (-not $config.Contains($key)) {
            $config[$key] = $existing[$key]
        }
    }

    $config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:FancyGitConfigPath -Encoding UTF8 -ErrorAction Stop
}

$global:FancyGitSettings = [pscustomobject]@{
    Theme                   = 'classic'
    ShowUserHost            = $true
    ShowAdmin               = $true
    ShowExitCode            = $true
    PathStyle               = 'Short'
    UseColor                = $false
    ShowGitStatus           = $true
    StatusCacheMilliseconds = 0
    AliasesEnabled          = $false
}

# ------------------------------------------------------------
# Theme loading
# ------------------------------------------------------------
$asciiFallback = @{
    Clean      = '+'
    Dirty      = '*'
    Staged     = 'S'
    Unstaged   = 'U'
    Untracked  = '?'
    Conflicted  = '!'
    Ahead      = '^'
    Behind     = 'v'
}

function ConvertTo-FancyGitThemeTable {
    param([hashtable]$Data)

    # Merge the theme over the ascii defaults now so the prompt path only does
    # a single hashtable lookup per key. Falsy values fall back, matching the
    # original Get-FancyGitThemeValue behavior.
    $effective = @{}
    foreach ($key in $asciiFallback.Keys) {
        $effective[$key] = [string]$asciiFallback[$key]
    }
    if ($Data) {
        foreach ($key in $Data.Keys) {
            if ($Data[$key]) {
                $effective[$key] = [string]$Data[$key]
            }
        }
    }
    return $effective
}

function ConvertFrom-FancyGitDataValue {
    param($Ast)

    # Theme files are simple .psd1 data. Reading their AST constants directly
    # avoids Import-PowerShellDataFile, which loads the Utility module and costs
    # ~100+ ms on a cold PowerShell 5.1 session. Unsupported constructs fall
    # back to Import-PowerShellDataFile in the loader below.
    while ($true) {
        if ($Ast -is [System.Management.Automation.Language.PipelineAst]) {
            if ($Ast.PipelineElements.Count -ne 1) {
                throw "Unsupported theme value '$($Ast.Extent.Text)'."
            }
            $Ast = $Ast.PipelineElements[0]
            continue
        }
        if ($Ast -is [System.Management.Automation.Language.CommandExpressionAst]) {
            $Ast = $Ast.Expression
            continue
        }
        if ($Ast -is [System.Management.Automation.Language.ParenExpressionAst]) {
            $Ast = $Ast.Pipeline
            continue
        }
        break
    }

    if ($Ast -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
        return $Ast.Value
    }
    if ($Ast -is [System.Management.Automation.Language.ConstantExpressionAst]) {
        return $Ast.Value
    }
    if ($Ast -is [System.Management.Automation.Language.VariableExpressionAst]) {
        switch ($Ast.VariablePath.UserPath) {
            'true'  { return $true }
            'false' { return $false }
            'null'  { return $null }
        }
    }

    throw "Unsupported theme value '$($Ast.Extent.Text)'."
}

function Read-FancyGitThemeDataFile {
    param([string]$Path)

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        throw "Parse error: $($errors[0].Message)"
    }
    if ($ast.EndBlock.Statements.Count -ne 1) {
        throw 'Theme file must contain a single hashtable.'
    }

    $node = $ast.EndBlock.Statements[0]
    while ($node -is [System.Management.Automation.Language.PipelineAst]) {
        if ($node.PipelineElements.Count -ne 1) {
            throw 'Theme file must contain a single hashtable.'
        }
        $node = $node.PipelineElements[0]
    }
    if ($node -is [System.Management.Automation.Language.CommandExpressionAst]) {
        $node = $node.Expression
    }
    if ($node -isnot [System.Management.Automation.Language.HashtableAst]) {
        throw 'Theme file must contain a single hashtable.'
    }

    $result = @{}
    foreach ($pair in $node.KeyValuePairs) {
        $key = ConvertFrom-FancyGitDataValue -Ast $pair.Item1
        if ($key -isnot [string]) {
            throw 'Theme keys must be strings.'
        }
        $result[$key] = ConvertFrom-FancyGitDataValue -Ast $pair.Item2
    }
    return $result
}

$script:FancyGitThemes['ascii'] = ConvertTo-FancyGitThemeTable -Data $asciiFallback

$themeRoot = [System.IO.Path]::Combine($PSScriptRoot, 'themes')
if ([System.IO.Directory]::Exists($themeRoot)) {
    foreach ($file in [System.IO.Directory]::GetFiles($themeRoot, '*.psd1')) {
        try {
            $name = [System.IO.Path]::GetFileNameWithoutExtension($file)
            try {
                $data = Read-FancyGitThemeDataFile -Path $file
            }
            catch {
                $data = Import-PowerShellDataFile -LiteralPath $file
            }
            $script:FancyGitThemes[$name] = ConvertTo-FancyGitThemeTable -Data $data
        }
        catch {
            $fileName = [System.IO.Path]::GetFileName($file)
            Write-Warning "Failed to load theme '$fileName': $($_.Exception.Message)"
        }
    }
}

# ------------------------------------------------------------
# Saved settings (config.json next to this module) overlay the defaults.
# ------------------------------------------------------------
$savedConfig = Read-FancyGitConfig
foreach ($name in $script:FancyGitSettingNames) {
    if (-not $savedConfig.ContainsKey($name)) { continue }

    $value = $savedConfig[$name]
    try {
        switch ($name) {
            'Theme' {
                $value = [string]$value
                if ($script:FancyGitThemes.ContainsKey($value)) {
                    $global:FancyGitSettings.Theme = $value
                } else {
                    Write-Warning "FancyGit theme '$value' from config is not available; keeping '$($global:FancyGitSettings.Theme)'."
                }
            }
            'PathStyle' {
                if ([string]$value -notin @('Full', 'Short')) {
                    throw "PathStyle must be 'Full' or 'Short'."
                }
                $global:FancyGitSettings.PathStyle = [string]$value
            }
            'StatusCacheMilliseconds' {
                $value = [int]$value
                if ($value -lt 0) {
                    throw 'StatusCacheMilliseconds must be greater than or equal to zero.'
                }
                $global:FancyGitSettings.StatusCacheMilliseconds = $value
            }
            default {
                if ($value -is [string]) {
                    $value = $value -ieq 'true' -or $value -eq '1'
                }
                $global:FancyGitSettings.$name = [bool]$value
            }
        }
    }
    catch {
        Write-Warning "Ignoring invalid FancyGit setting '$name' in config: $($_.Exception.Message)"
    }
}

function Get-FancyGitThemeValue {
    param(
        [Parameter(Mandatory)]
        [string]$ThemeName,

        [Parameter(Mandatory)]
        [string]$Key
    )

    $theme = $script:FancyGitThemes[$ThemeName]
    if ($theme) {
        return [string]$theme[$Key]
    }

    return [string]$script:FancyGitThemes['ascii'][$Key]
}

function Add-FancyGitColor {
    param(
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Text,

        [AllowEmptyString()]
        [AllowNull()]
        [string]$Sgr
    )

    if (-not $Text -or -not $Sgr) {
        return $Text
    }

    $esc = [char]27
    return "$esc[${Sgr}m$Text$esc[0m"
}

function Find-FancyGitExecutable {
    param(
        [Parameter(Mandatory)]
        [string]$Name
    )

    # Get-Command scans aliases/functions/modules and is very slow on Windows
    # PowerShell 5.1 (40-90 ms for a missing command). PATH lookup is enough
    # for the external tools the prompt cares about.
    $path = $env:PATH
    if ([string]::IsNullOrEmpty($path)) {
        return $null
    }

    $extensions = @('')
    if ([System.IO.Path]::DirectorySeparatorChar -eq '\') {
        # Checking every PATHEXT extension (12 on a default Windows install)
        # would multiply the file probes on every PATH entry. These cover the
        # executables/launchers the prompt needs.
        $extensions = @('.exe', '.cmd', '.bat', '.com')
    }

    $separator = [System.IO.Path]::PathSeparator
    foreach ($dir in $path.Split($separator)) {
        if ([string]::IsNullOrWhiteSpace($dir)) { continue }
        $dir = $dir.Trim().Trim('"')
        if (-not $dir) { continue }

        foreach ($ext in $extensions) {
            $candidate = [System.IO.Path]::Combine($dir, $Name + $ext)
            if ([System.IO.File]::Exists($candidate)) {
                return $candidate
            }
        }
    }

    return $null
}

# ------------------------------------------------------------
# Git status parser
# ------------------------------------------------------------
function ConvertFrom-FancyGitPorcelain {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$Lines
    )

    $status = [pscustomobject]@{
        InRepo     = $false
        Branch     = ''
        Detached   = $false
        ShortSha   = ''
        Ahead      = 0
        Behind     = 0
        Staged     = 0
        Unstaged   = 0
        Untracked  = 0
        Conflicted = 0
        IsClean    = $true
    }

    if ($null -eq $Lines -or $Lines.Count -eq 0) {
        return $status
    }

    $status.InRepo = $true
    $conflictCodes = @('DD', 'AU', 'UD', 'UA', 'DU', 'AA', 'UU')

    foreach ($line in $Lines) {
        if (-not $line) { continue }

        if ($line.Length -ge 3 -and $line[0] -eq '#' -and $line[1] -eq '#' -and $line[2] -eq ' ') {
            $info = $line.Substring(3)

            if ($info -match '\[ahead (\d+)') { $status.Ahead  = [int]$Matches[1] }
            if ($info -match 'behind (\d+)')  { $status.Behind = [int]$Matches[1] }

            $head = $info -replace '\s*\[.*\]\s*$', ''
            $head = $head -replace '\.\.\..*$', ''
            if ($head -match '^HEAD\s*\(') {
                $status.Detached = $true
            }
            elseif ($head -match '\s') {
                # Unborn-branch messages ("No commits yet on main") end with
                # the branch name; branch names cannot contain whitespace.
                $status.Branch = ($head -split '\s+')[-1]
            }
            else {
                $status.Branch = $head.Trim()
            }
            continue
        }

        if ($line.Length -lt 2) { continue }

        $index = $line[0]
        $work  = $line[1]

        if ($index -eq '?' -and $work -eq '?') {
            $status.Untracked++
            continue
        }

        if ($conflictCodes -contains $line.Substring(0, 2)) {
            $status.Conflicted++
            continue
        }

        if ($index -ne ' ' -and $index -ne '?') { $status.Staged++ }
        if ($work -ne ' ' -and $work -ne '?')   { $status.Unstaged++ }
    }

    $status.IsClean = (
        $status.Staged -eq 0 -and
        $status.Unstaged -eq 0 -and
        $status.Untracked -eq 0 -and
        $status.Conflicted -eq 0
    )

    return $status
}

# ------------------------------------------------------------
# Git status gathering
# ------------------------------------------------------------
function Get-FancyGitStatus {
    [CmdletBinding(DefaultParameterSetName = 'Status')]
    <#
    .SYNOPSIS
    Gets the parsed Git status for a path.

    .DESCRIPTION
    Runs git status for the given path and returns an object with the branch,
    ahead/behind counts and staged, unstaged, untracked and conflicted counts.
    Returns an object with InRepo = $false when git is not on PATH or the path
    is not inside a repository. Results can be cached briefly; see the
    StatusCacheMilliseconds option.

    .PARAMETER Path
    Path to inspect. Defaults to the current location.

    .PARAMETER NoCache
    Bypasses the status cache.

    .PARAMETER Help
    Displays this command's summary and parameter descriptions.
    #>
    param(
        [Parameter(ParameterSetName = 'Status')]
        [string]$Path = (Get-Location).Path,

        [Parameter(ParameterSetName = 'Status')]
        [switch]$NoCache,

        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($Help) {
        Get-Help -Name Get-FancyGitStatus -Full
        return
    }

    $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction SilentlyContinue).Path
    if (-not $resolved) { $resolved = $Path }

    $now = [datetime]::UtcNow
    $cache = $script:FancyGitStatusCache
    $cacheMs = $global:FancyGitSettings.StatusCacheMilliseconds

    $cacheEnabled = (
        -not $NoCache -and
        $cacheMs -gt 0 -and
        $cache.Path -eq $resolved -and
        $null -ne $cache.Status -and
        ($now - $cache.Time).TotalMilliseconds -lt $cacheMs
    )

    if ($cacheEnabled) {
        return $cache.Status
    }

    $defaultStatus = [pscustomobject]@{
        InRepo     = $false
        Branch     = ''
        Detached   = $false
        ShortSha   = ''
        Ahead      = 0
        Behind     = 0
        Staged     = 0
        Unstaged   = 0
        Untracked  = 0
        Conflicted = 0
        IsClean    = $true
    }

    $git = $script:FancyGitGitPath
    if (-not $git -or -not [System.IO.File]::Exists($git)) {
        $git = Find-FancyGitExecutable -Name 'git'
        $script:FancyGitGitPath = $git
    }
    if (-not $git) {
        Write-Verbose 'git was not found in PATH.'
        $cache.Path   = $resolved
        $cache.Time   = $now
        $cache.Status = $defaultStatus
        return $defaultStatus
    }

    # `git status --branch` already reports the branch, so a single git process
    # is enough for the common case (and its exit code tells us if we are in a
    # work tree at all). rev-parse is only needed for a detached HEAD.
    $output = & $git -C $resolved status --porcelain=v1 --branch --untracked-files=normal 2>$null
    # Use the global variable: Get-FancyGitPromptString's -LastExitCode
    # parameter shadows $LASTEXITCODE in its callees via dynamic scoping.
    $statusExitCode = $global:LASTEXITCODE

    if ($statusExitCode -ne 0) {
        Write-Verbose "git status failed for '$resolved' with exit code $statusExitCode."
        $cache.Path   = $resolved
        $cache.Time   = $now
        $cache.Status = $defaultStatus
        return $defaultStatus
    }

    $status = ConvertFrom-FancyGitPorcelain -Lines $output

    if ($status.Detached) {
        $shortSha = & $git -C $resolved rev-parse --short HEAD 2>$null
        if ($global:LASTEXITCODE -eq 0 -and $shortSha) {
            $sha = ([string]$shortSha).Trim()
            $status.ShortSha = $sha
            $status.Branch   = "detached@$sha"
        }
    }

    $cache.Path   = $resolved
    $cache.Time   = $now
    $cache.Status = $status

    return $status
}

# ------------------------------------------------------------
# Prompt formatting
# ------------------------------------------------------------
function Format-FancyGitPrompt {
    [CmdletBinding(DefaultParameterSetName = 'Format')]
    <#
    .SYNOPSIS
    Formats only the Git fragment of the prompt.

    .DESCRIPTION
    Renders the branch, clean/dirty marker and change/ahead/behind counts for a
    status object, using the active theme or a given one. Returns $null when the
    status is not inside a repository.

    .PARAMETER Status
    Status object returned by Get-FancyGitStatus.

    .PARAMETER Theme
    Theme name. Defaults to the active theme.

    .PARAMETER Help
    Displays this command's summary and parameter descriptions.
    #>
    param(
        [Parameter(Mandatory, ParameterSetName = 'Format')]
        $Status,

        [Parameter(ParameterSetName = 'Format')]
        [string]$Theme = $global:FancyGitSettings.Theme,

        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($Help) {
        Get-Help -Name Format-FancyGitPrompt -Full
        return
    }

    if (-not $Status -or -not $Status.InRepo) {
        return $null
    }

    $esc = [char]27
    $themeTable = $script:FancyGitThemes[$Theme]
    if (-not $themeTable) {
        $themeTable = $script:FancyGitThemes['ascii']
    }

    $clean = $themeTable['Clean']
    $dirty = $themeTable['Dirty']
    $staged    = $themeTable['Staged']
    $unstaged  = $themeTable['Unstaged']
    $untracked = $themeTable['Untracked']
    $conflicted = $themeTable['Conflicted']
    $ahead     = $themeTable['Ahead']
    $behind    = $themeTable['Behind']

    $colorBranch = $themeTable['ColorBranch']
    $colorClean  = $themeTable['ColorClean']
    $colorDirty  = $themeTable['ColorDirty']
    $colorStatus = $themeTable['ColorStatus']

    # A theme that defines Color* keys is intrinsically colored; the global
    # UseColor switch only drives the legacy palette for themes without them.
    $themeHasColors = [bool]($colorBranch -or $colorClean -or $colorDirty -or $colorStatus)

    $marker = if ($Status.IsClean) { $clean } else { $dirty }
    $branch = $Status.Branch

    if ($themeHasColors) {
        $branch = Add-FancyGitColor -Text $branch -Sgr $colorBranch
        $markerColor = if ($Status.IsClean) { $colorClean } else { $colorDirty }
        $marker = Add-FancyGitColor -Text $marker -Sgr $markerColor
    }
    elseif ($global:FancyGitSettings.UseColor) {
        $branch = "$esc[36m$branch$esc[0m"
        $marker = if ($Status.IsClean) {
            "$esc[32m$marker$esc[0m"
        }
        else {
            "$esc[33m$marker$esc[0m"
        }
    }

    $parts = @("$branch $marker")

    if ($Status.Staged -gt 0)     { $parts += Add-FancyGitColor -Text "$staged$($Status.Staged)" -Sgr $colorStatus }
    if ($Status.Unstaged -gt 0)   { $parts += Add-FancyGitColor -Text "$unstaged$($Status.Unstaged)" -Sgr $colorStatus }
    if ($Status.Untracked -gt 0)  { $parts += Add-FancyGitColor -Text "$untracked$($Status.Untracked)" -Sgr $colorStatus }
    if ($Status.Conflicted -gt 0) { $parts += Add-FancyGitColor -Text "$conflicted$($Status.Conflicted)" -Sgr $colorStatus }
    if ($Status.Ahead -gt 0)      { $parts += Add-FancyGitColor -Text "$ahead$($Status.Ahead)" -Sgr $colorStatus }
    if ($Status.Behind -gt 0)     { $parts += Add-FancyGitColor -Text "$behind$($Status.Behind)" -Sgr $colorStatus }

    return $parts -join ' '
}

function Resolve-FancyGitShortPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $full = $Path
    try {
        $full = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
    }
    catch {
        $full = $Path
    }

    $home_ = $script:FancyGitHome
    if (-not $home_) {
        try {
            $home_ = (Resolve-Path -LiteralPath $HOME -ErrorAction Stop).Path
        }
        catch {
            $home_ = $HOME
        }
        $script:FancyGitHome = $home_
    }

    if ($full -eq $home_) {
        return '~'
    }

    if ($full.StartsWith($home_ + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        return '~' + $full.Substring($home_.Length)
    }

    $trimmed = $full.TrimEnd('\')
    $parts = $trimmed.Split('\', [System.StringSplitOptions]::RemoveEmptyEntries)

    if ($parts.Count -gt 3) {
        return '...\' + $parts[$parts.Count - 2] + '\' + $parts[$parts.Count - 1]
    }

    return $full
}

function Get-FancyGitPromptString {
    [CmdletBinding(DefaultParameterSetName = 'Prompt')]
    <#
    .SYNOPSIS
    Builds the full FancyGit prompt string for a path.

    .DESCRIPTION
    Composes user@host, the admin badge, the path, the Git fragment and the
    last-exit marker according to $global:FancyGitSettings and the active theme.
    This is the function the global Prompt calls once the module is imported.

    .PARAMETER LastSuccess
    Whether the previous command succeeded ($?). Defaults to $true.

    .PARAMETER LastExitCode
    Exit code of the previous command. Defaults to 0.

    .PARAMETER Path
    Path to render. Defaults to the current location.

    .PARAMETER Help
    Displays this command's summary and parameter descriptions.
    #>
    param(
        [Parameter(ParameterSetName = 'Prompt')]
        [bool]$LastSuccess = $true,

        [Parameter(ParameterSetName = 'Prompt')]
        [int]$LastExitCode = 0,

        [Parameter(ParameterSetName = 'Prompt')]
        [string]$Path = (Get-Location).Path,

        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($Help) {
        Get-Help -Name Get-FancyGitPromptString -Full
        return
    }

    $settings = $global:FancyGitSettings
    $theme    = $settings.Theme
    $result = ''

    $themeTable = $script:FancyGitThemes[$theme]
    if (-not $themeTable) {
        $themeTable = $script:FancyGitThemes['ascii']
    }

    $colorUserHost = $themeTable['ColorUserHost']
    $colorAdmin    = $themeTable['ColorAdmin']
    $colorPath     = $themeTable['ColorPath']
    $colorError    = $themeTable['ColorError']
    $colorPrompt   = $themeTable['ColorPrompt']
    $layout        = $themeTable['Layout']
    $promptChar    = $themeTable['PromptChar']
    if (-not $promptChar) { $promptChar = '>' }

    if ($settings.ShowUserHost) {
        $result += (Add-FancyGitColor -Text "$env:USERNAME@$env:COMPUTERNAME" -Sgr $colorUserHost) + ' '
    }

    if ($settings.ShowAdmin) {
        if ($null -eq $script:FancyGitIsAdmin) {
            try {
                $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
                $principal = New-Object Security.Principal.WindowsPrincipal($identity)
                $script:FancyGitIsAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
            }
            catch {
                # Non-Windows hosts may not expose WindowsPrincipal. Admin badge is skipped.
                $script:FancyGitIsAdmin = $false
            }
        }

        if ($script:FancyGitIsAdmin) {
            $result += (Add-FancyGitColor -Text '[admin]' -Sgr $colorAdmin) + ' '
        }
    }

    $displayPath = $Path
    if ($settings.PathStyle -eq 'Short') {
        $displayPath = Resolve-FancyGitShortPath -Path $Path
    }
    elseif ($settings.PathStyle -eq 'Full') {
        try {
            $displayPath = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
        }
        catch {
            $displayPath = $Path
        }
    }

    $result += Add-FancyGitColor -Text $displayPath -Sgr $colorPath

    if ($settings.ShowGitStatus) {
        $status = Get-FancyGitStatus -Path $Path
        if ($status.InRepo) {
            $gitFragment = Format-FancyGitPrompt -Status $status -Theme $settings.Theme
            if ($gitFragment) {
                $result += " $gitFragment"
            }
        }
    }

    if ($settings.ShowExitCode -and -not $LastSuccess) {
        if ($LastExitCode -ne 0) {
            $exitMarker = "!$LastExitCode"
        }
        else {
            $exitMarker = '!'
        }

        $result += ' ' + (Add-FancyGitColor -Text $exitMarker -Sgr $colorError)
    }

    $tail = (Add-FancyGitColor -Text $promptChar -Sgr $colorPrompt) + ' '

    if ($layout -eq 'Double') {
        return $result + "`n" + $tail
    }

    return $result + $tail
}

# ------------------------------------------------------------
# Configuration
# ------------------------------------------------------------
function Set-FancyGitTheme {
    [CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = 'Set')]
    <#
    .SYNOPSIS
    Selects the active prompt theme.

    .DESCRIPTION
    Sets $global:FancyGitSettings.Theme and saves it to config.json next to this
    module, so the theme is restored in new sessions. Themes are .psd1 files in
    the module's themes folder; run fancygit themes to list the available names.

    .PARAMETER Name
    Theme name, such as classic, ascii, minimal or darcula.

    .PARAMETER Help
    Displays this command's summary and parameter descriptions.
    #>
    param(
        [Parameter(Mandatory, ParameterSetName = 'Set')]
        [string]$Name,

        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($Help) {
        Get-Help -Name Set-FancyGitTheme -Full
        return
    }

    if (-not $script:FancyGitThemes.ContainsKey($Name)) {
        $valid = $script:FancyGitThemes.Keys -join ', '
        throw "Theme '$Name' is not available. Valid themes: $valid"
    }

    if ($PSCmdlet.ShouldProcess($script:FancyGitConfigPath, "Set FancyGit theme to '$Name'")) {
        $global:FancyGitSettings.Theme = $Name
        Save-FancyGitConfig
        Write-Verbose "FancyGit theme set to '$Name'."
    }
}

function Set-FancyGitOption {
    [CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = 'Set')]
    <#
    .SYNOPSIS
    Changes a FancyGit option.

    .DESCRIPTION
    Sets one option on $global:FancyGitSettings and saves it to config.json next
    to this module, so the change is restored in new sessions: Theme,
    ShowUserHost, ShowAdmin, ShowExitCode, PathStyle ('Full' or 'Short'),
    UseColor, ShowGitStatus or StatusCacheMilliseconds.

    .PARAMETER Name
    Option name.

    .PARAMETER Value
    New value for the option.

    .PARAMETER Help
    Displays this command's summary and parameter descriptions.
    #>
    param(
        [Parameter(Mandatory, ParameterSetName = 'Set')]
        [ValidateSet(
            'Theme',
            'ShowUserHost',
            'ShowAdmin',
            'ShowExitCode',
            'PathStyle',
            'UseColor',
            'ShowGitStatus',
            'StatusCacheMilliseconds'
        )]
        [string]$Name,

        [Parameter(Mandatory, ParameterSetName = 'Set')]
        [object]$Value,

        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($Help) {
        Get-Help -Name Set-FancyGitOption -Full
        return
    }

    if ($Name -eq 'PathStyle' -and $Value -notin @('Full', 'Short')) {
        throw "PathStyle must be 'Full' or 'Short'."
    }

    if ($Name -eq 'StatusCacheMilliseconds') {
        $Value = [int]$Value
        if ($Value -lt 0) {
            throw 'StatusCacheMilliseconds must be greater than or equal to zero.'
        }
    }

    if ($Name -in @('ShowUserHost', 'ShowAdmin', 'ShowExitCode', 'UseColor', 'ShowGitStatus') -and
        $Value -is [string]) {
        $Value = $Value -ieq 'true' -or $Value -eq '1'
    }

    if ($PSCmdlet.ShouldProcess($script:FancyGitConfigPath, "Set FancyGit option '$Name' to '$Value'")) {
        $global:FancyGitSettings.$Name = $Value
        Save-FancyGitConfig
    }
}

# ------------------------------------------------------------
# Prompt management
# ------------------------------------------------------------
function Enable-FancyGitPrompt {
    [CmdletBinding(DefaultParameterSetName = 'Enable')]
    <#
    .SYNOPSIS
    Replaces the global prompt with the FancyGit prompt.

    .DESCRIPTION
    Backs up the current prompt and installs a global Prompt function that calls
    Get-FancyGitPromptString while preserving $LASTEXITCODE. Refuses to replace
    the prompt when Oh My Posh or Starship is detected, unless -Force is used.
    The module calls this automatically when imported.

    .PARAMETER Force
    Replaces the prompt even when another prompt manager is active.

    .PARAMETER Help
    Displays this command's summary and parameter descriptions.
    #>
    param(
        [Parameter(ParameterSetName = 'Enable')]
        [switch]$Force,

        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($Help) {
        Get-Help -Name Enable-FancyGitPrompt -Full
        return
    }

    $promptManagers = @()

    if ($env:POSH_SHELL_VERSION) {
        $promptManagers += 'Oh My Posh'
    }
    elseif (Find-FancyGitExecutable -Name 'oh-my-posh') {
        $promptManagers += 'Oh My Posh'
    }

    if (Find-FancyGitExecutable -Name 'starship') {
        $promptManagers += 'Starship'
    }

    if ($promptManagers.Count -gt 0 -and -not $Force) {
        Write-Warning "Another prompt manager is active: $($promptManagers -join ', '). Use -Force to replace the current Prompt function anyway."
        return $false
    }

    # Direct function lookup avoids Get-Command, which is slow during module
    # import (and cannot see the global Prompt mid-reimport anyway).
    $current = $function:Prompt

    if ($current) {
        $script:FancyGitPreviousPrompt = $current
    }
    else {
        $script:FancyGitPreviousPrompt = {
            "PS $($executionContext.SessionState.Path.CurrentLocation)$('>' * ($nestedPromptLevel + 1)) "
        }
    }

    function global:Prompt {
        $lastSuccess  = $?
        $lastExitCode = $LASTEXITCODE

        try {
            $prompt = FancyGit-Pwsh\Get-FancyGitPromptString -LastSuccess $lastSuccess -LastExitCode $lastExitCode
        }
        finally {
            $global:LASTEXITCODE = $lastExitCode
        }

        return $prompt
    }

    return $true
}

function Disable-FancyGitPrompt {
    [CmdletBinding(DefaultParameterSetName = 'Disable')]
    <#
    .SYNOPSIS
    Restores the prompt backed up by Enable-FancyGitPrompt.

    .DESCRIPTION
    Puts back the prompt that was active before Enable-FancyGitPrompt ran and
    clears the backup. Does nothing when the FancyGit prompt is not active.

    .PARAMETER Help
    Displays this command's summary and parameter descriptions.
    #>
    param(
        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($Help) {
        Get-Help -Name Disable-FancyGitPrompt -Full
        return
    }

    if (-not $script:FancyGitPreviousPrompt) {
        Write-Verbose 'FancyGit prompt is not active.'
        return
    }

    Set-Item -Path Function:\global:Prompt -Value $script:FancyGitPreviousPrompt -Force
    $script:FancyGitPreviousPrompt = $null
}

# ------------------------------------------------------------
# Git aliases (ported from https://github.com/diogocavilha/fancy-git)
# ------------------------------------------------------------
function Get-FancyGitCurrentBranch {
    $branch = git symbolic-ref --quiet --short HEAD 2>$null
    if ($LASTEXITCODE -eq 0 -and $branch) {
        return $branch.Trim()
    }

    return $null
}

function ConvertTo-FancyGitStashRef {
    param([string]$Id)

    if ($Id -match '^stash@') {
        return $Id
    }

    return "stash@{$Id}"
}

# Single source of truth for the alias set: name -> body. Enable- and
# Disable-FancyGitAliases both iterate this map. Each body runs as a global
# function, so extra arguments arrive in $args and are passed through to git.
$script:FancyGitAliasMap = [ordered]@{
    gs = {
        git status @args
    }

    ga = {
        git add @args
        if ($LASTEXITCODE -eq 0) { git status }
    }

    gap = {
        git add -p @args
    }

    gaa = {
        git add --all @args
        if ($LASTEXITCODE -eq 0) { git status }
    }

    gd = {
        if ($args.Count -eq 0) {
            git diff
            return
        }

        $file = [string]$args[0]
        git diff @args

        $answer = Read-Host "`n Add this file to commit? [y/N]"
        if ($answer -eq 'y') {
            git add -- $file
            git status
            return
        }

        $answer = Read-Host ' Rollback this file changes? [y/N]'
        if ($answer -eq 'y') {
            git checkout -- $file
        }

        git status
    }

    gcm = {
        git commit -v @args
    }

    gcmm = {
        git commit -m @args
    }

    gpl = {
        git pull @args
    }

    gps = {
        git push @args
    }

    gplo = {
        git pull origin @args
    }

    gpso = {
        git push origin @args
    }

    gplob = {
        $branch = Get-FancyGitCurrentBranch
        if (-not $branch) { Write-Warning 'FancyGit: not on a branch.'; return }
        git pull origin $branch @args
    }

    gpsob = {
        $branch = Get-FancyGitCurrentBranch
        if (-not $branch) { Write-Warning 'FancyGit: not on a branch.'; return }
        git push origin $branch @args
    }

    gck = {
        git checkout -- @args
        if ($LASTEXITCODE -eq 0) { git status }
    }

    gckb = {
        git checkout @args
    }

    gckbt = {
        git checkout --track "origin/$($args[0])"
    }

    gcb = {
        git checkout -b @args
    }

    ggdb = {
        git branch -D @args
    }

    gdbr = {
        git push origin --delete @args
    }

    grb = {
        git branch -m @args
    }

    grba = {
        if ($args.Count -eq 0) { Write-Warning 'Usage: grba <new-branch-name>'; return }

        $old = Get-FancyGitCurrentBranch
        if (-not $old) { Write-Warning 'FancyGit: not on a branch.'; return }

        $new = [string]$args[0]
        git branch -m $new
        if ($LASTEXITCODE -ne 0) { return }
        git push origin ":$old"
        if ($LASTEXITCODE -ne 0) { return }
        git push origin $new
    }

    gl = {
        git log @args
    }

    glp = {
        git log --date=short '--pretty=format:%C(bold yellow)%h%C(reset) %C(white)%ad %C(bold blue)(%ar)%C(reset) %C(bold green)%an %C(reset)%C(cyan)%s%C(reset)' @args
    }

    gdof = {
        Get-ChildItem -Path . -Recurse -Force -Filter '*.orig' | Remove-Item -Force -Recurse
    }

    gfi = {
        git update-index --assume-unchanged @args
    }

    gurl = {
        ''
        git remote -v
        ''
    }

    guser = {
        ''
        " User:  $(git config user.name)"
        " Email: $(git config user.email)"
        ''
    }

    gst = {
        git stash @args
    }

    gstl = {
        git stash list --color=always '--format=%gd: %C(bold) %>(14)%Cgreen%cr %C(red)%gs' @args
    }

    gstm = {
        git stash save @args
    }

    gstw = {
        if ($args.Count -eq 0) { git stash show; return }
        git stash show (ConvertTo-FancyGitStashRef $args[0])
    }

    gsta = {
        if ($args.Count -eq 0) { git stash apply; return }
        git stash apply (ConvertTo-FancyGitStashRef $args[0])
    }

    gstd = {
        if ($args.Count -eq 0) { git stash drop; return }
        git stash drop (ConvertTo-FancyGitStashRef $args[0])
    }

    gg = {
        if ($args.Count -eq 0) { Write-Warning 'Usage: gg <message>'; return }

        $branch = Get-FancyGitCurrentBranch
        if (-not $branch) { Write-Warning 'FancyGit: not on a branch.'; return }

        git add --all
        if ($LASTEXITCODE -ne 0) { return }
        git commit -m ($args -join ' ')
        if ($LASTEXITCODE -ne 0) { return }
        git push origin $branch
    }

    gu = {
        git reset HEAD @args
    }
}

function Enable-FancyGitAliases {
    [CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = 'Enable')]
    <#
    .SYNOPSIS
    Installs the fancy-git aliases as global functions.

    .DESCRIPTION
    Backs up existing aliases and functions with the same names, then creates a
    global function per alias of the set ported from fancy-git (gs, ga, gaa,
    gcm, gpl, gps, gg, and more). Built-in ReadOnly aliases (gcm, gps, gl, gu)
    cannot be replaced from module scope and are skipped with a warning.
    Saves AliasesEnabled to config.json next to this module, so the aliases are
    reinstalled automatically on every import until Disable-FancyGitAliases runs.

    .PARAMETER Help
    Displays this command's summary and parameter descriptions.
    #>
    param(
        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help,

        [Parameter(DontShow = $true)]
        [switch]$NoSave
    )

    if ($Help) {
        Get-Help -Name Enable-FancyGitAliases -Full
        return
    }

    if (-not $PSCmdlet.ShouldProcess('FancyGit aliases (gs, ga, gcm, gpl, ...)', 'Enable')) {
        return
    }

    # Re-enabling without disabling first restores a clean slate. The cleanup
    # must not touch the saved preference; it is updated below.
    if ($script:FancyGitEnabledAliases.Count -gt 0) {
        Disable-FancyGitAliases -NoSave
    }

    $backup = @{}
    $installed = @()

    foreach ($name in $script:FancyGitAliasMap.Keys) {
        # An alias and a function may coexist under the same name; handle both.
        $existingAlias    = Get-Alias $name -ErrorAction SilentlyContinue
        $existingFunction = Get-Command $name -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1

        if ($existingAlias) {
            Remove-Item -Path "Alias:\$name" -Force -ErrorAction SilentlyContinue

            if (Get-Alias $name -ErrorAction SilentlyContinue) {
                # Built-in aliases (gcm, gps, gl, gu, gcb) are ReadOnly+AllScope
                # and cannot be removed from module scope, and an alias always
                # shadows a same-named function, so skip the name entirely.
                $msg = "FancyGit: '$name' collides with the built-in alias '$name -> $($existingAlias.Definition)' and was skipped. " +
                    "To use the fancy-git '$name', remove the built-in alias from your global scope first " +
                    "(e.g. add 'Remove-Item Alias:\$name -Force' to `$PROFILE before enabling FancyGit aliases)."
                Write-Warning $msg
                continue
            }
        }

        if ($existingFunction) {
            Remove-Item -Path "Function:\$name" -Force -ErrorAction SilentlyContinue
        }

        if ($existingAlias -or $existingFunction) {
            $aliasDefinition = $null
            if ($existingAlias) { $aliasDefinition = $existingAlias.Definition }

            $functionDefinition = $null
            if ($existingFunction) { $functionDefinition = $existingFunction.ScriptBlock }

            $backup[$name] = [pscustomobject]@{
                Alias    = $aliasDefinition
                Function = $functionDefinition
            }
        }

        Set-Item -Path "Function:\global:$name" -Value $script:FancyGitAliasMap[$name]
        $installed += $name
    }

    $script:FancyGitAliasBackup    = $backup
    $script:FancyGitEnabledAliases = $installed

    $global:FancyGitSettings.AliasesEnabled = $true
    if (-not $NoSave) {
        Save-FancyGitConfig
    }

    return $true
}

function Disable-FancyGitAliases {
    [CmdletBinding(SupportsShouldProcess = $true, DefaultParameterSetName = 'Disable')]
    <#
    .SYNOPSIS
    Removes the FancyGit aliases and restores the backed-up originals.

    .DESCRIPTION
    Deletes the global functions created by Enable-FancyGitAliases and restores
    the aliases and functions that were backed up when they were enabled.
    Clears AliasesEnabled in config.json next to this module, so the aliases are
    no longer reinstalled on import.

    .PARAMETER Help
    Displays this command's summary and parameter descriptions.
    #>
    param(
        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help,

        [Parameter(DontShow = $true)]
        [switch]$NoSave
    )

    if ($Help) {
        Get-Help -Name Disable-FancyGitAliases -Full
        return
    }

    if (-not $PSCmdlet.ShouldProcess('FancyGit aliases', 'Disable')) {
        return
    }

    foreach ($name in $script:FancyGitEnabledAliases) {
        # NB: no 'global:' prefix here. The Function provider resolves
        # 'Function:\global:x' for Test-Path/Set-Item but silently ignores it
        # for Remove-Item; the plain name removes the global function.
        Remove-Item -Path "Function:\$name" -Force -ErrorAction SilentlyContinue
    }

    foreach ($entry in $script:FancyGitAliasBackup.GetEnumerator()) {
        $name = $entry.Key
        $original = $entry.Value

        if ($null -ne $original.Alias) {
            Set-Alias -Name $name -Value $original.Alias -Scope Global -Force -ErrorAction SilentlyContinue
        }

        if ($null -ne $original.Function) {
            Set-Item -Path "Function:\global:$name" -Value $original.Function -Force -ErrorAction SilentlyContinue
        }
    }

    $script:FancyGitAliasBackup    = @{}
    $script:FancyGitEnabledAliases = @()

    $global:FancyGitSettings.AliasesEnabled = $false
    if (-not $NoSave) {
        Save-FancyGitConfig
    }
}

# ------------------------------------------------------------
# PSReadLine integration
# ------------------------------------------------------------
function Enable-FancyGitPSReadLine {
    [CmdletBinding(DefaultParameterSetName = 'Enable')]
    <#
    .SYNOPSIS
    Applies the recommended PSReadLine configuration.

    .DESCRIPTION
    Sets Emacs edit mode, disables the bell and binds Up/Down arrows to history
    search. Warns and does nothing when PSReadLine is not installed.

    .PARAMETER Help
    Displays this command's summary and parameter descriptions.
    #>
    param(
        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($Help) {
        Get-Help -Name Enable-FancyGitPSReadLine -Full
        return
    }

    if (Get-Module PSReadLine -ListAvailable) {
        Import-Module PSReadLine -ErrorAction SilentlyContinue
    }
    else {
        Write-Warning 'PSReadLine is not available. Install it with: Install-Module PSReadLine -Scope CurrentUser'
        return
    }

    Set-PSReadLineOption -EditMode Emacs -BellStyle None -HistorySearchCursorMovesToEnd
    Set-PSReadLineKeyHandler -Key UpArrow   -Function HistorySearchBackward
    Set-PSReadLineKeyHandler -Key DownArrow -Function HistorySearchForward
}

# ------------------------------------------------------------
# Single entrypoint: fancygit
# ------------------------------------------------------------
function ConvertTo-FancyGitValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Value
    )

    if ($Value -eq 'true')  { return $true }
    if ($Value -eq 'false') { return $false }

    $number = 0
    if ([int]::TryParse($Value, [ref]$number)) { return $number }

    return $Value
}

function fancygit {
    [CmdletBinding(DefaultParameterSetName = 'Cli')]
    <#
    .SYNOPSIS
    Single git-style entrypoint for the FancyGit functions.

    .DESCRIPTION
    Dispatches subcommands to the module functions: help, status, prompt,
    format, themes, theme, option, enable and disable. Subcommands, targets,
    option names and theme names tab-complete.

    .PARAMETER Command
    Subcommand to run. Defaults to help.

    .PARAMETER Name
    First argument: a theme name, an option name, or an enable/disable target
    (prompt, aliases, psreadline, all).

    .PARAMETER Value
    Option value for the option subcommand; true/false/numbers auto-convert.

    .PARAMETER Theme
    Theme override for the format subcommand.

    .PARAMETER Path
    Path for the status, prompt and format subcommands.

    .PARAMETER NoCache
    Bypasses the status cache.

    .PARAMETER Force
    Forwarded to Enable-FancyGitPrompt.

    .PARAMETER Help
    Displays this command's summary and parameter descriptions.
    #>
    param(
        [Parameter(Position = 0, ParameterSetName = 'Cli')]
        [ValidateSet('help', 'status', 'prompt', 'format', 'themes', 'theme', 'option', 'enable', 'disable')]
        [string]$Command = 'help',

        [Parameter(Position = 1, ParameterSetName = 'Cli')]
        [string]$Name,

        [Parameter(Position = 2, ParameterSetName = 'Cli')]
        [string]$Value,

        [Parameter(ParameterSetName = 'Cli')]
        [string]$Theme,

        [Parameter(ParameterSetName = 'Cli')]
        [string]$Path,

        [Parameter(ParameterSetName = 'Cli')]
        [switch]$NoCache,

        [Parameter(ParameterSetName = 'Cli')]
        [switch]$Force,

        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($Help) {
        Get-Help -Name fancygit -Full
        return
    }

    switch ($Command) {
        'help' {
            return @'
FancyGit-Pwsh - single entrypoint for all FancyGit functions.

Usage: fancygit <command> [arguments]

Commands:
  help                          Show this help
  status [-Path p] [-NoCache]   Git status object for a path
  prompt [-Path p]              Full prompt string for a path
  format [-Path p] [-Theme t]   Just the Git fragment, optionally previewing a theme
  themes                        List available themes
  theme <name>                  Set the active theme
  option <name> <value>         Set an option (true/false/number/text)
  enable <target> [-Force]      Enable a feature: prompt, aliases, psreadline, all
  disable <target>              Disable a feature: prompt, aliases

Examples:
  fancygit theme darcula
  fancygit option UseColor true
  fancygit enable prompt -Force
'@
        }

        'status' {
            if ($Path) { return Get-FancyGitStatus -Path $Path -NoCache:$NoCache }
            return Get-FancyGitStatus -NoCache:$NoCache
        }

        'prompt' {
            if ($Path) { return Get-FancyGitPromptString -Path $Path }
            return Get-FancyGitPromptString
        }

        'format' {
            $status = if ($Path) { Get-FancyGitStatus -Path $Path } else { Get-FancyGitStatus }
            $themeName = $global:FancyGitSettings.Theme
            if ($Theme) { $themeName = $Theme }
            return Format-FancyGitPrompt -Status $status -Theme $themeName
        }

        'themes' {
            return $script:FancyGitThemes.Keys
        }

        'theme' {
            if (-not $Name) { throw 'Usage: fancygit theme <name>' }
            Set-FancyGitTheme -Name $Name
        }

        'option' {
            if (-not $Name) { throw 'Usage: fancygit option <name> <value>' }
            if (-not $PSBoundParameters.ContainsKey('Value')) { throw "Usage: fancygit option $Name <value>" }
            Set-FancyGitOption -Name $Name -Value (ConvertTo-FancyGitValue -Value $Value)
        }

        'enable' {
            switch ($Name) {
                'prompt'     { return Enable-FancyGitPrompt -Force:$Force }
                'aliases'    { return Enable-FancyGitAliases }
                'psreadline' { Enable-FancyGitPSReadLine; return }
                'all'        {
                    Enable-FancyGitPrompt -Force:$Force | Out-Null
                    Enable-FancyGitAliases | Out-Null
                    Enable-FancyGitPSReadLine
                    return
                }
                default { throw "Unknown target '$Name'. Valid targets: prompt, aliases, psreadline, all" }
            }
        }

        'disable' {
            switch ($Name) {
                'prompt'  { Disable-FancyGitPrompt; return }
                'aliases' { Disable-FancyGitAliases; return }
                default   { throw "Unknown target '$Name'. Valid targets: prompt, aliases" }
            }
        }
    }
}

Register-ArgumentCompleter -CommandName fancygit -ParameterName Name -ScriptBlock {
    param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)

    $candidates = @()
    if ($fakeBoundParameters.ContainsKey('Command')) {
        switch ($fakeBoundParameters['Command']) {
            'theme'   { $candidates = @($script:FancyGitThemes.Keys) }
            'option'  { $candidates = @('Theme', 'ShowUserHost', 'ShowAdmin', 'ShowExitCode', 'PathStyle', 'UseColor', 'ShowGitStatus', 'StatusCacheMilliseconds') }
            'enable'  { $candidates = @('prompt', 'aliases', 'psreadline', 'all') }
            'disable' { $candidates = @('prompt', 'aliases') }
        }
    }

    $candidates |
        Where-Object { $_ -like "$wordToComplete*" } |
        ForEach-Object {
            [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
        }
}

Register-ArgumentCompleter -CommandName fancygit -ParameterName Theme -ScriptBlock {
    param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)

    $script:FancyGitThemes.Keys |
        Where-Object { $_ -like "$wordToComplete*" } |
        ForEach-Object {
            [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
        }
}

# ------------------------------------------------------------
# Module load: activate the prompt.
# The root installer only adds an Import-Module line to the profile, so the
# prompt is enabled here on import. Enable-FancyGitPrompt runs without -Force:
# when Oh My Posh or Starship is active it warns and keeps the current prompt.
# Aliases enabled in a previous session (AliasesEnabled in config.json) are
# reinstalled as well.
# ------------------------------------------------------------
$null = Enable-FancyGitPrompt

if ($global:FancyGitSettings.AliasesEnabled) {
    $null = Enable-FancyGitAliases -NoSave
}

Export-ModuleMember -Function Get-FancyGitStatus
Export-ModuleMember -Function Get-FancyGitPromptString
Export-ModuleMember -Function Format-FancyGitPrompt
Export-ModuleMember -Function Set-FancyGitTheme
Export-ModuleMember -Function Set-FancyGitOption
Export-ModuleMember -Function Enable-FancyGitPrompt
Export-ModuleMember -Function Disable-FancyGitPrompt
Export-ModuleMember -Function Enable-FancyGitAliases
Export-ModuleMember -Function Disable-FancyGitAliases
Export-ModuleMember -Function Enable-FancyGitPSReadLine
Export-ModuleMember -Function fancygit
