# Shared functions only: dot-sourcing this file never changes persisted state.
$version = '1.3.0'

function Test-ValueIsTrue {
    <#
    .SYNOPSIS
    Parses a bootstrap Boolean (including legacy environment variable spellings).
    .PARAMETER Value
    Boolean, integer or string. Null/empty means false; ambiguous values are errors.
    .EXAMPLE
    Test-ValueIsTrue 'FALSE'
    .OUTPUTS
    System.Boolean
    #>
    [CmdletBinding()]
    param([AllowNull()]$Value)
    if ($null -eq $Value -or "$Value".Trim() -eq '') {
        return $false
    }
    switch ("$Value".Trim().ToUpperInvariant()) {
        { $_ -in @('Y', 'YES', 'TRUE', '1') } {
            return $true
        }
        { $_ -in @('N', 'NO', 'FALSE', '0') } {
            return $false
        }
        default {
            throw "Invalid Boolean value '$Value'. Use TRUE/FALSE, YES/NO, Y/N or 1/0."
        }
    }
}

function Set-EnvironmentVariable {
    <#
    .SYNOPSIS
    Sets a named environment variable in the User and current Process scopes.
    .PARAMETER Name
    Environment variable name.
    .PARAMETER Value
    Value to persist. An empty value removes the variable.
    .EXAMPLE
    Set-EnvironmentVariable -Name SYSTEM_LOGGING_LEVEL -Value VERBOSE
    .OUTPUTS
    None.
    .NOTES
    Never called merely by importing this library or running preflight.
    #>
    [CmdletBinding()]
    param([string]$Name, [string]$Value)
    [Environment]::SetEnvironmentVariable($Name, $Value, 'User')
    [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
}

function Get-LoggingVerbose {
    return $env:SYSTEM_LOGGING_LEVEL -eq 'VERBOSE'
}

# Legacy wrappers remain available to existing callers; status belongs on the UI stream.
function wi($Message) {
    Write-Host $Message
}

function wv($Message) {
    Write-Verbose $Message
}

function ww($Message) {
    Write-Warning $Message
}

function Write-HeadingBlock {
    <#
    .SYNOPSIS
    Writes an ASCII phase heading to the host, never the success/data stream.
    .PARAMETER Message
    Human-readable phase title.
    .EXAMPLE
    Write-HeadingBlock -Message 'System setup'
    .OUTPUTS
    None. Host information only.
    #>
    [CmdletBinding()]
    param([string]$Message)
    Write-Host "`n=== $Message ===" -ForegroundColor Cyan
}

function Write-StepResult {
    <#
    .SYNOPSIS
    Displays one concise, colored step outcome without changing result objects.
    .DESCRIPTION
    Final outcomes include an ordinal and elapsed time when supplied. Legacy
    intermediate messages are verbose-only. Multi-line diagnostics stay in JSON
    records and the verbose stream instead of overwhelming the default console.
    .PARAMETER StepName
    Human-readable action name.
    .PARAMETER Status
    Succeeded, Skipped, Failed or Blocked; other status text is verbose-only.
    .PARAMETER Message
    Short outcome explanation. Full text is retained by the executor.
    .PARAMETER StepNumber
    One-based ordinal within the phase.
    .PARAMETER TotalSteps
    Number of steps in the phase.
    .PARAMETER Elapsed
    Time spent on this step.
    .PARAMETER InitialStatus
    Compatibility switch for older callers.
    .PARAMETER FinalStatus
    Compatibility switch for older callers.
    .EXAMPLE
    Write-StepResult -StepName 'Install Scoop' -Status Skipped -Message 'Already installed'
    .OUTPUTS
    None. Host information only.
    #>
    [CmdletBinding()]
    param(
        [string]$StepName,
        [string]$Status,
        [string]$Message,
        [int]$StepNumber,
        [int]$TotalSteps,
        [timespan]$Elapsed = [timespan]::Zero,
        [switch]$InitialStatus,
        [switch]$FinalStatus
    )
    $colors = @{
        Succeeded = 'Green'
        Skipped   = 'DarkYellow'
        Failed    = 'Red'
        Blocked   = 'Yellow'
    }
    if (-not $colors.ContainsKey($Status)) {
        Write-Verbose "$StepName : $Status"
        return
    }
    $ordinal = if ($TotalSteps -gt 0) {
        '[{0}/{1}] ' -f $StepNumber, $TotalSteps
    } else {
        ''
    }
    $seconds = $Elapsed.TotalSeconds.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)
    $line = '{0}{1,-9} {2} ({3}s)' -f $ordinal, $Status.ToUpperInvariant(), $StepName, $seconds
    if ($Message) {
        $brief = (($Message -split '\r?\n')[0] -replace '\s+', ' ').Trim()
        if ($brief.Length -gt 140) {
            $brief = $brief.Substring(0, 137) + '...'
        }
        $line += " - $brief"
    }
    Write-Host $line -ForegroundColor $colors[$Status]
}

