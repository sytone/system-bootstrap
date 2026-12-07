#Requires -PSEdition Desktop
<#
.SYNOPSIS
Prepares package managers and PowerShell 7, then optionally dispatches setup.
.DESCRIPTION
Run in Windows PowerShell Desktop. Configuration and prerequisites are validated
before acquiring the apply lock. Each bounded action returns a checked result;
a failed action blocks all later actions instead of continuing partial setup.
.PARAMETER ConfigurationPath
Existing SystemSetup JSON file. Defaults to SIMPLESETTINGS_CONFIG_FILE.
.PARAMETER ScriptsRoot
Absolute scripts root. Defaults to SYSTEM_SCRIPTS_ROOT or USERPROFILE\Scripts.
.PARAMETER NonInteractive
Never prompt. Setup dispatch requires SYSTEM_AUTO_RUN_SETUP=TRUE.
.PARAMETER Preflight
Return only read-only JSON; no installation, lock, logs or environment writes.
.EXAMPLE
powershell.exe -NoProfile -File .\Start-SystemBootstrap.ps1 -Preflight -NonInteractive
.NOTES
Default console output shows phase, numbered outcomes, elapsed time and summary.
Use -Verbose or SYSTEM_LOGGING_LEVEL=VERBOSE for captured diagnostics.
Exit codes: 0 success/skipped, 1 execution failure, 2 validation/preflight/lock failure.
#>
[CmdletBinding()]
param(
    [string]$ConfigurationPath = $env:SIMPLESETTINGS_CONFIG_FILE,
    [string]$ScriptsRoot = $env:SYSTEM_SCRIPTS_ROOT,
    [switch]$NonInteractive,
    [switch]$Preflight
)

. $PSScriptRoot\CommonLibrary.ps1
$ErrorActionPreference = 'Stop'
$applyLock = $null
if (Get-LoggingVerbose) {
    $VerbosePreference = 'Continue'
}
try {
    $configuration = Get-BootstrapConfiguration -ConfigurationPath $ConfigurationPath -ScriptsRoot $ScriptsRoot -NonInteractive:$NonInteractive
    $plan = Get-BootstrapPlan -Configuration $configuration -Phase Bootstrap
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
    $logDirectory = New-BootstrapLogDirectory -Phase bootstrap
    $env:SYSTEM_SCRIPTS_ROOT = $configuration.Root
    $env:SIMPLESETTINGS_CONFIG_FILE = $configuration.ConfigurationPath
} catch {
    Write-Error $_ -ErrorAction Continue
    if ($applyLock) {
        $applyLock.Dispose()
    }
    exit 2
}

