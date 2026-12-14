# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Read-only `-Preflight` reports, normalized configuration/path validation,
  noninteractive entry points, typed step/run JSON and deterministic exit codes.
- Pinned-commit/local-digest immutable bundle cache, atomic staging, per-run logs,
  apply locking, mocked Pester regression tests and dual PowerShell parser CI.
- Repeatable Windows Sandbox smoke tests of both local checkouts, with a synthetic
  configuration, read-only source staging, multiple actual apply passes, inventory
  and profile/link assertions, JSON results, transcripts and an HTML report.
- Optional `SystemSetup.WinGetSource` selects one source consistently for package
  inventory and exact installs; omitted settings retain all-sources behavior.

### Fixed

- PowerShell module installs use registered repositories without requiring
  `PSGallery` or changing repository trust policies.
- Desktop shortcut refreshes no longer leave backup copies on the desktop.
- Unchecked installer/DSC/module/hook native exit codes, positional success results,
  blocked-step failure inflation and missing downloader final-step logs.
- FALSE/1 Boolean parsing, exact Scoop bucket membership (`extras`), duplicate
  package installs, stale inventories and unattended setup prompts.
- Profile overwrites/hardcoded roots, unverified junction migration, destructive
  Terminal/tools replacement and unobserved help/elevation cleanup.
- Clean-machine bootstrap ordering: install Git before Scoop's first self-update,
  then refresh status before applying managed Git upgrades.
- Complete native stderr capture and original exit codes on Windows PowerShell
  5.1 as well as PowerShell 7, without treating exit-zero diagnostics as failures.
- Fresh Scoop settings explicitly apply the desired Boolean when the exact
  requested key is unset; ambiguous or invalid responses still fail closed.

### Changed

- Bumped version to `1.3.1` for repository selection and desktop shortcut fixes.
- Version 1.3.0; profiles use atomic managed-block updates with backups.
- Managed-only Scoop upgrades by default; upgrade-all, legacy migration, Terminal
  replacement, customization, help updates and elevation cache require opt-in.
- No implicit Machine-scope environment migration or wildcard package cleanup.
- WinGet installs exact missing IDs silently. Desktop shortcuts run local pinned
  launchers. See README for supported flags, phase locking and preflight limitations.
- Consistent four-space PowerShell formatting, focused help and safety comments,
  colored ordinal progress, elapsed times and concise phase summaries. Verbose
  diagnostics remain opt-in; preflight stdout remains machine-readable JSON.

## [1.2.0] - 2026-03-12

### Fixed

- Fixed `Set-EnvironmentVariable` calls in `Start-SystemSetup.ps1` that referenced a function
  only available in the bootstrap context, not in the setup script's separate process.

### Added

- **Migrate Legacy Environment Variables** section in `Start-SystemSetup.ps1`: detects whether
  `SYSTEM_SCRIPTS_ROOT` or `SIMPLESETTINGS_CONFIG_FILE` are set to the retired `scriptsrepo`
  path at the User or Machine scope and automatically updates them to the current `Scripts` path.
  Uses `Join-Path` to build the updated value cleanly, avoiding any double-slash issues when the
  value includes a sub-path (e.g. `scriptsrepo\systemconfiguration.json`). The check is purely
  string-based so it works regardless of whether the target file/directory currently exists.
  This ensures existing installs are fully migrated even when the env vars were persisted before
  the symlink/junction change.

### Changed

- Bumped version to `1.2.0` in `CommonLibrary.ps1`.
- Updated `README.md` default and example paths for `SYSTEM_SCRIPTS_ROOT` from the legacy
  `scriptsrepo` directory to the current `Scripts` directory.
- Added `.github/pull_request_template.md` requiring changelog and version bump checks on every
  pull request.

## [1.1.1] - 2026-03-12

### Changed

- Cloned git repository directly into `~/Scripts`; migrated existing `scriptsrepo` junction to
  be a backward-compatibility junction pointing at `Scripts`.

## [1.1.0] - 2025-01-01

### Added

- Initial public release of system-bootstrap scripts.
- `Get-BootstrapAndRun.ps1` entry point.
- `Start-SystemBootstrap.ps1` for installing foundational tools (Scoop, Git, gsudo, pwsh, WinGet).
- `Start-SystemSetup.ps1` for full system configuration driven by SimpleSettings JSON.
- `CommonLibrary.ps1` shared utilities.
- `basesystem.dsc.yaml` Windows DSC configuration.
