#Requires -Version 7
<#
.SYNOPSIS
Loads the installed managed profile in a separate, guarded Sandbox shell.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
if ([Environment]::UserName -ne 'WDAGUtilityAccount' -or
    $env:USERNAME -ne 'WDAGUtilityAccount' -or
    $env:USERPROFILE -ne 'C:\Users\WDAGUtilityAccount' -or
    -not (Test-Path -LiteralPath 'C:\SandboxInput\sandbox-test.json')) {
    throw 'Profile smoke test may run only in the dedicated Windows Sandbox guest.'
}

$root = 'C:\SandboxWork\Scripts'
$global:psfretainpath = $true
$global:psfskipdisplay = $true
$env:TERM_PROGRAM = 'vscode'
Set-Location -LiteralPath 'C:\SandboxWork'
$beforeLocation = (Get-Location).Path
. $PROFILE

$rootPathEntries = @($env:PATH -split ';' | Where-Object { $_.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) })
$duplicatePaths = @($rootPathEntries | Group-Object { $_.TrimEnd('\').ToLowerInvariant() } | Where-Object Count -GT 1)
$toolsLink = Get-Item -LiteralPath 'C:\SandboxWork\Tools\pwsh'
$toolsTarget = [IO.Path]::GetFullPath([string](@($toolsLink.Target)[0])).TrimEnd('\')
$pwshDirectory = [IO.Path]::GetFullPath((Split-Path (Get-Command pwsh.exe).Source -Parent)).TrimEnd('\')
$probe = [ordered]@{
    Loaded                   = $true
    MarkerPreserved          = $global:SandboxProfileMarker -eq 'keep-me'
    ScriptsRootCorrect       = $env:SCRIPTS -eq $root -and $env:SYSTEM_SCRIPTS_ROOT -eq $root
    ScriptsDriveCorrect      = (Get-PSDrive -Name Scripts).Root.TrimEnd('\') -eq "$root\powershell"
    LocationPreserved        = (Get-Location).Path -eq $beforeLocation
    RootPathsDeduplicated    = $duplicatePaths.Count -eq 0
    CoreFunctionsPathPresent = @($rootPathEntries | Where-Object {
            $_.TrimEnd('\') -eq "$root\powershell\CoreFunctions"
        }).Count -eq 1
    ToolsTargetCorrect       = $toolsTarget -eq $pwshDirectory
}
$probe | ConvertTo-Json | Set-Content -LiteralPath 'C:\SandboxResults\profile-probe.json' -Encoding utf8
if (@($probe.Values | Where-Object { $_ -ne $true }).Count) { throw 'Managed shell profile smoke assertions failed.' }
