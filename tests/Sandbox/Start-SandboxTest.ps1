#Requires -Version 7
<#
.SYNOPSIS
Tests local checkouts in a clean Windows Sandbox guest.
.DESCRIPTION
Stages selected source files read-only and maps a new, narrowly scoped results folder
writable. Every sandbox runs the actual launcher at least twice and exports assertions,
phase records, inventory snapshots and a transcript before the owned guest is closed.
Networking is enabled for public package downloads. Never stages .git, personal JSON
configuration, machine profiles, AI assets, or the host's installed tools.
.PARAMETER ScriptsRoot
The scripts checkout containing powershell\defaultprofile.ps1.
.PARAMETER BootstrapRoot
The system-bootstrap checkout; defaults to the checkout containing this test.
.PARAMETER RepeatCount
Number of independent clean guests, each with its own payload and results.
.PARAMETER SetupPasses
Apply passes within each guest. Two passes test repeat-apply stability.
.PARAMETER PrepareOnly
Generate a standalone .wsb and payload without starting Sandbox.
.PARAMETER KeepOpen
Leave the owned Sandbox open for inspection, including after a failed test.
.PARAMETER TimeoutMinutes
Total startup and execution deadline per guest. Timeout is a failure, never a pass.
.EXAMPLE
.\tests\Sandbox\Start-SandboxTest.ps1 -ScriptsRoot C:\Users\me\Scripts
.EXAMPLE
.\tests\Sandbox\Start-SandboxTest.ps1 -ScriptsRoot C:\Scripts -RepeatCount 3
.EXAMPLE
.\tests\Sandbox\Start-SandboxTest.ps1 -ScriptsRoot C:\Scripts -PrepareOnly
.NOTES
Requires an interactive Windows host with Windows Sandbox already enabled.
Does not elevate, enable features, install host tools, or stop anyone else's guest.
Exit codes: 0 all tests passed/prepared; 1 guest assertion failure; 2 host/launch/timeout failure.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ScriptsRoot,
    [string]$BootstrapRoot = (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent),
    [string]$ResultsRoot = (Join-Path $env:LOCALAPPDATA 'system-bootstrap\sandbox-tests'),
    [ValidateRange(1, 10)][int]$RepeatCount = 1,
    [ValidateRange(2, 10)][int]$SetupPasses = 2,
    [ValidateRange(5, 180)][int]$TimeoutMinutes = 45,
    [switch]$PrepareOnly,
    [switch]$KeepOpen,
    [switch]$UseLegacyLauncher
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\SandboxTestLibrary.ps1"

