#Requires -Version 5.1
<#
.SYNOPSIS
Guest-only integration validation for Start-SandboxTest.ps1.
.DESCRIPTION
Refuses to provision outside the expected Windows Sandbox user and mapped payload.
Runs real bootstrap/setup children, checks their structured records, and compares
stable system state across repeated applies. Writes a final result atomically.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$inputDirectory = 'C:\SandboxInput'
$resultsDirectory = 'C:\SandboxResults'
if ([Environment]::UserName -ne 'WDAGUtilityAccount' -or
    $env:USERNAME -ne 'WDAGUtilityAccount' -or
    $env:USERPROFILE -ne 'C:\Users\WDAGUtilityAccount' -or
    -not (Test-Path -LiteralPath "$inputDirectory\sandbox-test.json" -PathType Leaf) -or
    -not (Test-Path -LiteralPath $resultsDirectory -PathType Container)) {
    throw 'Guest validation may run only as the Windows Sandbox user with the dedicated test mappings.'
}

. "$inputDirectory\SandboxTestLibrary.ps1"
$checks = [Collections.Generic.List[object]]::new()
$passes = [Collections.Generic.List[object]]::new()
$test = Get-Content -LiteralPath "$inputDirectory\sandbox-test.json" -Raw | ConvertFrom-Json
$result = [ordered]@{
    SchemaVersion = 1
    RunId         = $test.RunId
    SetupPasses   = $test.SetupPasses
    ExitCode      = 1
    Error         = $null
    Checks        = $checks
    Passes        = $passes
}

function Add-SandboxAssertion {
    [CmdletBinding()]
    param([string]$Name, [bool]$Condition, [string]$Details)

    $checks.Add([pscustomobject]@{ Name = $Name; Passed = $Condition; Details = $Details })
    if (-not $Condition) { throw "Assertion failed: $Name. $Details" }
    Write-Host "  PASS  $Name" -ForegroundColor Green
}

function Invoke-SandboxChild {
    [CmdletBinding()]
    param([string]$Executable, [string[]]$Arguments, [string]$LogPath, [int]$ExpectedExitCode = 0)

    $process = Start-Process -FilePath $Executable -ArgumentList $Arguments -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $LogPath -RedirectStandardError "$LogPath.stderr"
    $exitCode = $process.ExitCode
    if ($exitCode -ne $ExpectedExitCode) {
        throw "$Executable exited with $exitCode (expected $ExpectedExitCode). See '$LogPath'."
    }
    return $exitCode
}

function Get-SandboxState {
    [CmdletBinding()]
    param([string]$ProfilePath, [string]$Root)

    $scoopExport = (& scoop export | ConvertFrom-Json -ErrorAction Stop)
    if ($LASTEXITCODE -ne 0) { throw "Scoop inventory failed with exit code $LASTEXITCODE." }
    $apps = @($scoopExport.apps | Sort-Object Name | Select-Object Name, Version)
    foreach ($name in @('git', 'pwsh', '7zip', 'aria2', 'gsudo')) {
        Add-SandboxAssertion -Name "Installed Scoop package: $name" -Condition (@($apps | Where-Object Name -EQ $name).Count -eq 1) -Details 'Exact, deduplicated inventory entry.'
    }
    $wingetPath = Join-Path $resultsDirectory 'winget-inventory.json'
    $null = Invoke-SandboxChild -Executable 'winget.exe' -Arguments @('export', '--source', 'winget', '--output', $wingetPath,
        '--include-versions', '--accept-source-agreements', '--disable-interactivity') -LogPath "$resultsDirectory\winget-export.log"
    $wingetExport = Get-Content -LiteralPath $wingetPath -Raw | ConvertFrom-Json
    $wingetPackages = @($wingetExport.Sources | ForEach-Object { $_.Packages } | Sort-Object PackageIdentifier |
            Select-Object PackageIdentifier, Version)
    Add-SandboxAssertion -Name 'Installed WinGet package: 7zip.7zip' -Condition (@($wingetPackages |
                Where-Object PackageIdentifier -EQ '7zip.7zip').Count -eq 1) -Details 'Exact, deduplicated inventory entry.'
    $profileContent = [IO.File]::ReadAllText($ProfilePath)
    Add-SandboxAssertion -Name 'Unmanaged profile content preserved' -Condition ($profileContent.Contains('SandboxProfileMarker')) -Details $ProfilePath
    Add-SandboxAssertion -Name 'One managed profile block' -Condition (
        [regex]::Matches($profileContent, '(?m)^# BEGIN system-bootstrap managed profile\r?$').Count -eq 1 -and
        [regex]::Matches($profileContent, '(?m)^# END system-bootstrap managed profile\r?$').Count -eq 1
    ) -Details 'No duplicate loader after repeated setup.'
    $toolsLink = Get-Item -LiteralPath 'C:\SandboxWork\Tools\pwsh' -Force
    Add-SandboxAssertion -Name 'Verified tools junction' -Condition ($toolsLink.LinkType -eq 'Junction') -Details ($toolsLink.Target -join ', ')
    $gitConfig = @(& git config --global --list | Sort-Object)
    if ($LASTEXITCODE -ne 0) { throw 'Git configuration inventory failed.' }
    [ordered]@{
        Scoop              = $apps
        WinGet             = $wingetPackages
        ProfileHash        = (Get-FileHash -LiteralPath $ProfilePath -Algorithm SHA256).Hash
        ProfileBackupCount = @(Get-ChildItem -LiteralPath (Split-Path $ProfilePath -Parent) -Filter '*.bootstrap-backup-*').Count
        ToolsTarget        = @($toolsLink.Target)
        GitConfiguration   = $gitConfig
        Sources            = @(Get-ChildItem -LiteralPath $Root -Recurse -File | Sort-Object FullName | ForEach-Object {
                [pscustomobject]@{ Path = $_.FullName.Substring($Root.Length); Hash = (Get-FileHash -LiteralPath $_.FullName).Hash }
            })
    }
}

