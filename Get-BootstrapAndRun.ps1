#Requires -Version 5.1
<#
.SYNOPSIS
Runs one validated system-bootstrap revision from a versioned cache.
.PARAMETER BootstrapCommit
Optional full 40-character Git commit SHA. Without it, resolve main once; never
fall back to mutable-main files or an older cache on error. Alias: Revision.
.PARAMETER LocalSource
Explicit local bundle directory. SYSTEM_LOCAL_TEST=TRUE uses this script's folder.
.PARAMETER ConfigurationPath
Existing SystemSetup JSON file, required before any bundle/cache writes.
.PARAMETER ScriptsRoot
Absolute scripts directory, defaulting to SYSTEM_SCRIPTS_ROOT or USERPROFILE\Scripts.
.PARAMETER NonInteractive
Never prompt. Setup auto-run requires SYSTEM_AUTO_RUN_SETUP=TRUE.
.PARAMETER Preflight
Read-only local configuration/prerequisite report. Alias: Plan. Requires a local
CommonLibrary.ps1; does not download, resolve GitHub revisions or create logs/cache.
.PARAMETER SkipDesktopShortcut
Skip creation of the pinned desktop launcher. LocalSource always skips it.
.EXAMPLE
pwsh -NoProfile -File .\Get-BootstrapAndRun.ps1 -NonInteractive -BootstrapCommit <40-character-SHA>
.EXAMPLE
pwsh -NoProfile -File .\Get-BootstrapAndRun.ps1 -Preflight -ConfigurationPath C:\Config\systemconfiguration.json -ScriptsRoot C:\Scripts
.NOTES
Windows PowerShell Desktop runs the installer stage, even when this launcher runs in pwsh.
Exit codes: 0 success, 1 execution failure, 2 validation/preflight/lock/acquisition failure.
Default console output is numbered phase outcomes and elapsed-time summaries.
Use -Verbose or SYSTEM_LOGGING_LEVEL=VERBOSE for captured command diagnostics.
#>
[CmdletBinding()]
param(
    [Alias('Revision')][ValidatePattern('^[a-fA-F0-9]{40}$')][string]$BootstrapCommit,
    [string]$LocalSource,
    [string]$ConfigurationPath = $env:SIMPLESETTINGS_CONFIG_FILE,
    [string]$ScriptsRoot = $env:SYSTEM_SCRIPTS_ROOT,
    [switch]$NonInteractive,
    [Alias('Plan')][switch]$Preflight,
    [switch]$SkipDesktopShortcut
)

function Get-PinnedBootstrapCommit {
    <#
    .SYNOPSIS
    Returns the supplied commit or resolves main exactly once.
    .PARAMETER Commit
    Optional full 40-character Git SHA. Invalid revisions fail closed.
    .PARAMETER Headers
    Request headers for GitHub revision discovery.
    .EXAMPLE
    Get-PinnedBootstrapCommit -Commit $commitSha
    .OUTPUTS
    System.String lowercase commit SHA.
    #>
    [CmdletBinding()]
    param([string]$Commit, [hashtable]$Headers = @{})
    if ($Commit) {
        if ($Commit -notmatch '^[a-fA-F0-9]{40}$') {
            throw 'BootstrapCommit must be a full Git commit SHA.'
        }
        return $Commit.ToLowerInvariant()
    }
    $branch = Invoke-RestMethod -Method Get -Uri 'https://api.github.com/repos/sytone/system-bootstrap/branches/main' -Headers $Headers -ErrorAction Stop
    $sha = $branch.commit.sha
    if ($sha -notmatch '^[a-fA-F0-9]{40}$') {
        throw 'GitHub did not return a valid commit SHA. No mutable-main fallback is supported.'
    }
    return $sha.ToLowerInvariant()
}

function Get-PinnedBootstrapFile {
    <#
    .SYNOPSIS
    Downloads one file from a specific immutable GitHub commit.
    .PARAMETER Commit
    Lowercase full commit SHA; branch names are not accepted.
    .PARAMETER Name
    Simple bundle filename, never a relative directory traversal.
    .PARAMETER Headers
    Request headers.
    .EXAMPLE
    Get-PinnedBootstrapFile -Commit $commit -Name CommonLibrary.ps1
    .OUTPUTS
    System.String source content.
    #>
    [CmdletBinding()]
    param([string]$Commit, [string]$Name, [hashtable]$Headers = @{})
    if ($Commit -notmatch '^[a-f0-9]{40}$' -or $Name -notmatch '^[A-Za-z0-9.-]+$') {
        throw 'Invalid pinned payload request.'
    }
    $response = Invoke-WebRequest -Uri "https://raw.githubusercontent.com/sytone/system-bootstrap/$Commit/$Name" -Headers $Headers -UseBasicParsing -ErrorAction Stop
    return [string]$response.Content
}

