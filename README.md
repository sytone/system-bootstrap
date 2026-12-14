# system-bootstrap

## Running bootstrap

Run from a local checkout or select a remote revision:

```powershell
# Read-only configuration/prerequisite report. No downloads, logs, locks or writes.
pwsh -NoProfile -File .\Get-BootstrapAndRun.ps1 -Preflight `
    -ConfigurationPath C:\Config\systemconfiguration.json -ScriptsRoot C:\Scripts

# Apply system configuration using a pinned revision.
pwsh -NoProfile -File .\Get-BootstrapAndRun.ps1 -NonInteractive `
    -BootstrapCommit <full-40-character-commit-SHA> -SkipDesktopShortcut `
    -ConfigurationPath C:\Config\systemconfiguration.json -ScriptsRoot C:\Scripts
```

### Public parameters

| Entry point | Parameters |
| --- | --- |
| `Get-BootstrapAndRun.ps1` (5.1 or 7) | `-BootstrapCommit` (alias `-Revision`, full SHA only), `-LocalSource`, `-ConfigurationPath`, `-ScriptsRoot`, `-NonInteractive`, `-Preflight` (alias `-Plan`), `-SkipDesktopShortcut` |
| `Start-SystemBootstrap.ps1` (Windows PowerShell Desktop) | `-ConfigurationPath`, `-ScriptsRoot`, `-NonInteractive`, `-Preflight` |
| `Start-SystemSetup.ps1` (7+) | `-DomainOverride`, `-ConfigurationPath`, `-ScriptsRoot`, `-NonInteractive`, `-Preflight`, `-UpgradeAll`, `-MigrateLegacyPaths`, `-ReplaceTerminalSettings`, `-JobTimeoutSeconds` (1–3600, default 120) |

The launcher runs the installer stage in `powershell.exe`, then optionally setup in
`pwsh.exe`. With no revision, it resolves `main` **once** and fetches all bundle files
at that SHA. It never falls back to mutable-main files or an older cache on failure.
Libraries with import-time actions are rejected before evaluation. A remote revision
must contain all required bundle files and libraries; incomplete revisions are rejected.
Use `-LocalSource` to apply files from a local checkout.
`-LocalSource` and `-BootstrapCommit` are mutually exclusive. Local mode is an
**apply**, not a test mode; `SYSTEM_LOCAL_TEST=TRUE` selects the saved launcher's folder.
Preflight requires a complete local checkout; an `iex`-only invocation cannot
preflight without local libraries. The launcher preflight covers configuration;
use the phase-specific scripts' `-Preflight` for bootstrap/setup prerequisites.

An existing valid JSON configuration is required **before any writes**, even for a
new Git clone; provide a configuration outside a not-yet-cloned root. Paths must be
absolute file-system paths; `$env:NAME` references are expanded without evaluating
PowerShell. A non-Git root must already contain `powershell\defaultprofile.ps1`;
an existing Git-enabled root must be a repository. Booleans use one parser: TRUE/FALSE, YES/NO, Y/N, 1/0 (case-insensitive,
trimmed). Invalid values are errors; `"FALSE"` is never truthy.

### Configuration and setup defaults

- Existing environment-variable invocations and `SystemSetup` JSON names remain
  supported. Setup reads that JSON directly; it does not import logging/UI/settings
  modules just to validate it. Bootstrap installs the modules required by the shell profiles.
- PowerShell module installs search the repositories registered in the installing
  PowerShell session, without requiring `PSGallery` or changing repository trust
  policies. Required modules must be available from those repositories if not
  already installed; missing modules or repository access errors still fail the step.
- Profiles retain unrelated content. Only a marked managed loader block is updated
  (using the configured root); the exact old bootstrap loader line is replaced to
  avoid duplicate profile execution. Changes are atomic with sibling backups.
- No automatic directory or Machine-scope environment migration. Opt-in
  `MigrateLegacyPaths` supports only verified sibling `scriptsrepo -> Scripts`
  promotion and a verified compatibility junction, with rollback on failure.
  Custom roots are never migrated. Canonical paths are updated in the **process**
  only; review/persist User/Machine environment paths separately if desired.
- Scoop/WinGet default, machine and domain package lists are deduplicated. Scoop
  installs refresh inventory and upgrade only managed apps. `UpgradeAll=true` or
  `-UpgradeAll` explicitly opts into upgrading **all Scoop apps**. No wildcard cleanup.
  WinGet uses exact IDs, a JSON export inventory and silent/noninteractive installs;
  already installed IDs are skipped, not repeatedly installed or globally upgraded.
- Buckets use exact membership (`extras`, not `extra`). Scoop configuration
  supports Boolean values; arbitrary command arguments are not package IDs.
- Existing tools directories are never recursively removed. A mismatched tools link
  is an error requiring manual review. Terminal replacement needs
  `ReplaceTerminalSettings=true`/`-ReplaceTerminalSettings`; originals are moved to
  sibling backups, and failures restore them instead of deleting settings.
- `RunCustomization`, `UpdateHelp`, and `EnableElevationCache` default to false.
  Opted-in hooks run checked, no-profile children; hooks must propagate their own
  native failures with a nonzero exit. Help jobs are bounded, observed and removed.
  Elevation caching is scoped to administrative actions and disabled in `finally`.
- `-NonInteractive` never calls `Read-Host`. Automatic setup requires
  `SYSTEM_AUTO_RUN_SETUP=TRUE`; an absent value skips it unattended, an explicit
  FALSE skips it even interactively. Administrative unattended actions require
  an elevated shell. Scoop must first be installed
  unelevated if DSC/admin actions require a subsequently elevated run.

### Console output and verbosity

Apply phases show a clear heading, progress with `[step/total]`, and one concise
colored `SUCCEEDED`, `SKIPPED`, `FAILED` or `BLOCKED` line per action with elapsed
seconds. Each phase finishes with counts and total elapsed time, followed by its
run-log location. Child phases relay their output while running; they are not
hidden behind a silent parent command.

Use the common `-Verbose` parameter on any entry point, or set
`SYSTEM_LOGGING_LEVEL=VERBOSE`, to see captured command output, full diagnostics
and structured details. `-Verbose` is forwarded to bootstrap/setup child phases.
Default output keeps multi-line diagnostics in the JSON logs and displays only a
short first-line outcome. Fatal validation errors use PowerShell's error stream.

Console text uses ASCII and the host/information stream, not the success/data
stream. JSON results and logs contain typed step and phase records. Successful `-Preflight`/`-Plan`
prints **only JSON**, even with `-Verbose` or the legacy verbose environment flag;
no phase headings, progress or summary text is emitted.

### Results, cache and limits

Exit codes are `0` success/skipped, `1` execution failure, `2` invalid configuration,
failed preflight/acquisition/lock. Native installer failures retain their original
code in structured step JSON. Later steps are **Blocked**, not counted as additional
failed steps. Each phase writes all final step records and `summary.json` under
`%TEMP%\system-bootstrap\runs\<unique-run-id>`.
The launcher and bootstrap also record their final child dispatch step; child
failure codes are retained in those records and produce aggregate exit code 1.
Within a phase, later steps consume earlier results from memory, not environment
variables; full diagnostic details remain in the JSON logs.

Complete bundles are staged and atomically published under
`%TEMP%\system-bootstrap\versions\<commit-or-local-content-digest>`, with per-file
SHA-256 integrity checks. Corrupt caches fail closed; remove/review them explicitly.
A per-user file lock prevents simultaneous mutations by these entry points; each
phase releases its lock before launching the next separately locked phase (another
run may start between phases). Logs and caches are retained; no automatic pruning.
Desktop shortcuts invoke a local cached launcher at a **pinned revision**, not
`iwr main | iex`. Re-run the checkout launcher without a pin to request an update.
The desktop shortcut is updated in place without creating backup copies.

`-Preflight`/`-Plan` reports configuration and local prerequisites without applying
changes. Package inventory and remote availability are checked during apply.
Preflight does not simulate DSC, registry changes, Windows features or customization
hooks; review those actions before applying them. Revision pinning covers this
repository's bundle. Third-party installers fetch their dependencies from upstream
sources during apply.

The following environment variables need to be set to provide the path to the configuration used in bootstrap and your scripts root. Example commands are below.

```PowerShell