function Resolve-BootstrapPath {
    <#
    .SYNOPSIS
    Expands environment references into a normalized, non-root Windows path.
    .PARAMETER Path
    Absolute Windows file-system path; configuration is never evaluated as code.
    .PARAMETER EnvironmentOverride
    Explicit replacements for process variables without mutating the environment.
    .EXAMPLE
    Resolve-BootstrapPath '$env:USERPROFILE\Scripts'
    .OUTPUTS
    System.String normalized path.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [hashtable]$EnvironmentOverride = @{})
    # Expand environment references, never evaluate configuration as PowerShell.
    $expanded = [regex]::Replace($Path, '\$env:([A-Za-z_][A-Za-z0-9_]*)', {
            param($match)
            $name = $match.Groups[1].Value
            $value = if ($EnvironmentOverride.ContainsKey($name)) {
                $EnvironmentOverride[$name]
            } else {
                [Environment]::GetEnvironmentVariable($name)
            }
            if ([string]::IsNullOrWhiteSpace($value)) {
                throw "Unset environment variable in path: $($match.Value)"
            }
            $value
        })
    $expanded = [Environment]::ExpandEnvironmentVariables($expanded)
    if ($expanded -match '\$|%[^%]+%') {
        throw "Unresolved reference in path '$Path'."
    }
    if ($expanded -notmatch '^(?:[A-Za-z]:[\\/]|\\\\[^\\]+\\[^\\]+)') {
        throw "An absolute Windows file-system path is required: '$Path'."
    }
    $full = [IO.Path]::GetFullPath($expanded).TrimEnd('\', '/')
    if ($full -eq [IO.Path]::GetPathRoot($expanded).TrimEnd('\', '/')) {
        throw "A volume/share root is not a safe scripts or settings path."
    }
    return $full
}

function Get-UniquePackage {
    <#
    .SYNOPSIS
    Validates and deduplicates exact package identifiers.
    .PARAMETER Name
    Package IDs, not commands or arbitrary command-line arguments.
    .PARAMETER Manager
    Scoop allows bucket/name. WinGet requires a plain exact package ID.
    .EXAMPLE
    Get-UniquePackage -Name @('git', 'GIT', 'extras/7zip') -Manager Scoop
    .OUTPUTS
    System.String unique identifiers.
    #>
    [CmdletBinding()]
    param([object[]]$Name, [ValidateSet('Scoop', 'WinGet')][string]$Manager)
    $seen = @{}
    foreach ($item in $Name) {
        if ($item -isnot [string] -or $item -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*(/[A-Za-z0-9][A-Za-z0-9._+-]*)?$') {
            throw "Invalid $Manager package identifier '$item'. Command arguments are not package identifiers."
        }
        if ($Manager -eq 'WinGet' -and $item.Contains('/')) {
            throw "WinGet requires an exact package ID: '$item'."
        }
        $key = if ($Manager -eq 'Scoop') {
 ($item -split '/')[-1]
        } else {
            $item
        }
        if ($seen.ContainsKey($key) -and $seen[$key] -ne $item -and $seen[$key].Contains('/') -and $item.Contains('/')) {
            throw "Conflicting Scoop buckets for package '$key'."
        }
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $item
            $item
        }
    }
}

