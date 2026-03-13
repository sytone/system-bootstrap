## Description

<!-- Briefly describe what this pull request does and why. -->

## Type of Change

- [ ] Bug fix
- [ ] New feature / enhancement
- [ ] Refactor / code cleanup
- [ ] Documentation update
- [ ] CI / workflow change

## Checklist

Please ensure all of the following are completed before requesting review:

- [ ] **CHANGELOG.md has been updated** with a summary of changes under `[Unreleased]`.
- [ ] **Version has been bumped** in `CommonLibrary.ps1` (`$version`) following [Semantic Versioning](https://semver.org/):
  - Patch (`x.x.N`) for backward-compatible bug fixes.
  - Minor (`x.N.0`) for backward-compatible new features.
  - Major (`N.0.0`) for breaking changes.
- [ ] Existing functionality is not broken (scripts remain idempotent).
- [ ] Any new environment variables or behavior changes are documented in `README.md`.