function senv($name, $value) {
    [System.Environment]::SetEnvironmentVariable($name, $value, "User")
    [System.Environment]::SetEnvironmentVariable($name, $value, "Process")
}

# Consumer
senv 'SYSTEM_SCRIPTS_ROOT' "$env:OneDriveConsumer\scripts"
senv 'SIMPLESETTINGS_CONFIG_FILE' "$env:SYSTEM_SCRIPTS_ROOT\systemconfiguration.json"

# Work or School
senv 'SYSTEM_SCRIPTS_ROOT' "$env:OneDriveCommercial\scripts"
senv 'SIMPLESETTINGS_CONFIG_FILE' "$env:SYSTEM_SCRIPTS_ROOT\systemconfiguration.json"

# External GIT repo
senv 'SYSTEM_GIT_ENABLED' 'TRUE'
senv 'SYSTEM_GIT_REPO' "https://github.com/name/scripts"
senv 'SYSTEM_SCRIPTS_ROOT' "$env:USERPROFILE\Scripts"
senv 'SIMPLESETTINGS_CONFIG_FILE' "$env:SYSTEM_SCRIPTS_ROOT\systemconfiguration.json"

senv 'SYSTEM_SKIP_WINGET_DSC' "TRUE"
senv 'SYSTEM_AUTO_RUN_SETUP' "TRUE"