function Get-BootstrapConfiguration {
    <#
    .SYNOPSIS
    Validates settings and normalizes roots without changing the machine.
    .DESCRIPTION
    Reads SystemSetup JSON and process environment flags, validates all package
    lists and safety-sensitive paths, and returns normalized desired settings.
    No commands are installed, environment defaults persisted, or locks acquired.
    .PARAMETER ConfigurationPath
    Existing JSON file. Defaults to SIMPLESETTINGS_CONFIG_FILE or the scripts root.
    .PARAMETER ScriptsRoot
    Absolute scripts directory containing powershell\defaultprofile.ps1 unless
    a Git clone or explicitly verified migration will supply it.
    .PARAMETER DomainOverride
    Explicit domain used to select domain-specific package lists and hooks.
    .PARAMETER NonInteractive
    Reject options that would require interactive elevation caching.
    .PARAMETER MigrateLegacyPaths
    Opt into validation of the supported sibling-directory legacy migration.
    .EXAMPLE
    Get-BootstrapConfiguration -ConfigurationPath C:\Config\systemconfiguration.json -ScriptsRoot C:\Scripts
    .OUTPUTS
    Bootstrap.Configuration
    #>
    [CmdletBinding()]
    param(
        [string]$ConfigurationPath = $env:SIMPLESETTINGS_CONFIG_FILE,
        [string]$ScriptsRoot = $env:SYSTEM_SCRIPTS_ROOT,
        [string]$DomainOverride,
        [switch]$NonInteractive,
        [switch]$MigrateLegacyPaths
    )
    if ([string]::IsNullOrWhiteSpace($ScriptsRoot)) {
        $ScriptsRoot = Join-Path $env:USERPROFILE 'Scripts'
    }
    $root = Resolve-BootstrapPath $ScriptsRoot
    if ([string]::IsNullOrWhiteSpace($ConfigurationPath)) {
        $ConfigurationPath = Join-Path $root 'systemconfiguration.json'
    }
    $environmentPaths = @{ SYSTEM_SCRIPTS_ROOT = $root; SCRIPTS = $root }
    $path = Resolve-BootstrapPath $ConfigurationPath -EnvironmentOverride $environmentPaths
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Configuration file not found: '$path'. Supply it before bootstrap (including before a clone)."
    }
    $configuration = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $configuration.SystemSetup -or $configuration.SystemSetup -isnot [pscustomobject]) {
        throw 'Configuration must contain a SystemSetup JSON object.'
    }
    $settings = $configuration.SystemSetup
    $sourceProperty = $settings.PSObject.Properties['WinGetSource']
    if ($sourceProperty -and ($sourceProperty.Value -isnot [string] -or
            [string]::IsNullOrWhiteSpace($sourceProperty.Value))) {
        throw 'WinGetSource must be a nonempty string when provided.'
    }
    $flags = @{}
    foreach ($name in @('SYSTEM_GIT_ENABLED', 'SYSTEM_SKIP_WINGET_DSC', 'SYSTEM_AUTO_RUN_SETUP',
            'SYSTEM_SKIP_DESKTOP_SHORTCUT_CREATION', 'SYSTEM_USE_LOCAL_PSGALLERY', 'SYSTEM_LOCAL_TEST')) {
        $flags[$name] = Test-ValueIsTrue ([Environment]::GetEnvironmentVariable($name))
    }
    foreach ($name in @('UpgradeAll', 'UpdateHelp', 'ReplaceTerminalSettings', 'MigrateLegacyPaths', 'RunCustomization', 'EnableElevationCache')) {
        $flags[$name] = Test-ValueIsTrue $settings.$name
    }
    if ($MigrateLegacyPaths) {
        $flags.MigrateLegacyPaths = $true
    }
    if ($flags.SYSTEM_GIT_ENABLED -and [string]::IsNullOrWhiteSpace($env:SYSTEM_GIT_REPO)) {
        throw 'SYSTEM_GIT_ENABLED requires SYSTEM_GIT_REPO.'
    }
    if (Test-Path -LiteralPath $root) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) {
            throw "Scripts root is not a directory: '$root'."
        }
    } elseif (-not $flags.SYSTEM_GIT_ENABLED -and -not ($flags.MigrateLegacyPaths -and
            $root -eq (Join-Path $env:USERPROFILE 'Scripts') -and (Test-Path -LiteralPath (Join-Path $env:USERPROFILE 'scriptsrepo') -PathType Container))) {
        throw "Scripts root does not exist: '$root'."
    }
    $domain = if ($DomainOverride) {
        $DomainOverride
    } elseif ($env:USERDOMAIN) {
        $env:USERDOMAIN
    } else {
        $env:USERDOMAIN_ROAMINGPROFILE
    }
    # Preserve the single workplace-account mapping, using read-only registry access.
    $joinPath = 'HKCU:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\WorkplaceJoin\JoinInfo'
    if (-not $DomainOverride -and $env:COMPUTERNAME -eq $env:USERDOMAIN -and (Test-Path $joinPath)) {
        $joins = @(Get-ChildItem $joinPath -ErrorAction Stop)
        if ($joins.Count -eq 1) {
            $email = (Get-ItemProperty -LiteralPath $joins[0].PSPath -Name UserEmail -ErrorAction Stop).UserEmail
            $mapping = $settings.PSObject.Properties["$email-MappedDomain"]
            if ($mapping) {
                $domain = [string]$mapping.Value
            }
        }
    }
    if ($domain -match '[\\/:*?"<>|]' -or $env:COMPUTERNAME -match '[\\/:*?"<>|]') {
        throw 'Invalid domain/machine name for customization script paths.'
    }
    # Validate every list, even unselected machine/domain lists, before merging IDs.
    $scoop = @('aria2')
    $winget = @()
    foreach ($property in $settings.PSObject.Properties) {
        if ($property.Name -match '(ScoopApps|WinGetApps)$') {
            if ($property.Value -isnot [array]) {
                throw "$($property.Name) must be an array."
            }
            $manager = if ($property.Name.EndsWith('ScoopApps')) {
                'Scoop'
            } else {
                'WinGet'
            }
            $null = @(Get-UniquePackage -Name $property.Value -Manager $manager)
        }
    }
    foreach ($prefix in @('Default', $env:COMPUTERNAME, $domain) | Select-Object -Unique) {
        $scoop += @($settings."${prefix}ScoopApps" | Where-Object { $null -ne $_ })
        $winget += @($settings."${prefix}WinGetApps" | Where-Object { $null -ne $_ })
    }
    foreach ($bucket in $settings.DefaultScoopBuckets) {
        if ($bucket -isnot [array] -or $bucket.Count -ne 2 -or $bucket[0] -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]*$' -or $bucket[1] -isnot [string]) {
            throw 'DefaultScoopBuckets entries must be [name, URL-or-empty] pairs.'
        }
        if ($bucket[0] -eq 'extra') {
            throw "Use the Scoop bucket name 'extras', not 'extra'."
        }
        if ($bucket[1] -and $bucket[1] -notmatch '^(https://|ssh://|git@)[^\s]+$') {
            throw 'Scoop bucket URLs must be HTTPS or SSH Git URLs.'
        }
    }
    foreach ($name in @('ScoopConfiguration', 'gitConfiguration')) {
        if ($null -ne $settings.$name -and $settings.$name -isnot [pscustomobject]) {
            throw "$name must be an object."
        }
        foreach ($property in $settings.$name.PSObject.Properties) {
            if ($property.Name -notmatch '^[A-Za-z][A-Za-z0-9._-]*$' -or $property.Value -isnot [string] -and $property.Value -isnot [bool]) {
                throw "Invalid $name key/value."
            }
            if ($name -eq 'ScoopConfiguration') {
                $null = Test-ValueIsTrue $property.Value
            }
        }
    }
    foreach ($name in @('windowsFeatures', 'registryChanges', 'scoopRegistryFiles')) {
        if ($null -ne $settings.$name -and $settings.$name -isnot [array]) {
            throw "$name must be an array."
        }
    }
    foreach ($feature in $settings.windowsFeatures) {
        if ($feature -isnot [string] -or $feature -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
            throw "Invalid Windows feature '$feature'."
        }
    }
    # Normalize typed values so child-process verification compares like types.
    foreach ($change in $settings.registryChanges) {
        if ($change.RegistryKeyPath -notmatch '^HK(LM|CU|CR):\\' -or [string]::IsNullOrWhiteSpace($change.RegistryItemName) -or
            $change.RegistryItemType -notin @('String', 'ExpandString', 'Binary', 'DWord', 'MultiString', 'QWord') -or $null -eq $change.RegistryItemValue) {
            throw 'Invalid registryChanges entry (path, name, type and value are required).'
        }
        switch ($change.RegistryItemType) {
            'DWord' {
                $change.RegistryItemValue = [int]$change.RegistryItemValue
            }
            'QWord' {
                $change.RegistryItemValue = [long]$change.RegistryItemValue
            }
            { $_ -in @('String', 'ExpandString') } {
                if ($change.RegistryItemValue -isnot [string]) {
                    throw 'String registry values must be strings.'
                }
            }
            'MultiString' {
                if ($change.RegistryItemValue -isnot [array] -or @($change.RegistryItemValue | Where-Object { $_ -isnot [string] }).Count) {
                    throw 'MultiString registry values must be string arrays.'
                }
            }
            'Binary' {
                $change.RegistryItemValue = [byte[]]$change.RegistryItemValue
            }
        }
    }
    foreach ($file in $settings.scoopRegistryFiles) {
        if ($file.RegistryFile -notmatch '^[A-Za-z0-9._-]+\\(?:[A-Za-z0-9._-]+\\)*[A-Za-z0-9._-]+\.reg$' -or $file.RegistryFile -match '(^|\\)\.\.(\\|$)') {
            throw 'scoopRegistryFiles must be relative .reg paths under the Scoop apps directory.'
        }
    }
    $paths = @{}
    foreach ($name in @('ToolsPath', 'windowsTerminalSettingsPath', 'localPSGallerySourcePath', 'localPSGalleryRepoPath')) {
        if (-not [string]::IsNullOrWhiteSpace($settings.$name)) {
            $paths[$name] = Resolve-BootstrapPath $settings.$name -EnvironmentOverride $environmentPaths
        }
    }
    if (-not $paths.ToolsPath) {
        $paths.ToolsPath = 'C:\tools'
    }
    if ($paths.windowsTerminalSettingsPath -and -not (Test-Path -LiteralPath $paths.windowsTerminalSettingsPath -PathType Container)) {
        throw 'windowsTerminalSettingsPath must name an existing directory.'
    }
    if ($flags.SYSTEM_USE_LOCAL_PSGALLERY) {
        if (-not $paths.localPSGallerySourcePath) {
            throw 'Local PS Gallery requires localPSGallerySourcePath.'
        }
        foreach ($file in @('Register-LocalPSRepository.ps1', 'Install-AllLocalScripts.ps1')) {
            if (-not (Test-Path -LiteralPath (Join-Path $paths.localPSGallerySourcePath "management\$file") -PathType Leaf)) {
                throw "Missing local gallery management script: $file"
            }
        }
    }
    if ($NonInteractive -and $flags.EnableElevationCache) {
        throw 'Elevation caching is not supported in noninteractive mode.'
    }
    # Migration is validated read-only here; only the opted-in apply step can move.
    if ($flags.MigrateLegacyPaths) {
        $legacy = Join-Path $env:USERPROFILE 'scriptsrepo'
        $target = Join-Path $env:USERPROFILE 'Scripts'
        if ($root -notin @($legacy, $target)) {
            throw 'Legacy migration cannot be applied to a custom scripts root.'
        }
        $source = Get-Item -LiteralPath $legacy -Force -ErrorAction SilentlyContinue
        $destination = Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
        if ($source -and -not $source.LinkType -and $destination -and
            ($destination.LinkType -ne 'Junction' -or [IO.Path]::GetFullPath([string]@($destination.Target)[0]).TrimEnd('\') -ne $legacy)) {
            throw 'Legacy migration target is not the verified junction to scriptsrepo.'
        }
        if ($source -and $source.LinkType -and $root -eq $legacy) {
            throw 'Select canonical Scripts root when scriptsrepo is already a junction.'
        }
    }
    $effectiveRoot = $root
    if ($flags.MigrateLegacyPaths -and -not (Test-Path -LiteralPath $root) -and $source -and -not $source.LinkType) {
        $effectiveRoot = $legacy
    }
    if (-not $flags.SYSTEM_GIT_ENABLED -and -not (Test-Path -LiteralPath (Join-Path $effectiveRoot 'powershell\defaultprofile.ps1') -PathType Leaf)) {
        throw "Scripts root must contain powershell\defaultprofile.ps1 before bootstrap: '$effectiveRoot'."
    }
    if ($flags.SYSTEM_GIT_ENABLED -and (Test-Path -LiteralPath $effectiveRoot) -and -not (Test-Path -LiteralPath (Join-Path $effectiveRoot '.git'))) {
        throw 'Existing SYSTEM_GIT_ENABLED scripts root must be a Git repository; refusing to overwrite a non-repository directory.'
    }
    [pscustomobject]@{
        PSTypeName        = 'Bootstrap.Configuration'
        Root              = $root
        ConfigurationPath = $path
        Settings          = $settings
        Domain            = $domain
        Flags             = $flags
        Paths             = $paths
        ScoopApps         = @(Get-UniquePackage -Name $scoop -Manager Scoop)
        WinGetApps        = @(Get-UniquePackage -Name $winget -Manager WinGet)
        NonInteractive    = [bool]$NonInteractive
    }
}

function Get-BootstrapPlan {
    <#
    .SYNOPSIS
    Returns a read-only desired-state/preflight report, not a simulated apply.
    .DESCRIPTION
    Checks local prerequisites only. Does not query package inventory, contact
    remote services, acquire apply locks, or write logs. Opaque provisioning
    actions are explicitly listed as unsupported rather than predicted.
    .PARAMETER Configuration
    Validated object returned by Get-BootstrapConfiguration.
    .PARAMETER Phase
    Download, Bootstrap or Setup prerequisite scope.
    .EXAMPLE
    Get-BootstrapPlan -Configuration $configuration -Phase Setup
    .OUTPUTS
    Bootstrap.Plan
    #>
    [CmdletBinding()]
    param($Configuration, [ValidateSet('Download', 'Bootstrap', 'Setup')][string]$Phase)
    $required = if ($Phase -eq 'Setup') {
        @('scoop', 'winget', 'git', 'pwsh.exe')
    } else {
        @()
    }
    $errors = @($required | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) } | ForEach-Object { "Missing prerequisite: $_" })
    if (-not (Test-Path -LiteralPath $Configuration.Root -PathType Container) -and -not $Configuration.Flags.SYSTEM_GIT_ENABLED -and -not $Configuration.Flags.MigrateLegacyPaths) {
        $errors += 'Scripts root does not exist and neither clone nor verified migration is enabled.'
    }
    $adminActions = [bool]$Configuration.Settings.registryChanges -or [bool]$Configuration.Settings.windowsFeatures -or
    [bool]$Configuration.Settings.scoopRegistryFiles
    if (($Phase -eq 'Setup' -and $adminActions) -or ($Phase -eq 'Bootstrap' -and -not $Configuration.Flags.SYSTEM_SKIP_WINGET_DSC)) {
        if ($Phase -eq 'Setup' -and -not (Get-Command gsudo -ErrorAction SilentlyContinue)) {
            $errors += 'Missing prerequisite: gsudo'
        }
        if ($Configuration.NonInteractive -and -not (Test-BootstrapAdministrator)) {
            $errors += 'Noninteractive administrative actions require an already elevated process; no UAC prompting is attempted.'
        }
    }
    if ($Phase -eq 'Bootstrap' -and -not (Get-Command scoop -ErrorAction SilentlyContinue) -and (Test-BootstrapAdministrator)) {
        $errors += 'Install Scoop from an unelevated process first; the bootstrap does not override Scoop administrative-install safeguards.'
    }
    if ($Phase -eq 'Setup' -and (Test-Path -LiteralPath $Configuration.Root -PathType Container) -and
        -not (Test-Path -LiteralPath (Join-Path $Configuration.Root 'powershell\defaultprofile.ps1') -PathType Leaf) -and
        -not $Configuration.Flags.SYSTEM_GIT_ENABLED) {
        $errors += 'Missing powershell\defaultprofile.ps1 in scripts root.'
    }
    if ($Phase -eq 'Setup') {
        $toolsLink = Get-Item -LiteralPath (Join-Path $Configuration.Paths.ToolsPath 'pwsh') -Force -ErrorAction SilentlyContinue
        if ($toolsLink -and -not $toolsLink.LinkType) {
            $errors += 'ToolsPath\pwsh is a real directory/file; automatic destructive replacement is unsupported.'
        }
        $terminalPath = Join-Path $env:USERPROFILE 'scoop\persist\windows-terminal\settings'
        $terminal = Get-Item -LiteralPath $terminalPath -Force -ErrorAction SilentlyContinue
        if ($Configuration.Paths.windowsTerminalSettingsPath -and $terminal -and -not $Configuration.Flags.ReplaceTerminalSettings) {
            if ($terminal.LinkType -ne 'SymbolicLink' -or [IO.Path]::GetFullPath([string]@($terminal.Target)[0]).TrimEnd('\') -ne $Configuration.Paths.windowsTerminalSettingsPath) {
                $errors += 'Terminal settings replacement requires ReplaceTerminalSettings opt-in; original settings will be retained as a backup.'
            }
        }
        if ($Configuration.NonInteractive -and $Configuration.Flags.RunCustomization -and -not (Test-BootstrapAdministrator)) {
            $hookRoot = Join-Path $Configuration.Root 'powershell\CoreFunctions'
            foreach ($suffix in @('local', $Configuration.Domain, $env:COMPUTERNAME) | Where-Object { $_ } | Select-Object -Unique) {
                if (Test-Path -LiteralPath (Join-Path $hookRoot "Start-SystemSetupAdmin-$suffix.ps1")) {
                    $errors += 'Noninteractive admin customization requires prior elevation.'
                    break
                }
            }
        }
    }
    [pscustomobject]@{
        PSTypeName         = 'Bootstrap.Plan'
        SchemaVersion      = 1
        Phase              = $Phase
        ReadOnly           = $true
        Root               = $Configuration.Root
        ConfigurationPath  = $Configuration.ConfigurationPath
        ScoopApps          = $Configuration.ScoopApps
        WinGetApps         = $Configuration.WinGetApps
        WinGetSource       = $Configuration.Settings.WinGetSource
        UpgradePolicy      = $(if ($Configuration.Flags.UpgradeAll) {
                'AllScoopApps'
            } else {
                'ManagedOnly'
            })
        Errors             = $errors
        Ready              = $errors.Count -eq 0
        InventoryAssessed  = $false
        UnsupportedActions = @('DSC detailed effects', 'Registry detailed effects', 'Windows feature detailed effects', 'Arbitrary customization script effects')
        OptionalActions    = [pscustomobject]@{
            MigrateLegacyPaths      = $Configuration.Flags.MigrateLegacyPaths
            ReplaceTerminalSettings = $Configuration.Flags.ReplaceTerminalSettings
            RunCustomization        = $Configuration.Flags.RunCustomization
            UpdateHelp              = $Configuration.Flags.UpdateHelp
        }
        Limitations        = @('No package/version inventory or full plan/apply engine.',
            'DSC, registry, Windows features and arbitrary customization scripts are opaque: destructive effects cannot be planned.',
            'Legacy migration and Terminal replacement require explicit opt-in; original directories are backed up, not deleted.',
            'Git/remote package availability and elevated permissions are checked at execution, not guaranteed by this report.')
    }
}

