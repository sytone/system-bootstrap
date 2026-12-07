# Definitions only. Importing this file never applies settings.

function Get-WinGetInstalledId {
    <#
    .SYNOPSIS
    Returns exact installed WinGet IDs from a temporary JSON export.
    .DESCRIPTION
    Avoids parsing localized table output. An incomplete inventory fails closed;
    the uniquely named export is removed in finally.
    .PARAMETER Source
    Optional existing WinGet source name. Omit to preserve all-sources inventory.
    .EXAMPLE
    Get-WinGetInstalledId
    .OUTPUTS
    System.String package identifiers.
    #>
    [CmdletBinding()]
    param(
        [ValidateNotNullOrEmpty()]
        [ValidateScript({ -not [string]::IsNullOrWhiteSpace($_) })]
        [string]$Source
    )
    # winget export supplies exact IDs without parsing localized list output.
    $path = Join-Path ([IO.Path]::GetTempPath()) ("bootstrap-winget-$([guid]::NewGuid().ToString('N')).json")
    try {
        $arguments = @('export', '--output', $path, '--accept-source-agreements', '--disable-interactivity')
        if ($PSBoundParameters.ContainsKey('Source')) {
            $arguments += @('--source', $Source)
        }
        $null = Invoke-CheckedCommand winget $arguments
        $inventory = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $inventory.Sources) {
            throw 'WinGet export did not contain Sources; refusing an uncertain installation inventory.'
        }
        foreach ($inventorySource in $inventory.Sources) {
            foreach ($package in $inventorySource.Packages) {
                if ([string]::IsNullOrWhiteSpace($package.PackageIdentifier)) {
                    throw 'Invalid WinGet inventory package.'
                }
                $package.PackageIdentifier
            }
        }
    } finally {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -ErrorAction Stop
        }
    }
}

function Invoke-ManagedPackage {
    <#
    .SYNOPSIS
    Installs missing managed apps and applies the explicit Scoop upgrade policy.
    .DESCRIPTION
    Refreshes inventory after every install and verifies the exact ID is present.
    Only managed Scoop apps are upgraded unless UpgradeAll was explicitly enabled.
    WinGet is install-only here; it never uses fuzzy search or upgrades all apps.
    An optional SystemSetup.WinGetSource selects the same source for inventory
    and installs, without adding/removing sources or changing security settings.
    .PARAMETER Configuration
    Validated settings with deduplicated ScoopApps and WinGetApps lists.
    .EXAMPLE
    Invoke-ManagedPackage -Configuration $configuration
    .OUTPUTS
    Captured command diagnostics for the step executor.
    #>
    [CmdletBinding()]
    param($Configuration)
    $installed = @((Invoke-CheckedCommand scoop @('export') | ConvertFrom-Json -ErrorAction Stop).apps.Name)
    foreach ($app in $Configuration.ScoopApps) {
        $id = ($app -split '/')[-1]
        if ($installed -notcontains $id) {
            Invoke-CheckedCommand scoop @('install', $app)
            # Refresh after mutation, not one stale inventory across overlapping lists.
            $installed = @((Invoke-CheckedCommand scoop @('export') | ConvertFrom-Json -ErrorAction Stop).apps.Name)
            if ($installed -notcontains $id) {
                throw "Scoop reported success but '$id' is absent from inventory."
            }
        }
    }
    $managedIds = @($Configuration.ScoopApps | ForEach-Object { ($_ -split '/')[-1] })
    foreach ($status in @(Invoke-CheckedCommand scoop @('status', '--local'))) {
        if ([string]::IsNullOrWhiteSpace($status.Name)) {
            continue
        }
        if ($Configuration.Flags.UpgradeAll -or $managedIds -contains $status.Name) {
            Invoke-CheckedCommand scoop @('update', $status.Name)
        }
    }
    # Never install by fuzzy query or repeat installation of an already installed exact ID.
    if ($Configuration.WinGetApps.Count) {
        $inventoryParameters = @{}
        $sourceArguments = @()
        if ($null -ne $Configuration.Settings.WinGetSource) {
            $inventoryParameters.Source = $Configuration.Settings.WinGetSource
            $sourceArguments = @('--source', $Configuration.Settings.WinGetSource)
        }
        # Inventory and installation must use the same explicit source policy.
        # Absence preserves WinGet's existing all-sources behavior.
        $wingetInstalled = @(Get-WinGetInstalledId @inventoryParameters)
        foreach ($app in $Configuration.WinGetApps) {
            if ($wingetInstalled -notcontains $app) {
                $arguments = @('install', '--id', $app, '--exact', '--silent', '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity') + $sourceArguments
                Invoke-CheckedCommand winget $arguments -SuccessExitCode @(0, 3010)
                $wingetInstalled = @(Get-WinGetInstalledId @inventoryParameters)
                if ($wingetInstalled -notcontains $app) {
                    throw "WinGet reported success but '$app' is absent from inventory."
                }
            }
        }
    }
}

