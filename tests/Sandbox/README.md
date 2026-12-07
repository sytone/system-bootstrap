# Clean-slate Windows Sandbox tests

Validate the local scripts and bootstrap checkouts in a clean Windows Sandbox guest:

```powershell
pwsh -NoProfile -File .\tests\Sandbox\Start-SandboxTest.ps1 `
    -ScriptsRoot 'C:\Users\me\Scripts'
```

Requires PowerShell 7 on an interactive Windows host with Windows Sandbox already
enabled, virtualization available, and internet access in the guest. The runner
never elevates, enables host features, installs host tools, or closes another
user's Sandbox. Public downloads can take several minutes; the default deadline
is 45 minutes per guest.

## Repeat, inspect, or launch manually

```powershell
# Three separate clean guests, each applying the setup twice.
.\tests\Sandbox\Start-SandboxTest.ps1 -ScriptsRoot C:\Scripts -RepeatCount 3

# Keep a failed or successful guest available for inspection.
.\tests\Sandbox\Start-SandboxTest.ps1 -ScriptsRoot C:\Scripts -KeepOpen

# Prepare only. Double-click the printed test.wsb to run it yourself.
.\tests\Sandbox\Start-SandboxTest.ps1 -ScriptsRoot C:\Scripts -PrepareOnly

# Explicit local checkout and output location; more repeat-apply passes.
.\tests\Sandbox\Start-SandboxTest.ps1 -ScriptsRoot C:\Scripts `
    -BootstrapRoot D:\repos\gh\system-bootstrap -ResultsRoot C:\SandboxTestResults `
    -SetupPasses 3 -TimeoutMinutes 60
```

The Windows 11 Sandbox CLI is preferred and closes only the caller-selected guest
GUID. Older hosts use `WindowsSandbox.exe`; they must have no existing legacy
Sandbox open. `-UseLegacyLauncher` exercises that path explicitly. A manually
launched prepared guest stays open; close it after reviewing the exported files.

Each invocation takes a fresh snapshot. Reusing a prepared `.wsb` launches a clean
guest again but uses the same immutable snapshot and results location. Prepare
again after source changes, and use the host runner for isolated result histories.

## What is tested

The synthetic configuration intentionally contains duplicate package/bucket
declarations. It installs the bootstrap prerequisites plus Scoop 7zip/aria2 and
WinGet `7zip.7zip`, but **not your personal package list**. Its explicit
`WinGetSource = "winget"` scopes package discovery/install/export to the community
source; an unavailable Microsoft Store REST endpoint cannot block this scenario.
No sources are removed, and certificate/hash checks remain enabled.

1. Verify every staged source file against its SHA-256 manifest.
2. Run acquisition and installer preflight, including the Scoop elevation gate.
3. Install the clean guest's Scoop prerequisite. Sandbox commonly gives WDAG an
   elevated token; only the guest test uses the official installer's `-RunAsAdmin`.
   Production bootstrap requires an unelevated Scoop installation.
4. Run the `Get-BootstrapAndRun.ps1` local-source chain at least twice:
   acquisition, Windows PowerShell bootstrap, then PowerShell 7 system setup.
5. Require complete, successful typed summaries for every phase and every pass.
6. Verify exact package inventory, one managed profile block, preserved unmanaged
   profile content, and a verified PowerShell tools junction.
7. Compare package versions, profile bytes/backups, links, Git settings and source
   hashes after each repeat apply.
8. Load the installed managed profile in another PowerShell 7 shell and verify
   its marker, checkout paths, scripts drive, retained location and deduplicated PATH.
9. Check invalid configuration exits with code 2 before changing the profile.

The test provisions the guest using a synthetic configuration. DSC, Windows features,
reboots, elevation caching, terminal replacement, local galleries and customization
scripts are disabled. Test scope is local bootstrap and shell setup.

## Results and automation

Default output: `%LOCALAPPDATA%\system-bootstrap\sandbox-tests\<run-guid>\`.
Only `input` (read-only) and that run's `results` (writable) are mapped. Clipboard,
microphone, camera and printer redirection are disabled. No repository root,
home directory, Git history, credentials, personal JSON, AI assets or installed
host tools are mapped. Networking is enabled for public package downloads.

The host prints stage transitions and preserves:

- `results\host-result.json`: authoritative host validation/cleanup result.
- `results\result.json`: guest assertions and complete phase summaries.
- `results\report.html`: readable report.
- `results\guest.log`, `apply-*.log`, `*.stderr`: execution diagnostics.
- `results\state-*.json`: repeat-apply inventory/state snapshots.
- `results\all-phase-logs`: partial or complete native bootstrap JSON records.
- `input\sandbox-test.json`: source hashes and the requested test passes.
- `test.wsb`: standalone launch configuration.

Host exit codes: **0** passed/prepared, **1** guest/assertion failure, **2**
launch, timeout, acquisition or host validation/cleanup failure. `-PrepareOnly`
exits after staging files, without running guest validation. For automation, wait
for the host runner to exit and inspect `host-result.json`, which includes host
validation and cleanup failures as well as the guest result.

Failed attempts retain their logs. Remove only individual completed run folders
you no longer need; the runner does not recursively clear a shared output root.

## Fast host-side regressions

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path .\tests\Sandbox\Sandbox.Tests.ps1"
```

These tests validate isolation, source staging, result rejection and the guest-only
safety guard. They do not install anything or launch Sandbox.