function Test-BootstrapAdministrator {
    <#
    .SYNOPSIS
    Checks the current Windows token without prompting or changing elevation.
    .EXAMPLE
    Test-BootstrapAdministrator
    .OUTPUTS
    System.Boolean
    #>
    [CmdletBinding()]
    param()
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        return ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } finally {
        $identity.Dispose()
    }
}

function Invoke-CheckedCommand {
    <#
    .SYNOPSIS
    Runs a native command or Scoop shim and rejects unchecked exit codes.
    .DESCRIPTION
    Captures command diagnostics for step logs instead of flooding the console.
    Resets LASTEXITCODE before invocation so PowerShell shims cannot accidentally
    reuse an earlier native failure. Native stderr is plain diagnostic text, not
    PowerShell failure: the actual process exit code decides success. PowerShell
    scripts/shims retain the caller's strict error handling.
    .PARAMETER FilePath
    Native executable or PowerShell shim resolved by PowerShell command discovery.
    .PARAMETER ArgumentList
    Individual arguments. They are never evaluated as PowerShell source.
    .PARAMETER SuccessExitCode
    Accepted native exit codes; default 0. Some installers also accept 3010.
    .PARAMETER ShowOutput
    Relay captured output live to the host for nested phase dispatch. Output is
    still returned for logging. Do not use for inventory/JSON commands.
    .EXAMPLE
    Invoke-CheckedCommand git @('status', '--porcelain')
    .OUTPUTS
    Captured command output.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [int[]]$SuccessExitCode = @(0),
        [switch]$ShowOutput
    )
    $command = Get-Command -Name $FilePath -ErrorAction Stop
    while ($command -is [Management.Automation.AliasInfo]) {
        $command = $command.ResolvedCommand
    }
    $isApplication = $command.CommandType -eq [Management.Automation.CommandTypes]::Application
    $originalErrorPreference = $ErrorActionPreference
    $invocationErrors = [Collections.Generic.List[object]]::new()
    $global:LASTEXITCODE = 0
    $statusColors = @{ SUCCEEDED = 'Green'; SKIPPED = 'DarkYellow'; FAILED = 'Red'; BLOCKED = 'Yellow' }
    try {
        if ($isApplication) {
            # Desktop turns redirected native stderr into NativeCommandError.
            # Stop would truncate the pipe before remaining output/exit code.
            # These preferences are local and apply ONLY to a native application;
            # Scoop and other PowerShell scripts must fail on script errors.
            $ErrorActionPreference = 'Continue'
            $PSNativeCommandUseErrorActionPreference = $false
        }
        # Scoop is a PowerShell shim: capture its host diagnostics as well.
        $output = @(& $FilePath @ArgumentList 2>&1 6>&1 | ForEach-Object {
                # A launch failure is not stderr and must not become exit-code-0
                # success merely because Desktop requires Continue for the pipe.
                if ($isApplication -and $_ -is [Management.Automation.ErrorRecord] -and
                    $_.FullyQualifiedErrorId -notlike 'NativeCommandError*') {
                    $invocationErrors.Add($_)
                }
                if ($ShowOutput) {
                    # Restore colors lost when a Desktop child crosses a native pipe.
                    $line = "$_"
                    if ($line -match '^\[\d+/\d+\]\s+(SUCCEEDED|SKIPPED|FAILED|BLOCKED)\b') {
                        Write-Host $line -ForegroundColor $statusColors[$Matches[1]]
                    } elseif ($line -match '^=== .+ ===$') {
                        Write-Host $line -ForegroundColor Cyan
                    } elseif ($line -match '^Summary: .*?, 0 failed, 0 blocked \(') {
                        Write-Host $line -ForegroundColor Green
                    } elseif ($line -match '^Summary: ') {
                        Write-Host $line -ForegroundColor Red
                    } else {
                        Write-Host $line
                    }
                }
                # Native ErrorRecord graphs are neither structured inventory nor
                # JSON-safe diagnostics. Flatten them before step Details/logging;
                # retain structured success objects returned by PowerShell shims.
                if ($isApplication -or $_ -is [Management.Automation.InformationRecord]) {
                    "$_"
                } else {
                    $_
                }
            })
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $originalErrorPreference
    }
    if ($invocationErrors.Count) {
        $PSCmdlet.ThrowTerminatingError($invocationErrors[0])
    }
    if ($code -notin $SuccessExitCode) {
        $exception = [InvalidOperationException]::new("$FilePath exited with code $code. $($output -join [Environment]::NewLine)")
        $exception.Data['ExitCode'] = $code
        throw $exception
    }
    return $output
}