iwr https://raw.githubusercontent.com/sytone/system-bootstrap/main/Get-BootstrapAndRun.ps1 | iex
```

## Configuration

The configuration retains the SimpleSettings-compatible `SystemSetup` JSON schema.
There is an example in this repo. Use the SimpleSettings module or a JSON editor to edit it.

### Configuring Scoop Config

To specify any scoop configuration you can use the command below to set a value, this will be checked and updated prior to any scoop application installation or update. Update as needed for your environment.

```PowerShell
Set-SimpleSetting -Section 'SystemSetup' -Name 'ScoopConfiguration' -DefaultValue @{
    "aria2-enabled" = "FALSE"
    "use_lessmsi" = "TRUE"
    "use_sqlite_cache" = "TRUE"
}
```

### Selecting a WinGet source

By default, managed WinGet inventory and installs keep WinGet's all-sources
behavior. To explicitly select an existing source for deterministic execution,
set the optional `SystemSetup.WinGetSource` in your configuration:

```json
{
  "SystemSetup": {
    "WinGetSource": "winget",
    "DefaultWinGetApps": ["7zip.7zip"]
  }
}
```

When supplied, the value must be a nonempty string. The same `--source` value is
used for inventory export, exact installs, and post-install verification.
Preflight reports `WinGetSource` (`null` when omitted); source availability is
checked by WinGet during execution. This does not add/remove sources, alter Store
behavior globally, or bypass certificate/security checks.

## Environment Variables

### SIMPLESETTINGS_CONFIG_FILE

Path to the existing `SystemSetup` JSON configuration file. The
`-ConfigurationPath` parameter overrides this environment variable.

```powershell
$env:SIMPLESETTINGS_CONFIG_FILE = 'C:\Config\systemconfiguration.json'
```

### SYSTEM_SCRIPTS_ROOT

Specifies the root directory for system scripts. If this is via OneDrive then it is the local path to your scripts directory. If scripts are coming from GIT then this is a local path the repo is cloned to.

Default: `$($env:USERPROFILE)\Scripts`, using the Windows-provided user profile directory.

Examples:

```PowerShell
# OneDrive Consumer
[System.Environment]::SetEnvironmentVariable('SYSTEM_SCRIPTS_ROOT', "$($env:OneDriveConsumer)\scripts", [System.EnvironmentVariableTarget]::User)
$env:SYSTEM_SCRIPTS_ROOT = "$($env:OneDriveConsumer)\scripts"

# OneDrive Commercial
[System.Environment]::SetEnvironmentVariable('SYSTEM_SCRIPTS_ROOT', "$($env:OneDriveCommercial)\scripts", [System.EnvironmentVariableTarget]::User)
$env:SYSTEM_SCRIPTS_ROOT = "$($env:OneDriveCommercial)\scripts"

