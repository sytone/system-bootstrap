#Requires -Version 7
<#
.SYNOPSIS
Applies validated, managed system settings with checked results.
.DESCRIPTION
Builds sequential steps from validated SystemSetup JSON and reports typed outcomes.
Package inventory is refreshed after installs. User profile content and replaced
Terminal originals are retained; customization and help updates require opt-in.
.PARAMETER DomainOverride
Domain used to select domain-specific package lists and customization hooks.
.PARAMETER ConfigurationPath
Existing JSON settings file. Defaults to SIMPLESETTINGS_CONFIG_FILE.
.PARAMETER ScriptsRoot
Absolute scripts root containing powershell\defaultprofile.ps1.
.PARAMETER NonInteractive
Never prompt; administrative actions require prior elevation.
.PARAMETER Preflight
Write only read-only JSON, without locks, logs or settings changes.
.PARAMETER UpgradeAll
Explicitly opt into updates of all Scoop apps, including unmanaged ones.
.PARAMETER MigrateLegacyPaths
Opt into the verified sibling scriptsrepo-to-Scripts migration.
.PARAMETER ReplaceTerminalSettings
Allow replacing Terminal settings with a link, retaining originals as a backup.
.PARAMETER JobTimeoutSeconds
Maximum wait for help-update jobs, 1 to 3600 seconds; default 120.
.EXAMPLE
.\Start-SystemSetup.ps1 -ConfigurationPath C:\Config\systemconfiguration.json -ScriptsRoot C:\Scripts -Preflight
.NOTES
Preflight is read-only; it is not a simulated package inventory or full plan/apply engine.
Use -Verbose or SYSTEM_LOGGING_LEVEL=VERBOSE for captured command diagnostics.
Exit codes: 0 success/skipped, 1 execution failure, 2 validation/preflight/lock failure.
#>
[CmdletBinding()]
param(
    [string]$DomainOverride = '',
    [string]$ConfigurationPath = $env:SIMPLESETTINGS_CONFIG_FILE,
    [string]$ScriptsRoot = $env:SYSTEM_SCRIPTS_ROOT,
    [switch]$NonInteractive,
    [switch]$Preflight,
    [switch]$UpgradeAll,
    [switch]$MigrateLegacyPaths,
    [switch]$ReplaceTerminalSettings,
    [ValidateRange(1, 3600)][int]$JobTimeoutSeconds = 120
)

. "$PSScriptRoot\CommonLibrary.ps1"
. "$PSScriptRoot\SetupLibrary.ps1"
$ErrorActionPreference = 'Stop'
$applyLock = $null
if (Get-LoggingVerbose) {
    $VerbosePreference = 'Continue'
}

try {
    $configuration = Get-BootstrapConfiguration -ConfigurationPath $ConfigurationPath -ScriptsRoot $ScriptsRoot -DomainOverride $DomainOverride -NonInteractive:$NonInteractive -MigrateLegacyPaths:$MigrateLegacyPaths
    foreach ($name in @('UpgradeAll', 'MigrateLegacyPaths', 'ReplaceTerminalSettings')) {
        if ($PSBoundParameters.ContainsKey($name)) {
            $configuration.Flags[$name] = [bool]$PSBoundParameters[$name]
        }
    }
    $plan = Get-BootstrapPlan -Configuration $configuration -Phase Setup
    if ($Preflight) {
        $plan | ConvertTo-Json -Depth 20
        exit $(if ($plan.Ready) {
                0
            } else {
                2
            })
    }
    if (-not $plan.Ready) {
        throw ($plan.Errors -join '; ')
    }
    $applyLock = Enter-BootstrapLock
    $logDirectory = New-BootstrapLogDirectory -Phase setup
} catch {
    Write-Error $_ -ErrorAction Continue
    if ($applyLock) {
        $applyLock.Dispose()
    }
    exit 2
}

try {
    $steps = Get-SystemSetupStep -Configuration $configuration -ProfilePath $PROFILE -JobTimeoutSeconds $JobTimeoutSeconds
    $outcome = Start-StepExecution -Steps $steps -LogDirectory $logDirectory -Phase 'Setup | managed settings'
    Write-Host "Run logs: $logDirectory"
    exit $outcome.ExitCode
} catch {
    Write-Error $_ -ErrorAction Continue
    exit 1
} finally {
    $applyLock.Dispose()
}