function New-StepResult {
    <#
    .SYNOPSIS
    Creates the single typed outcome that each bootstrap step must return.
    .PARAMETER Status
    Succeeded, Skipped, Failed or Blocked.
    .PARAMETER Message
    Outcome explanation, also retained in JSON.
    .PARAMETER Details
    Structured diagnostic data; never used to infer success.
    .PARAMETER ExitCode
    Original native failure code when applicable.
    .EXAMPLE
    New-StepResult -Status Skipped -Message 'Already installed'
    .OUTPUTS
    Bootstrap.StepResult
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Succeeded', 'Skipped', 'Failed', 'Blocked')][string]$Status = 'Succeeded',
        [string]$Message,
        $Details,
        [int]$ExitCode = 0
    )
    [pscustomobject]@{
        PSTypeName = 'Bootstrap.StepResult'
        Status     = $Status
        Message    = $Message
        Details    = $Details
        ExitCode   = $ExitCode
    }
}

function New-BootstrapStep {
    <#
    .SYNOPSIS
    Defines a named action without executing it.
    .PARAMETER Id
    Stable identifier used in JSON log filenames and process-local step data.
    .PARAMETER Name
    Human-readable action name.
    .PARAMETER Script
    Action accepting Context and returning exactly one New-StepResult object.
    .PARAMETER Context
    Shared state passed explicitly to the action.
    .EXAMPLE
    New-BootstrapStep 'verify' 'Verify root' { param($state) New-StepResult -Details $state }
    .OUTPUTS
    Bootstrap step definition.
    #>
    [CmdletBinding()]
    param(
        [string]$Id,
        [string]$Name,
        [scriptblock]$Script,
        $Context
    )
    [pscustomobject]@{
        id      = $Id
        name    = $Name
        script  = $Script
        Context = $Context
    }
}

