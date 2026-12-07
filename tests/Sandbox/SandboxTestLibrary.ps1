#Requires -Version 5.1
# Definitions only: importing the test helpers never launches or provisions a machine.

function ConvertTo-SandboxNativeArgument {
    <#
    .SYNOPSIS
    Quotes one Windows argument, including embedded quotes and trailing backslashes.
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Value)

    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function New-SandboxTestConfiguration {
    <#
    .SYNOPSIS
    Builds a small, synthetic configuration instead of copying personal settings.
    #>
    [CmdletBinding()]
    param()

    [ordered]@{
        SystemSetup = [ordered]@{
            UpgradeAll              = $false
            MigrateLegacyPaths      = $false
            ReplaceTerminalSettings = $false
            RunCustomization        = $false
            UpdateHelp              = $false
            EnableElevationCache    = $false
            ToolsPath               = 'C:\SandboxWork\Tools'
            gitConfiguration        = [ordered]@{
                'init.defaultBranch' = 'main'
                'pull.rebase'        = 'false'
            }
            DefaultScoopBuckets     = @(@('main', ''), @('extras', ''), @('extras', ''))
            DefaultScoopApps        = @('git', 'pwsh', '7zip', '7zip')
            DefaultWinGetApps       = @('7zip.7zip', '7zip.7zip')
            WinGetSource            = 'winget'
            ScoopConfiguration      = @{ 'aria2-enabled' = 'FALSE' }
            scoopRegistryFiles      = @()
            windowsFeatures         = @()
            registryChanges         = @()
        }
    }
}

function New-SandboxTestXml {
    <#
    .SYNOPSIS
    Maps only a read-only payload and a dedicated writable results directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InputPath,
        [Parameter(Mandatory)][string]$ResultsPath
    )

    $inputFolder = [Security.SecurityElement]::Escape($InputPath)
    $resultsFolder = [Security.SecurityElement]::Escape($ResultsPath)
    @"
<Configuration>
  <VGpu>Disable</VGpu>
  <Networking>Enable</Networking>
  <MemoryInMB>4096</MemoryInMB>
  <ClipboardRedirection>Disable</ClipboardRedirection>
  <AudioInput>Disable</AudioInput>
  <VideoInput>Disable</VideoInput>
  <PrinterRedirection>Disable</PrinterRedirection>
  <MappedFolders>
    <MappedFolder>
      <HostFolder>$inputFolder</HostFolder>
      <SandboxFolder>C:\SandboxInput</SandboxFolder>
      <ReadOnly>true</ReadOnly>
    </MappedFolder>
    <MappedFolder>
      <HostFolder>$resultsFolder</HostFolder>
      <SandboxFolder>C:\SandboxResults</SandboxFolder>
      <ReadOnly>false</ReadOnly>
    </MappedFolder>
  </MappedFolders>
  <LogonCommand>
    <Command>powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\SandboxInput\Invoke-SandboxValidation.ps1</Command>
  </LogonCommand>
</Configuration>
"@
}

function Test-SandboxGuestResult {
    <#
    .SYNOPSIS
    Validates run identity, completed passes, assertions and phase summaries.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Result,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][int]$SetupPasses
    )

    if ($Result.SchemaVersion -ne 1 -or $Result.RunId -ne $RunId) {
        throw 'Sandbox result has an unsupported schema or belongs to another run.'
    }
    if ($Result.ExitCode -ne 0 -or $Result.Error) {
        throw "Sandbox validation failed: $($Result.Error)"
    }
    if (@($Result.Passes).Count -ne $SetupPasses -or @($Result.Checks).Count -lt 1 -or
        @($Result.Passes.Number | Sort-Object -Unique).Count -ne $SetupPasses) {
        throw 'Sandbox did not complete the requested passes and assertions.'
    }
    foreach ($check in $Result.Checks) {
        if ($check.Passed -isnot [bool] -or -not $check.Passed) {
            throw "Sandbox assertion failed: $($check.Name). $($check.Details)"
        }
    }
    foreach ($pass in $Result.Passes) {
        if ($pass.ExitCode -ne 0) {
            throw "Setup pass $($pass.Number) failed."
        }
        foreach ($phase in @('download', 'bootstrap', 'setup')) {
            $summaries = @($pass.Phases | Where-Object { $_.Phase -eq $phase })
            if ($summaries.Count -ne 1) {
                throw "Setup pass $($pass.Number) is missing exactly one $phase summary."
            }
            $summary = $summaries[0].Summary
            if ($summary.SchemaVersion -ne 1 -or $summary.ExitCode -ne 0 -or
                $summary.FailedSteps -ne 0 -or $summary.BlockedSteps -ne 0 -or
                @($summary.Steps).Count -lt 1 -or
                @($summary.Steps | Where-Object { $_.Status -notin @('Succeeded', 'Skipped') }).Count) {
                throw "Setup pass $($pass.Number) has invalid or unsuccessful $phase records."
            }
        }
    }
    return $true
}

