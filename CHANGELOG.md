# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## Unreleased

### Added

- `host-runners`: 3 `mac-build` and 1 `mac-ui` GitHub Actions runners as LaunchAgents on one Mac, with per-runner DerivedData and SwiftPM directories and a job-started hook.
- `host-runners`: optional macOS sandbox for the `mac-build` runners (`BUILD_SANDBOX=1`).
- `host-runners`: sandboxed jobs can mount disk images at `/Volumes/<UUID>`, which Sparkle's `generate_appcast` needs.
- `host-runners`: `status` shows whether each runner is running a job.
- `tart-cilicon`: 2 ephemeral macOS VMs per Mac with Tart and a pinned Cilicon release, authenticated with a GitHub App.
- Tests for both setups that run without GitHub, real services or VMs.

`host-runners` tested with macOS 27.0, Xcode 27.3 and actions/runner 2.339.0. `tart-cilicon` with Cilicon 2.4.3 checked only against stubs so far.
