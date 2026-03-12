# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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