function Get-BootstrapLibraryScript {
    <#
    .SYNOPSIS
    Validates a definitions-only library before allowing it to be dot-sourced.
    .DESCRIPTION
    Parsing alone is insufficient: executable top-level statements, traps and
    parameter/lifecycle blocks are rejected before any downloaded code is imported.
    .PARAMETER Content
    Library source text from the selected local or pinned revision.
    .EXAMPLE
    Get-BootstrapLibraryScript -Content $libraryText
    .OUTPUTS
    System.Management.Automation.ScriptBlock
    #>
    [CmdletBinding()]
    param([string]$Content)
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($Content, [ref]$tokens, [ref]$errors)
    if ($errors.Count -or $ast.ParamBlock -or $ast.BeginBlock -or $ast.ProcessBlock -or $ast.DynamicParamBlock -or $ast.EndBlock.Traps.Count) {
        throw 'Bootstrap library is not a parseable definitions-only library.'
    }
    foreach ($statement in $ast.EndBlock.Statements) {
        if ($statement -is [Management.Automation.Language.FunctionDefinitionAst]) {
            continue
        }
        if ($statement -is [Management.Automation.Language.AssignmentStatementAst] -and $statement.Left.Extent.Text -eq '$version' -and
            $statement.Right.Extent.Text -match "^['""][0-9A-Za-z.+-]+['""]$") {
            continue
        }
        throw 'Bootstrap library contains import-time actions. No legacy or unsafe fallback is supported.'
    }
    return $ast.GetScriptBlock()
}

