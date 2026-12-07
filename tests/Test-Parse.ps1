<#
.SYNOPSIS
Cheap, read-only parser validation (Windows PowerShell 5.1 and PowerShell 7).
.DESCRIPTION
Parses source without importing or executing it. Run once with each supported
engine; requirements such as PSEdition are not enforced by syntax-only parsing.
.PARAMETER Root
Directory to scan recursively. Defaults to the repository root.
.EXAMPLE
powershell.exe -NoProfile -File .\tests\Test-Parse.ps1
.EXAMPLE
pwsh.exe -NoProfile -File .\tests\Test-Parse.ps1
.NOTES
Exit code 0 means all files parsed; exit code 1 reports parser errors.
#>
[CmdletBinding()]
param([string]$Root)
if (-not $Root) {
    $Root = Split-Path $PSScriptRoot -Parent
}
$failed = $false
foreach ($file in Get-ChildItem -LiteralPath $Root -Filter *.ps1 -Recurse -File) {
    $tokens = $null
    $errors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    foreach ($error in $errors) {
        Write-Error "$($file.FullName):$($error.Extent.StartLineNumber): $($error.Message)" -ErrorAction Continue
        $failed = $true
    }
}
if ($failed) {
    exit 1
}
Write-Output 'All PowerShell files parse successfully.'
exit 0