function Invoke-SandboxCli {
    [CmdletBinding()]
    param([string[]]$Arguments, [int]$TimeoutSeconds = 180)

    $logPath = Join-Path $outputDirectory "cli-$($Arguments[0]).log"
    $quotedArguments = @($Arguments | ForEach-Object { ConvertTo-SandboxNativeArgument $_ }) -join ' '
    # GUI descendants of `wsb connect` can inherit stdout handles. Waiting for
    # pipe EOF would wait until the desktop closed, not until the CLI exited.
    $process = Start-Process -FilePath $script:cli.Source -ArgumentList $quotedArguments -PassThru `
        -NoNewWindow -RedirectStandardOutput $logPath -RedirectStandardError "$logPath.stderr"
    try {
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            Stop-Process -Id $process.Id -ErrorAction Stop
            throw "Windows Sandbox CLI exceeded $TimeoutSeconds seconds: $($Arguments -join ' ')"
        }
        if ($process.ExitCode -ne 0) {
            throw "Windows Sandbox CLI exited with code $($process.ExitCode). See '$logPath' and '$logPath.stderr'."
        }
        # Descendants may still own the log writer. Exit status is authoritative;
        # do not read locked logs or wait for the desktop's stdout to finish.
    }
    finally {
        $process.Dispose()
    }
}

function Copy-SandboxPayload {
    [CmdletBinding()]
    param([string]$Destination)

    $null = New-Item -ItemType Directory -Path "$Destination\Bootstrap", "$Destination\Scripts\powershell\CoreFunctions",
    "$Destination\Scripts\powershell\CoreModulesAuto", "$Destination\Scripts\powershell\CoreModulesManual" -Force
    foreach ($name in @('Get-BootstrapAndRun.ps1', 'Start-SystemBootstrap.ps1', 'Start-SystemSetup.ps1',
            'CommonLibrary.ps1', 'SetupLibrary.ps1', 'BundleLibrary.ps1', 'basesystem.dsc.yaml')) {
        Copy-Item -LiteralPath (Join-Path $BootstrapRoot $name) -Destination "$Destination\Bootstrap\$name"
    }
    foreach ($name in @('defaultprofile.ps1', 'localprofile.ps1')) {
        Copy-Item -LiteralPath "$ScriptsRoot\powershell\$name" -Destination "$Destination\Scripts\powershell\$name"
    }
    # Startup dependencies only, not every unrelated storage, credential or AI utility.
    foreach ($name in @('Add-ComplexAlias.ps1', 'Add-Function.ps1', 'Set-RelativeLocation.ps1',
            'Show-SystemInfo.ps1', 'Update-Profile.ps1', 'Update-System.ps1')) {
        Copy-Item -LiteralPath "$ScriptsRoot\powershell\CoreFunctions\$name" -Destination "$Destination\Scripts\powershell\CoreFunctions\$name"
    }
    foreach ($name in @('Invoke-SandboxValidation.ps1', 'SandboxTestLibrary.ps1', 'Test-SandboxProfile.ps1')) {
        Copy-Item -LiteralPath "$PSScriptRoot\$name" -Destination "$Destination\$name"
    }
}

try {
    $ScriptsRoot = (Resolve-Path -LiteralPath $ScriptsRoot).ProviderPath
    $BootstrapRoot = (Resolve-Path -LiteralPath $BootstrapRoot).ProviderPath
    $cli = if (-not $UseLegacyLauncher) { Get-Command wsb.exe -ErrorAction SilentlyContinue }
    $legacyLauncher = Join-Path $env:WINDIR 'System32\WindowsSandbox.exe'
    if (-not $PrepareOnly -and -not $cli -and -not (Test-Path -LiteralPath $legacyLauncher -PathType Leaf)) {
        throw 'Windows Sandbox is unavailable. Enable it manually, then retry; -PrepareOnly does not require it.'
    }
    if (-not $PrepareOnly -and -not $cli -and (Get-Process -Name WindowsSandbox -ErrorAction SilentlyContinue)) {
        throw 'A legacy Sandbox is already open. Close it yourself, or use the modern Sandbox CLI.'
    }

    for ($attempt = 1; $attempt -le $RepeatCount; $attempt++) {
        $runId = [guid]::NewGuid().ToString()
        $runDirectory = Join-Path $ResultsRoot $runId
        $inputDirectory = Join-Path $runDirectory 'input'
        $outputDirectory = Join-Path $runDirectory 'results'
        $null = New-Item -ItemType Directory -Path $inputDirectory, $outputDirectory
        Copy-SandboxPayload -Destination $inputDirectory
        New-SandboxTestConfiguration | ConvertTo-Json -Depth 20 |
            Set-Content -LiteralPath "$inputDirectory\systemconfiguration.json" -Encoding utf8
        $manifest = @(
            Get-ChildItem -LiteralPath $inputDirectory -Recurse -File | Sort-Object FullName | ForEach-Object {
                [pscustomobject]@{
                    Path   = [IO.Path]::GetRelativePath($inputDirectory, $_.FullName)
                    Sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                }
            }
        )
        [ordered]@{
            SchemaVersion = 1
            RunId         = $runId
            SetupPasses   = $SetupPasses
            AutoClose     = (-not $cli -and -not $KeepOpen -and -not $PrepareOnly)
            Files         = $manifest
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath "$inputDirectory\sandbox-test.json" -Encoding utf8
        $xml = New-SandboxTestXml -InputPath $inputDirectory -ResultsPath $outputDirectory
        $wsbPath = Join-Path $runDirectory 'test.wsb'
        $xml | Set-Content -LiteralPath $wsbPath -Encoding utf8
        Write-Host "`n  WINDOWS SANDBOX  |  clean guest $attempt / $RepeatCount" -ForegroundColor Cyan
        Write-Host "  Prepared: $wsbPath"
        Write-Host "  Results:  $outputDirectory"
        if ($PrepareOnly) { continue }

        $ownedSandbox = $false
        $guestResult = $null
        $hostError = $null
        try {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            if ($cli) {
                # The caller-selected GUID cannot refer to somebody else's guest,
                # including if start creates the VM but fails before reporting success.
                $ownedSandbox = $true
                $null = Invoke-SandboxCli @('start', '--id', $runId, '--config', $xml, '--raw')
                $connectTimeout = [Math]::Max(1, [Math]::Min(180, [int]($TimeoutMinutes * 60 - $clock.Elapsed.TotalSeconds)))
                $null = Invoke-SandboxCli -Arguments @('connect', '--id', $runId, '--raw') -TimeoutSeconds $connectTimeout
            }
            else {
                $legacyProcess = Start-Process -FilePath $legacyLauncher -ArgumentList "`"$wsbPath`"" -PassThru
                $ownedSandbox = $true
            }
            $lastStage = ''
            while (-not (Test-Path -LiteralPath "$outputDirectory\result.json")) {
                if ($clock.Elapsed.TotalMinutes -ge $TimeoutMinutes) {
                    throw "Sandbox exceeded $TimeoutMinutes minutes. See partial logs in '$outputDirectory'."
                }
                if ($clock.Elapsed.TotalMinutes -ge 3 -and -not (Test-Path -LiteralPath "$outputDirectory\started.json")) {
                    throw 'Sandbox launched but the guest runner was not responsive within three minutes.'
                }
                if (Test-Path -LiteralPath "$outputDirectory\progress.txt") {
                    # Get-Content shares access with the guest's short progress writes.
                    $stage = ([string](Get-Content -LiteralPath "$outputDirectory\progress.txt" -Raw)).Trim()
                    if ($stage -and $stage -ne $lastStage) {
                        Write-Host "  [$([int]$clock.Elapsed.TotalSeconds)s] $stage" -ForegroundColor DarkCyan
                        $lastStage = $stage
                    }
                }
                Start-Sleep -Seconds 2
            }
            $guestResult = Get-Content -LiteralPath "$outputDirectory\result.json" -Raw | ConvertFrom-Json
            $null = Test-SandboxGuestResult -Result $guestResult -RunId $runId -SetupPasses $SetupPasses
            foreach ($file in $manifest) {
                if ((Get-FileHash -LiteralPath (Join-Path $inputDirectory $file.Path)).Hash -ne $file.Sha256) {
                    throw "Read-only source payload changed: $($file.Path)"
                }
            }
            Write-Host "  PASS  $(@($guestResult.Checks).Count) assertions; $SetupPasses apply passes; $([int]$clock.Elapsed.TotalSeconds)s" -ForegroundColor Green
        }
        catch {
            $hostError = $_.Exception.Message
            if (-not $guestResult) {
                $guestResult = [pscustomobject]@{ SchemaVersion = 1; RunId = $runId; ExitCode = 2; Checks = @(); Error = $hostError }
                $guestResult | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath "$outputDirectory\host-failure.json" -Encoding utf8
            }
            Write-Error $hostError -ErrorAction Continue
        }
        finally {
            if ($ownedSandbox -and -not $KeepOpen) {
                if ($cli) {
                    try { $null = Invoke-SandboxCli -Arguments @('stop', '--id', $runId, '--raw') -TimeoutSeconds 60 }
                    catch {
                        $hostError = ($hostError, $_.Exception.Message -join ' ').Trim()
                        Write-Error $_ -ErrorAction Continue
                    }
                }
                elseif ($hostError -and -not $legacyProcess.HasExited) {
                    # Only the exact launcher PID created by this invocation may be stopped.
                    Stop-Process -Id $legacyProcess.Id -ErrorAction Continue
                }
            }
            [ordered]@{
                SchemaVersion    = 1
                RunId            = $runId
                ExitCode         = $(if ($hostError) { if ($guestResult.ExitCode -eq 1) { 1 } else { 2 } } else { 0 })
                Error            = $hostError
                GuestResult      = $(if (Test-Path -LiteralPath "$outputDirectory\result.json") { 'result.json' } else { $null })
                ResultsDirectory = $outputDirectory
            } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath "$outputDirectory\host-result.json" -Encoding utf8
            Write-SandboxTestReport -Result $guestResult -Path "$outputDirectory\report.html" -HostError $hostError -HostValidated
        }
        if ($hostError) {
            if ($guestResult.ExitCode -eq 1) { exit 1 }
            exit 2
        }
    }
}
catch {
    Write-Error $_ -ErrorAction Continue
    exit 2
}
exit 0