# GIT
[System.Environment]::SetEnvironmentVariable('SYSTEM_SCRIPTS_ROOT', "$($env:USERPROFILE)\Scripts", [System.EnvironmentVariableTarget]::User)
$env:SYSTEM_SCRIPTS_ROOT = "$($env:USERPROFILE)\Scripts"
```

### SYSTEM_LOGGING_LEVEL

Set to `VERBOSE` to see captured command diagnostics and details on the verbose
stream, including child phases. Alternatively use the common `-Verbose` parameter.
Default output is concise phase/step status; JSON logs retain full details either way.

Default: `INFO`

### SYSTEM_AUTO_RUN_SETUP

To automatically run the setup without prompt set `$env:SYSTEM_AUTO_RUN_SETUP` to `'TRUE'` or `'Y'`

```PowerShell
[System.Environment]::SetEnvironmentVariable('SYSTEM_AUTO_RUN_SETUP', "TRUE", [System.EnvironmentVariableTarget]::User)
$env:SYSTEM_AUTO_RUN_SETUP = "TRUE"
```

### SYSTEM_SKIP_WINGET_DSC

To skip the WinGet DSC running on bootstrap `$env:SYSTEM_SKIP_WINGET_DSC` to `'TRUE'` or `'Y'`

```PowerShell
[System.Environment]::SetEnvironmentVariable('SYSTEM_SKIP_WINGET_DSC', "TRUE", [System.EnvironmentVariableTarget]::User)
$env:SYSTEM_SKIP_WINGET_DSC = "TRUE"
```

### SYSTEM_SKIP_DESKTOP_SHORTCUT_CREATION

By default a desktop shortcut invokes the local versioned launcher at the acquired
commit. To disable it, use `-SkipDesktopShortcut` or set
`SYSTEM_SKIP_DESKTOP_SHORTCUT_CREATION=TRUE` (FALSE permits creation).

```PowerShell
[System.Environment]::SetEnvironmentVariable('SYSTEM_SKIP_DESKTOP_SHORTCUT_CREATION', "TRUE", [System.EnvironmentVariableTarget]::User)
$env:SYSTEM_SKIP_DESKTOP_SHORTCUT_CREATION = "TRUE"
```

## Local Powershell Repository

To make scripts a bit more portable, this uses a local PSRepository. The packages are all stored in `{onedrive work/personal}/localpsgallery` and published to that location or installed from that location. It is a simple way to manage your personal scripts and have history if you want.

To use this create a folder where you want to master your power shell scripts to be used across machines, this can be in a cloud based store like OneDrive, currently only OneDrive is supported but others could be added if there are ENV variables available. You could use a git repo but again that is not supported in the scripts currently.

In this folder create a management directory and copy the files from the management folder in this repo to that folder.

- Add-NewScrIpt - Creates a new script in the folder below management with the right headers to allow publishing.
- Install-AllLocalScripts.ps1 - Installs all scripts in the repo to the local machine.
- Publish-ScriptLocally.ps1 - Publishes all scripts in the local folder to the repo.
- Register-LocalPSRepository.ps1 - Registers the local repo so powershell can use it.

## Script directory structure

There are some conventions with this script. Under the scripts root it is expected to have folders per area/language. So for powershell the expected folder is `powershell`. Under this folder for powershell there is expected to be three subfolders. There are

- CoreFunctions
- CoreModulesAuto
- CoreModulesManual

If they do not exist the script creates them. CoreFunctions contains all your script that you write. CoreModulesAuto/Manual is where you put any customer modules, anything in the Auto folder will be automatically imported as a module.

## Testing Locally

These commands parse or run only pure/mocked paths. Use an **already installed**
Pester 5.4.0; no dependency installs or provisioning are needed locally:

```powershell
pwsh -NoProfile -File .\tests\Test-Parse.ps1
powershell -NoProfile -File .\tests\Test-Parse.ps1
Import-Module Pester -RequiredVersion 5.4.0
$result = Invoke-Pester -Path .\tests\Reliability.Tests.ps1 -Output Detailed -PassThru
if ($result.FailedCount -or $result.Result -ne 'Passed') { exit 1 }
Import-Module PSScriptAnalyzer
Invoke-ScriptAnalyzer -Path . -Recurse -Severity Error
```

CI runs both parsers and the mocked suite on Windows; its Pester dependency setup
is confined to the CI runner. Never use `SYSTEM_LOCAL_TEST` as a safe test harness:
it applies local payloads unless `-Preflight` is also specified.

For real clean-slate provisioning in an isolated guest, see the [Windows Sandbox test guide](tests/Sandbox/README.md):

```powershell
pwsh -NoProfile -File .\tests\Sandbox\Start-SandboxTest.ps1 -ScriptsRoot C:\Scripts
```