function Start-StepExecution {
    <#
    .SYNOPSIS
    Runs steps sequentially, logs typed outcomes, and blocks after a failure.
    .DESCRIPTION
    Host output contains a phase heading, progress, numbered colored results and
    a final count/time summary. Incidental command output and structured details
    remain in JSON and appear on the verbose stream only when requested.
    .PARAMETER Steps
    Ordered definitions from New-BootstrapStep. Each must return one typed result.
    .PARAMETER LogDirectory
    Existing directory for per-step records and summary.json. Omit to avoid writes.
    .PARAMETER Phase
    Human-readable phase title.
    .EXAMPLE
    Start-StepExecution -Steps $steps -Phase 'System setup' -LogDirectory $runLogs -Verbose
    .OUTPUTS
    Bootstrap.RunResult. Console text is not written to the success stream.
    .NOTES
    Callers own apply-lock lifetime. Failed and blocked steps produce aggregate
    exit code 1; original native codes are retained in individual step records.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Steps,
        [string]$LogDirectory,
        [string]$Phase = 'Bootstrap'
    )
    if (Get-LoggingVerbose) {
        $VerbosePreference = 'Continue'
    }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    Write-HeadingBlock -Message $Phase
    $results = @()
    $blocked = $false
    try {
        foreach ($step in $Steps) {
            $number = $results.Count + 1
            Write-Progress -Id 1 -Activity $Phase -Status ("[{0}/{1}] {2}" -f $number, $Steps.Count, $step.name) -PercentComplete (($number - 1) * 100 / $Steps.Count)
            $started = [DateTime]::UtcNow
            $stepTimer = [Diagnostics.Stopwatch]::StartNew()
            $output = @()
            if ($blocked) {
                $result = New-StepResult -Status Blocked -Message 'Not run because an earlier step failed.'
            } else {
                try {
                    # Results are selected by type, never by the position/truthiness of command output.
                    $output = @(& $step.script $step.Context)
                    $typed = @($output | Where-Object { $_ -and $_.PSTypeNames -contains 'Bootstrap.StepResult' })
                    if ($typed.Count -ne 1) {
                        throw "Step '$($step.id)' must return exactly one Bootstrap.StepResult."
                    }
                    $result = $typed[0]
                    if ($result.Status -eq 'Failed') {
                        $blocked = $true
                    }
                } catch {
                    $code = 1
                    if ($_.Exception.Data.Contains('ExitCode')) {
                        $code = [int]$_.Exception.Data['ExitCode']
                    }
                    $result = New-StepResult -Status Failed -Message $_.Exception.Message -ExitCode $code
                    $blocked = $true
                }
            }
            $record = [pscustomobject]@{
                PSTypeName  = 'Bootstrap.StepRecord'
                Id          = $step.id
                Name        = $step.name
                Status      = $result.Status
                Message     = $result.Message
                Details     = $result.Details
                ExitCode    = $result.ExitCode
                StartedUtc  = $started.ToString('o')
                FinishedUtc = [DateTime]::UtcNow.ToString('o')
                Output      = @($output | Where-Object { -not ($_ -and $_.PSTypeNames -contains 'Bootstrap.StepResult') } | ForEach-Object { "$_" })
            }
            $results += $record
            # Retain process-local step data for the Desktop bootstrap's Scoop inventory helpers.
            $variable = "SYSTEM_STEP_$($step.id.ToUpperInvariant())"
            [Environment]::SetEnvironmentVariable($variable, ($record.Details | ConvertTo-Json -Depth 20 -Compress), 'Process')
            $stepTimer.Stop()
            Write-StepResult -StepName $step.name -Status $record.Status -Message $record.Message -StepNumber $number -TotalSteps $Steps.Count -Elapsed $stepTimer.Elapsed -FinalStatus
            if ($record.Message) {
                Write-Verbose $record.Message
            }
            foreach ($line in $record.Output) {
                Write-Verbose $line
            }
            # Do not traverse arbitrary diagnostic objects merely to discard the
            # resulting verbose text when verbose output was not requested.
            if ($VerbosePreference -eq 'Continue' -and $null -ne $record.Details) {
                Write-Verbose ($record.Details | ConvertTo-Json -Depth 20)
            }
            if ($LogDirectory) {
                $record | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath (Join-Path $LogDirectory ("{0:D3}-{1}.json" -f $results.Count, $step.id)) -Encoding UTF8 -ErrorAction Stop
            }
        }
    } finally {
        # Always clear progress, including when writing a step log fails.
        Write-Progress -Id 1 -Activity $Phase -Completed
        $timer.Stop()
    }
    $summary = [pscustomobject]@{
        PSTypeName    = 'Bootstrap.RunResult'
        SchemaVersion = 1
        FailedSteps   = @($results | Where-Object Status -eq 'Failed').Count
        BlockedSteps  = @($results | Where-Object Status -eq 'Blocked').Count
        ExitCode      = $(if (@($results | Where-Object { $_.Status -in @('Failed', 'Blocked') }).Count) {
                1
            } else {
                0
            })
        Steps         = $results
    }
    if ($LogDirectory) {
        $summary | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath (Join-Path $LogDirectory 'summary.json') -Encoding UTF8 -ErrorAction Stop
    }
    $succeeded = @($results | Where-Object Status -eq 'Succeeded').Count
    $skipped = @($results | Where-Object Status -eq 'Skipped').Count
    $seconds = $timer.Elapsed.TotalSeconds.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)
    $color = if ($summary.ExitCode) {
        'Red'
    } else {
        'Green'
    }
    Write-Host ("Summary: {0} succeeded, {1} skipped, {2} failed, {3} blocked ({4}s)" -f $succeeded, $skipped, $summary.FailedSteps, $summary.BlockedSteps, $seconds) -ForegroundColor $color
    return $summary
}