function Write-SandboxTestReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Result,
        [Parameter(Mandatory)][string]$Path,
        [string]$HostError,
        [switch]$HostValidated
    )

    $status = if ($HostError -or $Result.ExitCode -ne 0) { 'FAILED' } else { 'PASSED' }
    $rows = foreach ($check in $Result.Checks) {
        $label = if ($check.Passed) { 'PASS' } else { 'FAIL' }
        '<tr><td class="{3}">{0}</td><td>{1}</td><td>{2}</td></tr>' -f $label,
        [Net.WebUtility]::HtmlEncode([string]$check.Name),
        [Net.WebUtility]::HtmlEncode([string]$check.Details), $label.ToLowerInvariant()
    }
    $errorText = [Net.WebUtility]::HtmlEncode($(if ($HostError) { $HostError } else { [string]$Result.Error }))
    $runId = [Net.WebUtility]::HtmlEncode([string]$Result.RunId)
    $hostLink = if ($HostValidated) { '<a href="host-result.json">Authoritative host result</a> &middot;' } else { 'Manual guest launch (no host-runner validation) &middot;' }
    $logLinks = @(
        Get-ChildItem -LiteralPath (Split-Path $Path -Parent) -File -Filter '*.log*' | Sort-Object Name | ForEach-Object {
            '<a href="{0}">{1}</a>' -f [Uri]::EscapeDataString($_.Name), [Net.WebUtility]::HtmlEncode($_.Name)
        }
    ) -join ' &middot; '
    $html = @"
<!doctype html>
<html lang="en"><meta charset="utf-8"><title>Sandbox setup test - $status</title>
<style>
body{font:16px system-ui;background:#101827;color:#e6edf3;max-width:1050px;margin:3em auto;padding:0 2em}
h1{color:#8cc8ff}table{border-collapse:collapse;width:100%}td,th{padding:.8em;border-bottom:1px solid #334155;text-align:left}
code{color:#9ee6ba}p{line-height:1.6}.error{color:#ffb4ac;white-space:pre-wrap}a{color:#8cc8ff}td{overflow-wrap:anywhere}
.pass{color:#9ee6ba;font-weight:700}.fail{color:#ffb4ac;font-weight:700}
</style>
<h1>Windows Sandbox setup test: $status</h1>
<p>Run <code>$runId</code>. Fresh guest; synthetic configuration; repeat-apply validation.</p>
<p class="error">$errorText</p>
<table><thead><tr><th>Result</th><th>Assertion</th><th>Details</th></tr></thead><tbody>$($rows -join "`n")</tbody></table>
<p>$hostLink
<a href="result.json">Guest assertions</a> &middot; <a href="guest.log">Guest transcript</a></p>
<h2>Execution logs</h2><p>$logLinks</p>
<p>Coverage: bootstrap chain, package inventory, profile preservation, links,
read-only preflight and repeat-apply stability. The synthetic configuration disables
DSC, optional Windows features, reboots and customization scripts.</p></html>
"@
    [IO.File]::WriteAllText($Path, $html, [Text.UTF8Encoding]::new($false))
}