try {

    # These helpers consume the inventory captured by earlier steps in this process.
    function Get-ScoopApp {
        <#
        .SYNOPSIS
        Finds an exact app in the current bootstrap's captured Scoop inventory.
        .PARAMETER Name
        Exact Scoop application name.
        .EXAMPLE
        Get-ScoopApp -Name git
        .OUTPUTS
        Scoop inventory app object, or no output if absent.
        #>
        [CmdletBinding()]
        param([string]$Name)
        $scoopConfiguration = ($env:SYSTEM_STEP_GET_SCOOP_CONFIGURATION | ConvertFrom-Json)
        return $scoopConfiguration.apps | Where-Object { $_.Name -eq $Name }
    }

    function Update-ScoopApp {
        <#
        .SYNOPSIS
        Updates an app only when the captured Scoop status reports an update.
        .PARAMETER Name
        Exact Scoop application name.
        .EXAMPLE
        Update-ScoopApp -Name git
        .OUTPUTS
        Captured update diagnostics, or an empty string if no update is reported.
        #>
        [CmdletBinding()]
        param([string]$Name)
        if (((Test-Path 'env:SYSTEM_STEP_GET_SCOOP_STATUS') -eq $false) -or ($null -eq $env:SYSTEM_STEP_GET_SCOOP_STATUS) -or ($env:SYSTEM_STEP_GET_SCOOP_STATUS -eq '')) {
            return
        }
        $scoopStatus = ($env:SYSTEM_STEP_GET_SCOOP_STATUS | ConvertFrom-Json)
        $result = ''
        $app = $scoopStatus | Where-Object { $_.Name -eq $Name }
        if ($app) {
            Write-Verbose "Updating $Name to '$($app.'Latest Version')'"
            $result += Invoke-CheckedCommand scoop @('update', $Name)
        }
        return $result
    }

    function Install-ScoopApp {
        <#
        .SYNOPSIS
        Installs an exact Scoop application and returns checked diagnostics.
        .PARAMETER Name
        Exact Scoop application name.
        .EXAMPLE
        Install-ScoopApp -Name git
        .OUTPUTS
        Captured command output.
        #>
        [CmdletBinding()]
        param([string]$Name)
        Invoke-CheckedCommand scoop @('install', $Name)
    }

    function Get-ScoopAppVersion {
        <#
        .SYNOPSIS
        Returns an exact app's installed version from Scoop's structured list.
        .PARAMETER Name
        Exact Scoop application name.
        .EXAMPLE
        Get-ScoopAppVersion -Name pwsh
        .OUTPUTS
        Version value, or no output if absent.
        #>
        [CmdletBinding()]
        param([string]$Name)
        $scoopVersions = Invoke-CheckedCommand scoop @('list')
        if (($scoopVersions | Where-Object { $_.Name -eq $Name })) {
            return $(($scoopVersions | Where-Object { $_.Name -eq $Name }).Version)
        }
    }

    function Get-ScoopAppLatestVersion {
        <#
        .SYNOPSIS
        Returns an app's pending version from this bootstrap's captured status.
        .PARAMETER Name
        Exact Scoop application name.
        .EXAMPLE
        Get-ScoopAppLatestVersion -Name pwsh
        .OUTPUTS
        Latest version value, or an empty string when no update is reported.
        #>
        [CmdletBinding()]
        param([string]$Name)
        if (((Test-Path 'env:SYSTEM_STEP_GET_SCOOP_STATUS') -eq $false) -or ($null -eq $env:SYSTEM_STEP_GET_SCOOP_STATUS) -or ($env:SYSTEM_STEP_GET_SCOOP_STATUS -eq '')) {
            return ''
        }
        $scoopStatus = ($env:SYSTEM_STEP_GET_SCOOP_STATUS | ConvertFrom-Json)
        if (($scoopStatus | Where-Object { $_.Name -eq $Name })) {
            return $(($scoopStatus | Where-Object { $_.Name -eq $Name }).'Latest Version')
        }

        return ''
    }

    Write-Verbose "Scripts root: $env:SYSTEM_SCRIPTS_ROOT"
    Write-Verbose "Configuration: $env:SIMPLESETTINGS_CONFIG_FILE"
    Write-Verbose "Auto setup: $($configuration.Flags.SYSTEM_AUTO_RUN_SETUP); skip DSC: $($configuration.Flags.SYSTEM_SKIP_WINGET_DSC)"

    $currentExecutionPolicy = Get-ExecutionPolicy

    if ($currentExecutionPolicy -in @('Restricted', 'AllSigned')) {
        throw "Execution policy '$currentExecutionPolicy' prevents unsigned bootstrap scripts. Choose an appropriate process policy explicitly."
    }
    $steps = @()

    $steps += New-BootstrapStep 'install_scoop' 'Install Scoop' {
        if ($null -eq (Get-Command -Name scoop -ErrorAction SilentlyContinue)) {
            $installer = (Invoke-WebRequest -Uri 'https://get.scoop.sh' -UseBasicParsing -ErrorAction Stop).Content
            $global:LASTEXITCODE = 0
            # Keep shim host diagnostics in the step log, not the default console.
            & ([scriptblock]::Create($installer)) 6>&1
            if ($LASTEXITCODE -ne 0) {
                throw "Scoop installer exited with code $LASTEXITCODE."
            }
            if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
                throw 'Scoop installer completed without an available scoop command.'
            }
            New-StepResult -Message 'Scoop installed'
        } else {
            New-StepResult -Status Skipped -Message 'Scoop already installed'
        }
    }

    $updateScoopStep = New-BootstrapStep 'update_scoop' 'Update Scoop' {
        $output = Invoke-CheckedCommand scoop @('update')
        New-StepResult -Message 'Scoop updated' -Details $output
    }

    $getScoopConfigurationStep = New-BootstrapStep 'get_scoop_configuration' 'Get Scoop configuration' {
        $scoopConfiguration = (Invoke-CheckedCommand scoop @('export') | ConvertFrom-Json -ErrorAction Stop)
        New-StepResult -Message 'Scoop configuration retrieved' -Details $scoopConfiguration
    }

    $steps += $getScoopConfigurationStep

    $getScoopStatusStep = New-BootstrapStep 'get_scoop_status' 'Get Scoop status' {
        $scoopStatus = Invoke-CheckedCommand scoop @('status', '--local')
        New-StepResult -Message 'Scoop status retrieved' -Details $scoopStatus
    }

    # Fresh Scoop cannot update itself or report status without Git. Export is
    # safe first and supplies the inventory used by Get-ScoopApp below.
    $steps += New-BootstrapStep 'check_git' 'Check for Git' {
        if ($null -eq (Get-ScoopApp -Name 'git')) {
            $result = Install-ScoopApp -Name 'git'
            New-StepResult -Message 'Git installed' -Details $result
        } else {
            New-StepResult -Status Skipped -Message 'Git already installed; updates checked after Scoop refresh'
        }
    }

    $steps += $updateScoopStep
    $steps += $getScoopStatusStep

    # Keep the existing managed Git upgrade policy, using this run's fresh
    # status rather than stale process-local status from a previous execution.
    $steps += New-BootstrapStep 'update_git' 'Update managed Git' {
        if (Get-ScoopAppLatestVersion -Name 'git') {
            $result = Update-ScoopApp -Name 'git'
            New-StepResult -Message 'Git updated' -Details $result
        } else {
            New-StepResult -Status Skipped -Message 'Git up to date'
        }
    }

    $steps += New-BootstrapStep 'set_git_config' 'Set Git configuration' {
        Invoke-CheckedCommand git @('config', '--global', 'credential.helper', 'manager')
        Invoke-CheckedCommand git @('config', '--global', 'credential.helperselector.selected', 'manager')
        New-StepResult -Message 'Git configuration set'
    }

    $steps += New-BootstrapStep 'add_scoop_buckets' 'Add Scoop buckets' {
        $buckets = @('main', 'extras')

        $installedBuckets = @((Invoke-CheckedCommand scoop @('bucket', 'list')).Name)
        foreach ($bucket in $buckets) {
            if ($installedBuckets -notcontains $bucket) {
                Invoke-CheckedCommand scoop @('bucket', 'add', $bucket)
                $installedBuckets += $bucket
            }

        }
        New-StepResult -Message "Scoop buckets checked ($($buckets -join ', '))" -Details $buckets
    }

    # Run Scoop updates and get status/config again.
    $steps += $updateScoopStep
    $steps += $getScoopConfigurationStep
    $steps += $getScoopStatusStep

    $steps += New-BootstrapStep 'check_gsudo' 'Check for gsudo' {
        if ($null -eq (Get-ScoopApp -Name 'gsudo')) {
            $result = Install-ScoopApp -Name 'gsudo'
            New-StepResult -Message 'gsudo installed' -Details $result
        } else {
            $result = Update-ScoopApp -Name 'gsudo'
            New-StepResult -Message 'gsudo already installed' -Details $result
        }
    }

    $steps += New-BootstrapStep 'check_pwsh' 'Check for PowerShell Core' {
        $runningInPowerShell = $host.Version.Major -le 5
        if ($runningInPowerShell) {

            if ($null -eq (Get-ScoopApp -Name 'pwsh')) {
                $result = Install-ScoopApp -Name 'pwsh'
                New-StepResult -Message 'PowerShell Core installed' -Details $result
            } else {
                $updateVersion = Get-ScoopAppLatestVersion -Name 'pwsh'
                if ($updateVersion -ne '') {
                    if ($NonInteractive -and @(Get-Process -Name pwsh -ErrorAction SilentlyContinue).Count) {
                        return (New-StepResult -Status Skipped -Message 'PowerShell update skipped: active pwsh process (no unattended wait)')
                    }
                    $retryCount = 0
                    $attemptInstall = $true
                    while ((Get-Process -Name pwsh -ErrorAction SilentlyContinue).count -gt 0) {
                        if ($retryCount -gt 5) {
                            # Keep the existing bounded wait; never stop another user's process.
                            $attemptInstall = $false
                            break
                        }
                        Write-Verbose "Waiting for PowerShell process to stop ($retryCount/6)"
                        Start-Sleep -Seconds 5
                        $retryCount++
                    }
                    if ($attemptInstall) {
                        $result = Update-ScoopApp -Name 'pwsh'
                        return (New-StepResult -Message 'PowerShell Core updated' -Details $result)
                    } else {
                        return (New-StepResult -Status Skipped -Message 'PowerShell Core update skipped: process still running')

                    }
                }
                New-StepResult -Status Skipped -Message 'PowerShell Core up to date'
            }
        } else {
            New-StepResult -Status Failed -Message 'Run bootstrap in Windows PowerShell Desktop, not PowerShell Core.' -ExitCode 1
        }
    }

    $steps += New-BootstrapStep 'check_winget' 'Check for WinGet' {
        if ($null -eq (Get-PackageProvider -Name Nuget -ErrorAction SilentlyContinue)) {
            Install-PackageProvider -Name NuGet -Force -Scope CurrentUser -Confirm:$false
        }

        if ((Get-PSRepository -Name PSGallery).InstallationPolicy -ne 'Trusted') {
            Set-PSRepository -Name "PSGallery" -InstallationPolicy Trusted
        }

        $pwsh7Cmd = Get-Command 'pwsh.exe' -ErrorAction SilentlyContinue
        $pwsh7Exe = $pwsh7Cmd.Path

        Write-Verbose 'Checking Microsoft.WinGet.Client'
        $clientCommand = @'
$ErrorActionPreference = 'Stop'
if ($null -eq (Get-Module -Name 'Microsoft.WinGet.Client' -All -ListAvailable)) {
    Install-Module Microsoft.WinGet.Client -Scope CurrentUser -Force
}
'@
        $clientResult = Invoke-CheckedCommand $pwsh7Exe @(
            '-ExecutionPolicy', 'Bypass', '-NoProfile', '-NoLogo', '-NonInteractive',
            '-Command', $clientCommand
        )
        Write-Verbose 'Checking Microsoft.WinGet.Configuration'
        $configurationCommand = @'
$ErrorActionPreference = 'Stop'
if ($null -eq (Get-Module -Name 'Microsoft.WinGet.Configuration' -All -ListAvailable)) {
    Install-Module Microsoft.WinGet.Configuration -Scope CurrentUser -Force
}
'@
        $configurationResult = Invoke-CheckedCommand $pwsh7Exe @(
            '-ExecutionPolicy', 'Bypass', '-NoProfile', '-NoLogo', '-NonInteractive',
            '-Command', $configurationCommand
        )
        Write-Verbose 'Checking Repair-WinGetPackageManager'
        $repairWinGetPackageManagerResult = Invoke-CheckedCommand $pwsh7Exe @(
            '-ExecutionPolicy', 'Bypass', '-NoProfile', '-NoLogo', '-NonInteractive',
            '-Command', "`$ErrorActionPreference = 'Stop'; Repair-WinGetPackageManager -Latest -Force"
        )
        New-StepResult -Message 'WinGet updated' -Details @($clientResult, $configurationResult, $repairWinGetPackageManagerResult)

    }

    $steps += New-BootstrapStep 'configure_dsc' 'Configure DSC' {
        if (-not $configuration.Flags.SYSTEM_SKIP_WINGET_DSC) {
            $baseSystemDscFile = Resolve-Path $PSScriptRoot/basesystem.dsc.yaml
            Invoke-CheckedCommand gsudo @('winget', 'configure', '-f', $baseSystemDscFile.Path, '--accept-configuration-agreements', '--disable-interactivity')
            New-StepResult -Message 'DSC configured'
        } else {
            New-StepResult -Status Skipped -Message 'DSC skipped'
        }
    }

    $steps += New-BootstrapStep 'check_required_modules' 'Check required modules' {
        $expectedPowerShellModules = @(
            'poshlog',
            'Microsoft.PowerShell.ConsoleGuiTools',
            'SimpleSettings'
        )
        $pwsh7Cmd = Get-Command 'pwsh.exe' -ErrorAction SilentlyContinue
        $pwsh7Exe = $pwsh7Cmd.Path
        $installCommands = @()

        foreach ($moduleName in $expectedPowerShellModules) {
            Write-Verbose "Checking module $moduleName"
            # Module names come from the fixed allowlist above, not configuration.
            $installCommand = @"
if (`$null -eq (Get-Module -Name '$moduleName' -All -ListAvailable)) {
    Install-Module $moduleName -Scope CurrentUser -Force
} else {
    Write-Host 'Module $moduleName is installed.'
}
"@
            $installCommands += $installCommand
            Invoke-CheckedCommand $pwsh7Exe @(
                '-ExecutionPolicy', 'Bypass', '-NoProfile', '-NoLogo', '-NonInteractive',
                '-Command', "`$ErrorActionPreference = 'Stop'; & { $installCommand }"
            )
        }
        New-StepResult -Message 'Required modules installed' -Details @($expectedPowerShellModules, $installCommands)
    }

    $steps += New-BootstrapStep 'run_setup' 'Run opted-in system setup' {
        $runSetup = $configuration.Flags.SYSTEM_AUTO_RUN_SETUP
        if ([string]::IsNullOrWhiteSpace($env:SYSTEM_AUTO_RUN_SETUP) -and -not $NonInteractive) {
            $answer = Read-Host -Prompt 'Would you like to execute the system setup? (Y/n)'
            $runSetup = $answer -eq '' -or (Test-ValueIsTrue $answer)
        }
        if (-not $runSetup) {
            return (New-StepResult -Status Skipped -Message 'System setup not requested')
        }
        $pwsh7Exe = (Get-Command pwsh.exe -ErrorAction Stop).Path
        # The child owns the next phase's lock; dispose this handle before dispatch.
        $applyLock.Dispose()
        $applyLock = $null
        $arguments = @('-ExecutionPolicy', 'Bypass', '-NoProfile', '-NoLogo', '-File', "$PSScriptRoot\Start-SystemSetup.ps1",
            '-ConfigurationPath', $configuration.ConfigurationPath, '-ScriptsRoot', $configuration.Root)
        if ($NonInteractive) {
            $arguments = @('-NonInteractive') + $arguments + @('-NonInteractive')
        }
        if ($VerbosePreference -eq 'Continue') {
            $arguments += '-Verbose'
        }
        Invoke-CheckedCommand $pwsh7Exe $arguments -ShowOutput
        New-StepResult -Message 'System setup child completed successfully'
    }
    $stepsOutcome = Start-StepExecution -Steps $steps -LogDirectory $logDirectory -Phase 'Bootstrap | package managers'
} catch {
    Write-Error $_ -ErrorAction Continue
    exit 1
} finally {
    if ($applyLock) {
        $applyLock.Dispose()
    }
}
Write-Host "Run logs: $logDirectory"
exit $stepsOutcome.ExitCode