function Enter-BootstrapLock {
    <#
    .SYNOPSIS
    Acquires the per-user exclusive apply lock.
    .PARAMETER Path
    Lock file path; defaults to the user's temporary directory.
    .EXAMPLE
    $lock = Enter-BootstrapLock; try { Invoke-MyApply } finally { $lock.Dispose() }
    .OUTPUTS
    System.IO.FileStream. The caller must dispose it in finally.
    .NOTES
    Ownership is the open handle, not the file's existence. Never delete the lock
    file to force access: that can let two processes mutate concurrently.
    #>
    [CmdletBinding()]
    param([string]$Path = (Join-Path ([IO.Path]::GetTempPath()) 'system-bootstrap.apply.lock'))
    try {
        return [IO.File]::Open($Path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    } catch {
        throw "Cannot acquire bootstrap apply lock '$Path'. Another run may be active. $($_.Exception.Message)"
    }
}

function New-BootstrapLogDirectory {
    <#
    .SYNOPSIS
    Creates a unique phase log directory for an apply run.
    .PARAMETER Phase
    Phase label in the directory name.
    .PARAMETER Root
    Parent directory, defaulting to the user's temporary system-bootstrap\runs.
    .EXAMPLE
    New-BootstrapLogDirectory -Phase setup
    .OUTPUTS
    System.String newly created directory.
    #>
    [CmdletBinding()]
    param([string]$Phase, [string]$Root = (Join-Path ([IO.Path]::GetTempPath()) 'system-bootstrap\runs'))
    $path = Join-Path $Root ("{0}-{1}-{2}" -f ([DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfff')), $Phase, ([guid]::NewGuid().ToString('N')))
    $null = New-Item -ItemType Directory -Path $path -ErrorAction Stop
    return $path
}

function Set-BootstrapProfile {
    <#
    .SYNOPSIS
    Atomically updates the managed profile loader while retaining user content.
    .PARAMETER Path
    Profile file to update. Changes retain a sibling backup.
    .PARAMETER ScriptsRoot
    Validated root containing powershell\defaultprofile.ps1.
    .EXAMPLE
    Set-BootstrapProfile -Path $PROFILE -ScriptsRoot C:\Scripts
    .OUTPUTS
    None.
    .NOTES
    Ambiguous markers fail closed. An unchanged loader does not create backups.
    #>
    [CmdletBinding()]
    param([string]$Path, [string]$ScriptsRoot)
    $loader = Join-Path $ScriptsRoot 'powershell\defaultprofile.ps1'
    if (-not (Test-Path -LiteralPath $loader -PathType Leaf)) {
        throw "Profile loader not found: '$loader'."
    }
    $begin = '# BEGIN system-bootstrap managed profile'
    $end = '# END system-bootstrap managed profile'
    $old = if (Test-Path -LiteralPath $Path) {
        [IO.File]::ReadAllText($Path)
    } else {
        ''
    }
    # Remove only the exact unmanaged loader written by older bootstrap versions,
    # so migrating to a managed block does not dot-source the profile twice.
    $base = [regex]::Replace($old, '(?mi)^[ \t]*\.[ \t]+\$env:USERPROFILE\\(?:Scripts|scriptsrepo)\\powershell\\defaultprofile\.ps1[ \t]*\r?\n?', '')
    $begins = [regex]::Matches($old, "(?m)^$([regex]::Escape($begin))\r?$").Count
    $ends = [regex]::Matches($old, "(?m)^$([regex]::Escape($end))\r?$").Count
    if ($begins -ne $ends -or $begins -gt 1) {
        throw 'Profile has ambiguous/unbalanced managed markers; refusing to overwrite.'
    }
    $block = "$begin`r`n. '$($loader.Replace("'", "''"))'`r`n$end"
    if ($begins) {
        $pattern = "(?ms)^$([regex]::Escape($begin))\r?`n.*?^$([regex]::Escape($end))(?=\r?$)"
        $new = [regex]::Replace($base, $pattern, [Text.RegularExpressions.MatchEvaluator] { param($match) $block })
        if ($new -eq $old -and -not $old.Contains($block)) {
            throw 'Invalid managed marker ordering.'
        }
    } else {
        $new = $base + $(if ($base -and -not $base.EndsWith("`n")) {
                "`r`n"
            }) + $block + "`r`n"
    }
    if ($new -eq $old) {
        return
    }
    $parent = Split-Path $Path -Parent
    $null = New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop
    $stage = "$Path.bootstrap-staging-$([guid]::NewGuid().ToString('N'))"
    try {
        # UTF-8 BOM works in both Windows PowerShell and PowerShell 7.
        [IO.File]::WriteAllText($stage, $new, [Text.UTF8Encoding]::new($true))
        if (Test-Path -LiteralPath $Path) {
            [IO.File]::Replace($stage, $Path, "$Path.bootstrap-backup-$([guid]::NewGuid().ToString('N'))")
        } else {
            Move-Item -LiteralPath $stage -Destination $Path -ErrorAction Stop
        }
    } finally {
        if (Test-Path -LiteralPath $stage) {
            Remove-Item -LiteralPath $stage -ErrorAction Stop
        }
    }
}

function Set-BootstrapLink {
    <#
    .SYNOPSIS
    Verifies or creates a directory link without destructive replacement.
    .PARAMETER Path
    Link to create.
    .PARAMETER Target
    Existing, nonrecursive directory target.
    .PARAMETER LinkType
    Junction (default) or SymbolicLink.
    .PARAMETER Replace
    Explicitly allow moving an existing path to a sibling backup. Failure restores it.
    .EXAMPLE
    Set-BootstrapLink -Path C:\tools\pwsh -Target C:\Apps\pwsh
    .OUTPUTS
    None.
    .NOTES
    Does not recursively delete directories or change elevation policy.
    #>
    [CmdletBinding()]
    param([string]$Path, [string]$Target, [ValidateSet('Junction', 'SymbolicLink')][string]$LinkType = 'Junction', [switch]$Replace)
    if (-not (Test-Path -LiteralPath $Target -PathType Container)) {
        throw "Link target does not exist: '$Target'."
    }
    $fullPath = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $fullTarget = [IO.Path]::GetFullPath($Target).TrimEnd('\')
    if ($fullPath -eq $fullTarget -or $fullTarget.StartsWith($fullPath + '\', [StringComparison]::OrdinalIgnoreCase) -or
        $fullPath.StartsWith($fullTarget + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refusing a self/ancestor/descendant link that can become recursive or invalidate its target.'
    }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($item -and $item.LinkType -eq $LinkType -and [IO.Path]::GetFullPath([string]@($item.Target)[0]).TrimEnd('\') -eq [IO.Path]::GetFullPath($Target).TrimEnd('\')) {
        return
    }
    if ($item -and -not $Replace) {
        throw "Refusing to replace existing '$Path'. Explicit replacement is required."
    }
    $backup = "$Path.bootstrap-backup-$([guid]::NewGuid().ToString('N'))"
    # Move before creating; keep originals and restore them if verification fails.
    if ($item) {
        Move-Item -LiteralPath $Path -Destination $backup -ErrorAction Stop
    }
    try {
        $null = New-Item -ItemType $LinkType -Path $Path -Target $Target -ErrorAction Stop
        $link = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($link.LinkType -ne $LinkType -or [IO.Path]::GetFullPath([string]@($link.Target)[0]).TrimEnd('\') -ne [IO.Path]::GetFullPath($Target).TrimEnd('\')) {
            throw "Link verification failed: '$Path'."
        }
    } catch {
        $created = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        # Delete only the link itself, never recursively delete a directory.
        if ($created -and $created.LinkType) {
            $created.Delete()
        }
        if ($item -and -not (Test-Path -LiteralPath $Path)) {
            Move-Item -LiteralPath $backup -Destination $Path -ErrorAction Stop
        }
        throw
    }
}

function Move-BootstrapLegacyRoot {
    <#
    .SYNOPSIS
    Promotes a verified legacy sibling directory with rollback on failure.
    .PARAMETER LegacyPath
    Real directory to promote, never a link.
    .PARAMETER TargetPath
    Absent sibling path or a verified junction back to the legacy directory.
    .EXAMPLE
    Move-BootstrapLegacyRoot -LegacyPath C:\Users\Me\scriptsrepo -TargetPath C:\Users\Me\Scripts
    .OUTPUTS
    None.
    .NOTES
    Requires explicit caller opt-in. Does not migrate persisted environment values.
    #>
    [CmdletBinding()]
    param([string]$LegacyPath, [string]$TargetPath)
    $legacy = Get-Item -LiteralPath $LegacyPath -Force -ErrorAction Stop
    $target = Get-Item -LiteralPath $TargetPath -Force -ErrorAction SilentlyContinue
    if (-not $legacy.PSIsContainer -or $legacy.LinkType) {
        throw 'Legacy source must be a real directory.'
    }
    if ($target -and ($target.LinkType -ne 'Junction' -or [IO.Path]::GetFullPath([string]@($target.Target)[0]).TrimEnd('\') -ne [IO.Path]::GetFullPath($LegacyPath).TrimEnd('\'))) {
        throw 'Refusing migration: target is not the verified junction to the legacy directory.'
    }
    if ((Split-Path $LegacyPath -Parent) -ne (Split-Path $TargetPath -Parent)) {
        throw 'Legacy migration only supports sibling directories on the same volume.'
    }
    if ($target) {
        $target.Delete()
    }
    $moved = $false
    try {
        Move-Item -LiteralPath $LegacyPath -Destination $TargetPath -ErrorAction Stop
        $moved = $true
        Set-BootstrapLink -Path $LegacyPath -Target $TargetPath
    } catch {
        if ($moved) {
            Move-Item -LiteralPath $TargetPath -Destination $LegacyPath -ErrorAction Stop
        }
        if ($target) {
            $null = New-Item -ItemType Junction -Path $TargetPath -Target $LegacyPath -ErrorAction Stop
        }
        throw
    }
}

function Complete-BootstrapJob {
    <#
    .SYNOPSIS
    Waits a bounded time, observes job errors, and always removes the job.
    .PARAMETER Job
    Job owned by the caller; it will be stopped if needed and removed.
    .PARAMETER TimeoutSeconds
    Maximum wait in seconds, from 1 to 3600.
    .EXAMPLE
    Complete-BootstrapJob -Job $helpJob -TimeoutSeconds 120
    .OUTPUTS
    Job output, if completed successfully.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Job, [ValidateRange(1, 3600)][int]$TimeoutSeconds = 120)
    try {
        $completed = Wait-Job -Job $Job -Timeout $TimeoutSeconds
        if (-not $completed -or $Job.State -ne 'Completed') {
            throw "Background job failed or exceeded $TimeoutSeconds seconds (state: $($Job.State))."
        }
        Receive-Job -Job $Job -ErrorAction Stop
    } finally {
        if ($Job.State -in @('Running', 'NotStarted', 'Blocked')) {
            Stop-Job -Job $Job -ErrorAction Stop
        }
        Remove-Job -Job $Job -Force -ErrorAction Stop
    }
}