function Invoke-SetupCustomization {
    <#
    .SYNOPSIS
    Runs an explicitly opted-in hook in a checked, isolated child process.
    .PARAMETER Path
    Hook script. A missing hook is ignored.
    .PARAMETER Administrator
    Dispatch through gsudo using the existing elevation policy.
    .PARAMETER NonInteractive
    Administrative hooks require prior elevation; never request unattended UAC.
    .EXAMPLE
    Invoke-SetupCustomization -Path C:\Scripts\powershell\CoreFunctions\Start-SystemSetup-local.ps1
    .OUTPUTS
    Captured child diagnostics.
    .NOTES
    Hooks must propagate their own native failures through nonzero exit codes.
    #>
    [CmdletBinding()]
    param([string]$Path, [switch]$Administrator, [switch]$NonInteractive)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return
    }
    # A child process gives hooks a definite exit code and isolates exit/location changes.
    # Explicitly opt-in to hooks in configuration; they must return a nonzero code on failure.
    $command = @"
`$ErrorActionPreference = 'Stop'
`$global:LASTEXITCODE = 0
try {
    & '$($Path.Replace("'", "''"))'
    if (`$LASTEXITCODE) { exit `$LASTEXITCODE }
    exit 0
} catch {
    Write-Error `$_ -ErrorAction Continue
    exit 1
}
"@
    $arguments = @('-NoProfile', '-NoLogo', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', $command)
    if ($Administrator) {
        if ($NonInteractive -and -not (Test-BootstrapAdministrator)) {
            throw "Administrative hook '$Path' requires prior elevation in noninteractive mode."
        }
        Invoke-CheckedCommand gsudo (@('pwsh.exe') + $arguments)
    } else {
        Invoke-CheckedCommand pwsh.exe $arguments
    }
}

function Get-SystemSetupStep {
    <#
    .SYNOPSIS
    Builds bounded setup steps; constructing them does not execute actions.
    .DESCRIPTION
    Returns ordered definitions sharing explicit configuration state. Actions
    verify outcomes and return one typed result. The caller owns locking/logging.
    .PARAMETER Configuration
    Validated desired state from Get-BootstrapConfiguration.
    .PARAMETER ProfilePath
    Current-user profile to update without replacing unrelated user content.
    .PARAMETER JobTimeoutSeconds
    Help job timeout. Jobs are observed and removed before the step returns.
    .EXAMPLE
    Get-SystemSetupStep -Configuration $configuration -ProfilePath $PROFILE
    .OUTPUTS
    Bootstrap step definitions.
    #>
    [CmdletBinding()]
    param($Configuration, [string]$ProfilePath, [int]$JobTimeoutSeconds = 120)
    # Explicit context is shared by steps, not dynamic modules or global variables.
    $state = @{
        Configuration = $Configuration
        ProfilePath   = $ProfilePath
        JobTimeout    = $JobTimeoutSeconds
    }
    $steps = @()
    $steps += New-BootstrapStep 'scripts_root' 'Prepare scripts root' {
        param($state)
        $config = $state.Configuration
        if ($config.Flags.MigrateLegacyPaths) {
            $legacy = Join-Path $env:USERPROFILE 'scriptsrepo'
            $target = Join-Path $env:USERPROFILE 'Scripts'
            if ($config.Root -notin @($legacy, $target)) {
                throw 'Legacy migration is only supported for USERPROFILE\scriptsrepo -> USERPROFILE\Scripts; custom roots are never migrated.'
            }
            $source = Get-Item -LiteralPath $legacy -Force -ErrorAction SilentlyContinue
            if ($source -and -not $source.LinkType) {
                Move-BootstrapLegacyRoot -LegacyPath $legacy -TargetPath $target
                if ($config.ConfigurationPath.StartsWith($legacy + '\', [StringComparison]::OrdinalIgnoreCase)) {
                    $config.ConfigurationPath = Join-Path $target $config.ConfigurationPath.Substring($legacy.Length + 1)
                }
                $config.Root = $target
            } elseif ($config.Root -eq $legacy) {
                throw 'Legacy root is not a real directory to migrate; select the canonical root explicitly.'
            }
        }
        if ($config.Flags.SYSTEM_GIT_ENABLED) {
            if (-not (Test-Path -LiteralPath $config.Root)) {
                Invoke-CheckedCommand git @('clone', '--', $env:SYSTEM_GIT_REPO, $config.Root)
            } else {
                $dirty = @(Invoke-CheckedCommand git @('-C', $config.Root, 'status', '--porcelain'))
                if ($dirty.Count) {
                    throw 'Scripts repository has local edits; refusing git pull.'
                }
                $origin = Invoke-CheckedCommand git @('-C', $config.Root, 'remote', 'get-url', 'origin')
                if ("$origin".Trim() -ne $env:SYSTEM_GIT_REPO.Trim()) {
                    throw 'Scripts repository origin does not match SYSTEM_GIT_REPO.'
                }
                Invoke-CheckedCommand git @('-C', $config.Root, 'pull', '--ff-only')
            }
        }
        if (-not (Test-Path -LiteralPath (Join-Path $config.Root 'powershell\defaultprofile.ps1') -PathType Leaf)) {
            throw 'Validated scripts root must contain powershell\defaultprofile.ps1.'
        }
        # No Machine-scope migration or implicit persistence. Use canonical process paths.
        $env:SYSTEM_SCRIPTS_ROOT = $config.Root
        $env:SCRIPTS = $config.Root
        $env:SIMPLESETTINGS_CONFIG_FILE = $config.ConfigurationPath
        New-StepResult -Message 'Scripts root verified' -Details $config.Root
    } -Context $state
    $steps += New-BootstrapStep 'profile' 'Update managed profile block' {
        param($state)
        Set-BootstrapProfile -Path $state.ProfilePath -ScriptsRoot $state.Configuration.Root
        New-StepResult -Message 'User profile preserved; managed loader block updated'
    } -Context $state
    $steps += New-BootstrapStep 'offline' 'Make scripts available offline' {
        param($state)
        if ($state.Configuration.Flags.SYSTEM_GIT_ENABLED -or (-not $env:OneDriveConsumer -and -not $env:OneDriveCommercial)) {
            New-StepResult -Status Skipped -Message 'No OneDrive pinning required'
        } else {
            $root = $state.Configuration.Root
            $insideOneDrive = $false
            foreach ($drive in @($env:OneDriveConsumer, $env:OneDriveCommercial) | Where-Object { $_ }) {
                if ($root.StartsWith($drive.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
                    $insideOneDrive = $true
                }
            }
            if ($insideOneDrive) {
                Invoke-CheckedCommand attrib @('-U', '+P', (Join-Path $root '*'), '/S', '/D')
            }
            New-StepResult -Message 'Configured scripts root pinning checked'
        }
    } -Context $state
    $steps += New-BootstrapStep 'scoop_configuration' 'Configure Scoop and buckets' {
        param($state)
        foreach ($property in $state.Configuration.Settings.ScoopConfiguration.PSObject.Properties) {
            $desired = Test-ValueIsTrue $property.Value
            $current = @(Invoke-CheckedCommand scoop @('config', $property.Name))
            if ($current.Count -ne 1 -or [string]::IsNullOrWhiteSpace([string]$current[0])) {
                throw "Invalid Boolean response from Scoop config '$($property.Name)': expected one value."
            }
            # Scoop reports an absent setting as successful human text, not a
            # Boolean. Match only the exact response for THIS key; absence never
            # implies a default, even when the configured desired value is false.
            $isUnset = [string]$current[0] -ceq "'$($property.Name)' is not set"
            if ($isUnset -or (Test-ValueIsTrue $current[0]) -ne $desired) {
                Invoke-CheckedCommand scoop @('config', $property.Name, "$desired".ToLowerInvariant())
            }
        }
        Invoke-CheckedCommand scoop @('update')
        $installed = @((Invoke-CheckedCommand scoop @('bucket', 'list')).Name)
        foreach ($bucket in $state.Configuration.Settings.DefaultScoopBuckets) {
            if ($installed -notcontains $bucket[0]) {
                $arguments = @('bucket', 'add', $bucket[0])
                if ($bucket[1]) {
                    $arguments += $bucket[1]
                }
                Invoke-CheckedCommand scoop $arguments
                $installed += $bucket[0]
            }
        }
        New-StepResult -Message 'Scoop settings and exact bucket membership checked'
    } -Context $state
    $steps += New-BootstrapStep 'managed_packages' 'Install/update managed packages' {
        param($state)
        Invoke-ManagedPackage -Configuration $state.Configuration
        New-StepResult -Message 'Managed package policy applied'
    } -Context $state
    $steps += New-BootstrapStep 'tools_link' 'Verify tools PowerShell mapping' {
        param($state)
        $tools = $state.Configuration.Paths.ToolsPath
        $null = New-Item -ItemType Directory -Path $tools -Force -ErrorAction Stop
        $pwsh = Get-Command pwsh.exe -ErrorAction Stop
        Set-BootstrapLink -Path (Join-Path $tools 'pwsh') -Target (Split-Path $pwsh.Source -Parent)
        New-StepResult -Message 'Tools mapping verified (existing mismatched paths are not removed)'
    } -Context $state
    $steps += New-BootstrapStep 'git_configuration' 'Configure Git' {
        param($state)
        foreach ($property in $state.Configuration.Settings.gitConfiguration.PSObject.Properties) {
            Invoke-CheckedCommand git @('config', '--global', $property.Name, [string]$property.Value)
        }
        New-StepResult -Message 'Git configuration checked'
    } -Context $state
    $steps += New-BootstrapStep 'local_gallery' 'Configure local PS Gallery' {
        param($state)
        if (-not $state.Configuration.Flags.SYSTEM_USE_LOCAL_PSGALLERY) {
            New-StepResult -Status Skipped -Message 'Local gallery disabled'
        } else {
            foreach ($name in @('Register-LocalPSRepository.ps1', 'Install-AllLocalScripts.ps1')) {
                Invoke-SetupCustomization -Path (Join-Path $state.Configuration.Paths.localPSGallerySourcePath "management\$name") -NonInteractive:$state.Configuration.NonInteractive
            }
            New-StepResult -Message 'Local gallery management scripts checked'
        }
    } -Context $state
    $steps += New-BootstrapStep 'administrative_settings' 'Apply administrative settings' {
        param($state)
        $config = $state.Configuration
        $settings = $config.Settings
        if (-not $settings.registryChanges -and -not $settings.scoopRegistryFiles -and -not $settings.windowsFeatures) {
            New-StepResult -Status Skipped -Message 'No administrative settings requested'
        } else {
            $cacheEnabled = $false
            try {
                if ($config.Flags.EnableElevationCache) {
                    $cacheEnabled = $true
                    Invoke-CheckedCommand gsudo @('cache', 'on')
                }
                foreach ($change in $settings.registryChanges) {
                    # Pass data through encoded JSON, not interpolated command text.
                    $json = $change | ConvertTo-Json -Compress -Depth 10
                    $data = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
                    $command = @"
`$ErrorActionPreference = 'Stop'
`$change = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$data')) | ConvertFrom-Json
if (`$change.RegistryKeyPath.StartsWith('HKCR:')) {
    New-PSDrive -Name HKCR -PSProvider Registry -Root HKEY_CLASSES_ROOT | Out-Null
}
New-Item -Path `$change.RegistryKeyPath -Force | Out-Null
New-ItemProperty -Path `$change.RegistryKeyPath -Name `$change.RegistryItemName -PropertyType `$change.RegistryItemType -Value `$change.RegistryItemValue -Force | Out-Null
`$key = Get-Item -LiteralPath `$change.RegistryKeyPath
`$actual = `$key.GetValue(`$change.RegistryItemName, `$null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
if ((`$actual | ConvertTo-Json -Compress) -ne (`$change.RegistryItemValue | ConvertTo-Json -Compress)) {
    throw 'Registry verification failed'
}
"@
                    Invoke-CheckedCommand gsudo @('pwsh.exe', '-NoProfile', '-NonInteractive', '-Command', $command)
                }
                foreach ($file in $settings.scoopRegistryFiles) {
                    $path = Join-Path $env:USERPROFILE "scoop\apps\$($file.RegistryFile)"
                    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                        throw "Registry import file missing: '$path'."
                    }
                    Invoke-CheckedCommand gsudo @('reg.exe', 'import', $path)
                }
                foreach ($feature in $settings.windowsFeatures) {
                    # Feature names were validated before this child source is built.
                    $command = @"
`$ErrorActionPreference = 'Stop'
`$featureState = Get-WindowsOptionalFeature -Online -FeatureName '$feature'
if (`$featureState.State -ne 'Enabled') {
    Enable-WindowsOptionalFeature -Online -FeatureName '$feature' -All -NoRestart | Out-Null
}
if ((Get-WindowsOptionalFeature -Online -FeatureName '$feature').State -notin @('Enabled', 'EnablePending')) {
    throw 'Feature verification failed'
}
"@
                    Invoke-CheckedCommand gsudo @('pwsh.exe', '-NoProfile', '-NonInteractive', '-Command', $command)
                }
                New-StepResult -Message 'Administrative commands completed and checked'
            } finally {
                # Release only the elevation cache this step enabled, even on failure.
                if ($cacheEnabled) {
                    Invoke-CheckedCommand gsudo @('cache', 'off') | Out-Null
                }
            }
        }
    } -Context $state
    $steps += New-BootstrapStep 'terminal_settings' 'Configure Windows Terminal settings' {
        param($state)
        $config = $state.Configuration
        $path = Join-Path $env:USERPROFILE 'scoop\persist\windows-terminal\settings'
        if (-not $config.Paths.windowsTerminalSettingsPath -or -not (Test-Path -LiteralPath (Split-Path $path -Parent))) {
            New-StepResult -Status Skipped -Message 'No Scoop Windows Terminal settings to link'
        } else {
            Set-BootstrapLink -Path $path -Target $config.Paths.windowsTerminalSettingsPath -LinkType SymbolicLink -Replace:$config.Flags.ReplaceTerminalSettings
            New-StepResult -Message 'Terminal link verified; replacement originals retained as sibling backups'
        }
    } -Context $state
    $steps += New-BootstrapStep 'folders' 'Ensure script folders' {
        param($state)
        foreach ($name in @('CoreFunctions', 'CoreModulesAuto', 'CoreModulesManual')) {
            $null = New-Item -ItemType Directory -Path (Join-Path $state.Configuration.Root "powershell\$name") -Force -ErrorAction Stop
        }
        New-StepResult -Message 'Expected script folders ensured'
    } -Context $state
    $steps += New-BootstrapStep 'customization' 'Run opted-in customization hooks' {
        param($state)
        $config = $state.Configuration
        if (-not $config.Flags.RunCustomization) {
            New-StepResult -Status Skipped -Message 'Customization hooks disabled (RunCustomization opt-in required)'
        } else {
            $root = Join-Path $config.Root 'powershell\CoreFunctions'
            foreach ($suffix in @('local', $config.Domain, $env:COMPUTERNAME) | Where-Object { $_ } | Select-Object -Unique) {
                Invoke-SetupCustomization -Path (Join-Path $root "Start-SystemSetup-$suffix.ps1") -NonInteractive:$config.NonInteractive
                Invoke-SetupCustomization -Path (Join-Path $root "Start-SystemSetupAdmin-$suffix.ps1") -Administrator -NonInteractive:$config.NonInteractive
            }
            New-StepResult -Message 'Opted-in customization child exit codes checked'
        }
    } -Context $state
    $steps += New-BootstrapStep 'update_help' 'Update PowerShell help (bounded)' {
        param($state)
        if (-not $state.Configuration.Flags.UpdateHelp) {
            New-StepResult -Status Skipped -Message 'Help updates disabled (UpdateHelp opt-in required)'
        } else {
            # Do not leave an unobserved job running after success/failure.
            $job = Start-Job -ScriptBlock {
                $ErrorActionPreference = 'Stop'
                Update-Help -Scope CurrentUser -ErrorAction Stop
            }
            Complete-BootstrapJob -Job $job -TimeoutSeconds $state.JobTimeout
            New-StepResult -Message 'Help update completed; job removed'
        }
    } -Context $state
    return $steps
}