try {
    $transcript = Start-Transcript -LiteralPath "$resultsDirectory\guest.log" -Force
    @{ RunId = $test.RunId; User = $env:USERNAME; StartedUtc = [DateTime]::UtcNow.ToString('o') } |
        ConvertTo-Json | Set-Content -LiteralPath "$resultsDirectory\started.json" -Encoding utf8
    'Validating payload and preparing the clean guest' | Set-Content -LiteralPath "$resultsDirectory\progress.txt"
    if ($test.SchemaVersion -ne 1 -or $test.SetupPasses -lt 2) { throw 'Invalid Sandbox test manifest.' }
    foreach ($file in $test.Files) {
        $path = Join-Path $inputDirectory $file.Path
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $file.Sha256) {
            throw "Staged payload failed integrity verification: $($file.Path)"
        }
    }
    Add-SandboxAssertion -Name 'Staged source integrity' -Condition $true -Details "$(@($test.Files).Count) SHA-256 checks."
    $workspace = 'C:\SandboxWork'
    $null = New-Item -ItemType Directory -Path $workspace
    Copy-Item -LiteralPath "$inputDirectory\Bootstrap", "$inputDirectory\Scripts" -Destination $workspace -Recurse
    Copy-Item -LiteralPath "$inputDirectory\systemconfiguration.json" -Destination "$workspace\systemconfiguration.json"
    $root = "$workspace\Scripts"
    $configurationPath = "$workspace\systemconfiguration.json"
    $launcher = "$workspace\Bootstrap\Get-BootstrapAndRun.ps1"
    $env:SYSTEM_GIT_ENABLED = 'FALSE'
    $env:SYSTEM_SKIP_WINGET_DSC = 'TRUE'
    $env:SYSTEM_AUTO_RUN_SETUP = 'TRUE'
    $env:SYSTEM_SKIP_DESKTOP_SHORTCUT_CREATION = 'TRUE'
    $env:SYSTEM_USE_LOCAL_PSGALLERY = 'FALSE'
    $env:SYSTEM_SCRIPTS_ROOT = $root
    $env:SCRIPTS = $root
    $env:SIMPLESETTINGS_CONFIG_FILE = $configurationPath
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $childArguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $launcher,
        '-LocalSource', "$workspace\Bootstrap", '-ConfigurationPath', $configurationPath, '-ScriptsRoot', $root, '-NonInteractive')

    . "$workspace\Bootstrap\CommonLibrary.ps1"
    $administrator = Test-BootstrapAdministrator
    $null = Invoke-SandboxChild -Executable 'powershell.exe' -Arguments ($childArguments + @('-Preflight')) `
        -LogPath "$resultsDirectory\clean-preflight.json"
    $downloadPlan = Get-Content -LiteralPath "$resultsDirectory\clean-preflight.json" -Raw | ConvertFrom-Json
    Add-SandboxAssertion -Name 'Read-only acquisition preflight ready on a clean machine' -Condition (
        $downloadPlan.ReadOnly -eq $true -and $downloadPlan.Ready -eq $true
    ) -Details 'Acquisition preflight validates configuration; installer preflight checks permissions.'
    $bootstrapPreflightArguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
        "$workspace\Bootstrap\Start-SystemBootstrap.ps1", '-ConfigurationPath', $configurationPath,
        '-ScriptsRoot', $root, '-NonInteractive', '-Preflight')
    $expectedPreflightExit = if ($administrator) { 2 } else { 0 }
    $null = Invoke-SandboxChild -Executable 'powershell.exe' -Arguments $bootstrapPreflightArguments `
        -LogPath "$resultsDirectory\clean-bootstrap-preflight.json" -ExpectedExitCode $expectedPreflightExit
    $plan = Get-Content -LiteralPath "$resultsDirectory\clean-bootstrap-preflight.json" -Raw | ConvertFrom-Json
    Add-SandboxAssertion -Name 'Clean preflight preserves the Scoop privilege safeguard' -Condition (
        $plan.ReadOnly -eq $true -and ($plan.Ready -eq (-not $administrator)) -and
        (-not $administrator -or ($plan.Errors -join ' ') -match 'Scoop')
    ) -Details 'An elevated clean guest must install Scoop explicitly before production bootstrap.'
    Add-SandboxAssertion -Name 'Preflight creates no run/cache directory' -Condition (
        -not (Test-Path -LiteralPath "$env:TEMP\system-bootstrap")
    ) -Details 'No apply logs or bundle cache before provisioning.'

    # Sandbox commonly starts with an elevated WDAG token. Keep the production
    # bootstrap's unelevated Scoop safeguard intact; this exception is guest-only.
    'Installing the clean Sandbox Scoop prerequisite' | Set-Content -LiteralPath "$resultsDirectory\progress.txt"
    $installerPath = "$workspace\install-scoop.ps1"
    Invoke-WebRequest -Uri 'https://get.scoop.sh' -UseBasicParsing -OutFile $installerPath
    if ($administrator) {
        & $installerPath -RunAsAdmin
    }
    else {
        & $installerPath
    }
    if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) { throw 'Scoop installer did not expose a working command.' }
    $null = Invoke-SandboxChild -Executable 'powershell.exe' -Arguments $bootstrapPreflightArguments `
        -LogPath "$resultsDirectory\preflight.json"
    $plan = Get-Content -LiteralPath "$resultsDirectory\preflight.json" -Raw | ConvertFrom-Json
    Add-SandboxAssertion -Name 'Read-only preflight ready after the Scoop prerequisite' -Condition (
        $plan.Ready -eq $true -and $plan.ReadOnly -eq $true
    ) -Details 'Preflight reports prerequisites without applying system configuration.'
    $profilePath = "$env:USERPROFILE\Documents\PowerShell\Microsoft.PowerShell_profile.ps1"
    $null = New-Item -ItemType Directory -Path (Split-Path $profilePath -Parent) -Force
    [IO.File]::WriteAllText($profilePath, "`$global:SandboxProfileMarker = 'keep-me'`r`n", [Text.UTF8Encoding]::new($true))
    $previousState = $null
    for ($number = 1; $number -le $test.SetupPasses; $number++) {
        "Applying bootstrap/setup pass $number / $($test.SetupPasses)" | Set-Content -LiteralPath "$resultsDirectory\progress.txt"
        $beforeLogs = @(Get-ChildItem -LiteralPath "$env:TEMP\system-bootstrap\runs" -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        $exitCode = Invoke-SandboxChild -Executable 'powershell.exe' -Arguments $childArguments -LogPath "$resultsDirectory\apply-$number.log"
        # Refresh PATH because installers ran in child processes.
        $env:PATH = [Environment]::GetEnvironmentVariable('PATH', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('PATH', 'User')
        $phaseRecords = @()
        foreach ($directory in Get-ChildItem -LiteralPath "$env:TEMP\system-bootstrap\runs" -Directory) {
            if ($beforeLogs -contains $directory.Name) { continue }
            Copy-Item -LiteralPath $directory.FullName -Destination "$resultsDirectory\pass-$number-$($directory.Name)" -Recurse
            $phase = if ($directory.Name -match '-(download|bootstrap|setup)-') { $Matches[1] } else { throw "Unknown phase log '$($directory.Name)'." }
            $summary = Get-Content -LiteralPath "$($directory.FullName)\summary.json" -Raw | ConvertFrom-Json
            $phaseRecords += [pscustomobject]@{ Phase = $phase; Summary = $summary }
        }
        $passes.Add([pscustomobject]@{ Number = $number; ExitCode = $exitCode; Phases = $phaseRecords })
        $state = Get-SandboxState -ProfilePath $profilePath -Root $root
        $stateJson = $state | ConvertTo-Json -Depth 30
        $stateJson | Set-Content -LiteralPath "$resultsDirectory\state-$number.json" -Encoding utf8
        if ($previousState) {
            Add-SandboxAssertion -Name "Stable state after apply pass $number" -Condition ($stateJson -eq $previousState) -Details 'Package versions, profile bytes/backups, links, Git settings and source files unchanged.'
        }
        $previousState = $stateJson
    }

    'Loading the installed managed shell profile' | Set-Content -LiteralPath "$resultsDirectory\progress.txt"
    $null = Invoke-SandboxChild -Executable 'pwsh.exe' -Arguments @('-NoProfile', '-NonInteractive', '-File',
        "$inputDirectory\Test-SandboxProfile.ps1") -LogPath "$resultsDirectory\profile-probe.log"
    $probe = Get-Content -LiteralPath "$resultsDirectory\profile-probe.json" -Raw | ConvertFrom-Json
    foreach ($property in $probe.PSObject.Properties) {
        Add-SandboxAssertion -Name "Managed profile: $($property.Name)" -Condition ($property.Value -eq $true) -Details 'Separate PowerShell 7 shell using the installed profile.'
    }
    'Checking invalid configuration rejection' | Set-Content -LiteralPath "$resultsDirectory\progress.txt"
    $beforeProfile = (Get-FileHash -LiteralPath $profilePath).Hash
    $null = Invoke-SandboxChild -Executable 'pwsh.exe' -Arguments @('-NoProfile', '-NonInteractive', '-File',
        "$workspace\Bootstrap\Start-SystemSetup.ps1", '-ConfigurationPath', "$workspace\missing.json",
        '-ScriptsRoot', $root, '-NonInteractive') -LogPath "$resultsDirectory\invalid-config.log" -ExpectedExitCode 2
    Add-SandboxAssertion -Name 'Invalid configuration fails before mutation' -Condition (
        (Get-FileHash -LiteralPath $profilePath).Hash -eq $beforeProfile
    ) -Details 'Setup returned exit 2 and retained the installed profile.'
    $result.ExitCode = 0
    $null = Test-SandboxGuestResult -Result ([pscustomobject]$result) -RunId $test.RunId -SetupPasses $test.SetupPasses
}
catch {
    $result.ExitCode = 1
    $result.Error = $_.Exception.Message
    $checks.Add([pscustomobject]@{ Name = 'Execution completed'; Passed = $false; Details = $result.Error })
    Write-Error $_ -ErrorAction Continue
}
finally {
    # Preserve even partial phase logs when installation or a child fails.
    $logRoot = "$env:TEMP\system-bootstrap\runs"
    if (Test-Path -LiteralPath $logRoot) {
        Copy-Item -LiteralPath $logRoot -Destination "$resultsDirectory\all-phase-logs" -Recurse -Force
    }
    if ($transcript) { Stop-Transcript | Out-Null }
    Write-SandboxTestReport -Result ([pscustomobject]$result) -Path "$resultsDirectory\report.html"
    $result | ConvertTo-Json -Depth 40 | Set-Content -LiteralPath "$resultsDirectory\result.tmp" -Encoding utf8
    Move-Item -LiteralPath "$resultsDirectory\result.tmp" -Destination "$resultsDirectory\result.json" -Force
    if ($test.AutoClose) {
        # This script has already verified the guest identity; never shut down the host.
        & "$env:WINDIR\System32\shutdown.exe" /s /t 2
    }
}
exit $result.ExitCode