$ErrorActionPreference = 'Stop'
$applyLock = $null
if ($env:SYSTEM_LOGGING_LEVEL -eq 'VERBOSE') {
    $VerbosePreference = 'Continue'
}
try {
    $headers = @{
        'User-Agent' = 'system-bootstrap'
        'Accept'     = 'application/vnd.github+json'
    }
    if ($env:SYSTEM_GITHUB_PAT) {
        $headers.Authorization = "Bearer $env:SYSTEM_GITHUB_PAT"
    }
    $localLibrary = if ($LocalSource) {
        Join-Path $LocalSource 'CommonLibrary.ps1'
    } elseif ($PSScriptRoot) {
        Join-Path $PSScriptRoot 'CommonLibrary.ps1'
    }
    if ($localLibrary -and (Test-Path -LiteralPath $localLibrary -PathType Leaf)) {
        . (Get-BootstrapLibraryScript -Content ([IO.File]::ReadAllText($localLibrary)))
        if (-not $LocalSource -and (Test-ValueIsTrue $env:SYSTEM_LOCAL_TEST)) {
            $LocalSource = $PSScriptRoot
        }
    } elseif ($Preflight -or $LocalSource -or $env:SYSTEM_LOCAL_TEST) {
        throw 'Local/preflight operation requires a local CommonLibrary.ps1. Run the saved launcher from a complete checkout.'
    }
    if ($Preflight) {
        $configuration = Get-BootstrapConfiguration -ConfigurationPath $ConfigurationPath -ScriptsRoot $ScriptsRoot -NonInteractive:$NonInteractive
        $plan = Get-BootstrapPlan -Configuration $configuration -Phase Download
        $plan | Add-Member -NotePropertyName RequestedRevision -NotePropertyValue $BootstrapCommit
        $plan | ConvertTo-Json -Depth 20
        exit $(if ($plan.Ready) {
                0
            } else {
                2
            })
    }
    if ($LocalSource -and $BootstrapCommit) {
        throw 'LocalSource and BootstrapCommit are mutually exclusive.'
    }
    $content = @{}
    if ($LocalSource) {
        . (Get-BootstrapLibraryScript -Content ([IO.File]::ReadAllText((Join-Path $LocalSource 'BundleLibrary.ps1'))))
        foreach ($file in Get-BootstrapBundleFile) {
            $content[$file] = [IO.File]::ReadAllText((Join-Path $LocalSource $file))
        }
        $revision = 'local-' + (Get-BootstrapContentHash (($content.Keys | Sort-Object | ForEach-Object { "$_`n$($content[$_])" }) -join "`n"))
    } else {
        # Resolve exactly once. Read libraries into memory before any file-system mutation.
        $revision = Get-PinnedBootstrapCommit -Commit $BootstrapCommit -Headers $headers
        $content['CommonLibrary.ps1'] = Get-PinnedBootstrapFile -Commit $revision -Name CommonLibrary.ps1 -Headers $headers
        $content['BundleLibrary.ps1'] = Get-PinnedBootstrapFile -Commit $revision -Name BundleLibrary.ps1 -Headers $headers
        foreach ($file in @('CommonLibrary.ps1', 'BundleLibrary.ps1')) {
            . (Get-BootstrapLibraryScript -Content $content[$file])
        }
    }
    $configuration = Get-BootstrapConfiguration -ConfigurationPath $ConfigurationPath -ScriptsRoot $ScriptsRoot -NonInteractive:$NonInteractive
    $applyLock = Enter-BootstrapLock
    $logDirectory = New-BootstrapLogDirectory -Phase download
    $cacheRoot = Join-Path ([IO.Path]::GetTempPath()) 'system-bootstrap\versions'
    $state = @{ BundlePath = $null }
    $steps = @()
    $steps += New-BootstrapStep 'acquire_bundle' 'Acquire one immutable bootstrap bundle' {
        $cached = Get-BootstrapCachedBundle -CacheRoot $cacheRoot -Revision $revision
        if ($cached) {
            $state.BundlePath = $cached
            New-StepResult -Status Skipped -Message 'Verified cached revision' -Details $revision
        } else {
            if (-not $LocalSource) {
                foreach ($file in Get-BootstrapBundleFile) {
                    if (-not $content.ContainsKey($file)) {
                        $content[$file] = Get-PinnedBootstrapFile -Commit $revision -Name $file -Headers $headers
                    }
                }
            }
            $state.BundlePath = Save-BootstrapBundle -CacheRoot $cacheRoot -Revision $revision -Content $content
            New-StepResult -Message 'Complete revision validated and atomically cached' -Details $revision
        }
    }
    $steps += New-BootstrapStep 'create_desktop_shortcut' 'Create pinned desktop shortcut' {
        if ($SkipDesktopShortcut -or $configuration.Flags.SYSTEM_SKIP_DESKTOP_SHORTCUT_CREATION -or $LocalSource) {
            New-StepResult -Status Skipped -Message 'Desktop shortcut skipped'
        } else {
            $linkPath = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Update System.lnk'
            if (Test-Path -LiteralPath $linkPath) {
                Copy-Item -LiteralPath $linkPath -Destination "$linkPath.bootstrap-backup-$([guid]::NewGuid().ToString('N'))" -ErrorAction Stop
            }
            $shell = New-Object -ComObject WScript.Shell
            $link = $null
            try {
                $link = $shell.CreateShortcut($linkPath)
                $link.TargetPath = 'powershell.exe'
                $link.Arguments = "-NoProfile -File `"$($state.BundlePath)\Get-BootstrapAndRun.ps1`" -BootstrapCommit $revision -ConfigurationPath `"$($configuration.ConfigurationPath)`" -ScriptsRoot `"$($configuration.Root)`""
                $link.Save()
                if (-not (Test-Path -LiteralPath $linkPath)) {
                    throw 'Desktop shortcut was not saved.'
                }
            } finally {
                if ($link) {
                    $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($link)
                }
                $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
            }
            New-StepResult -Message 'Shortcut uses a local launcher and pinned commit' -Details $linkPath
        }
    }
    $steps += New-BootstrapStep 'run_bootstrap' 'Run checked bootstrap/setup chain' {
        # Child phases acquire the same lock themselves; never bypass locking.
        $applyLock.Dispose()
        $applyLock = $null
        $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $state.BundlePath 'Start-SystemBootstrap.ps1'),
            '-ConfigurationPath', $configuration.ConfigurationPath, '-ScriptsRoot', $configuration.Root)
        if ($NonInteractive) {
            $arguments = @('-NonInteractive') + $arguments + @('-NonInteractive')
        }
        if ($VerbosePreference -eq 'Continue') {
            $arguments += '-Verbose'
        }
        Invoke-CheckedCommand powershell.exe $arguments -ShowOutput
        New-StepResult -Message 'Bootstrap/setup child completed successfully'
    }
    $outcome = Start-StepExecution -Steps $steps -LogDirectory $logDirectory -Phase 'Download | validated bundle'
    Write-Verbose "Revision: $revision"
    Write-Host "Run logs: $logDirectory"
    if ($outcome.ExitCode) {
        exit $outcome.ExitCode
    }
} catch {
    Write-Error $_ -ErrorAction Continue
    exit 2
} finally {
    if ($applyLock) {
        $applyLock.Dispose()
    }
}
exit 0
