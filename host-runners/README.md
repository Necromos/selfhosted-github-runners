# Runners directly on macOS

The script registers 3 runners labeled `mac-build` and 1 labeled `mac-ui`. Each runs as a separate LaunchAgent of the current user, created by `setup.sh` itself.

> **Warning:** jobs are not isolated by default. They have all the permissions of the account the runners use, and malicious code can outlive its job. Use this setup for trusted code only.

## What is where

| Path | Contents |
|---|---|
| `setup.sh` | installs and manages the runners |
| `.env` | configuration, no secrets |
| `hooks/job-started.sh` | before each job, clears the runner's DerivedData and old files in its `TMPDIR`, and fails the job if less than 20 GB of disk space is free |
| `sandbox/` | optional sandbox profile for `mac-build` and the Xcode settings it needs |
| `runners/<name>/app` | the runner, its credentials and its work directory |
| `runners/<name>/derived-data`, `spm` | separate caches, so that parallel builds do not break each other |
| `runners/<name>/tmp`, `sandboxed` | sandboxed runners only: their `TMPDIR`, and a marker that keeps them sandboxed |
| `tests/` | checks for `setup.sh` and the sandbox, run without GitHub |
| `~/Library/LaunchAgents/local.github-runner.*` | the services |
| `~/Library/Logs/local.github-runner.*` | service logs |

## Secure setup

### 1. Prepare a separate account

On the administrator account:

1. In **System Settings > Users & Groups**, add a **Standard** account, for example `ci`. Do not sign it in to an Apple Account, and do not keep SSH keys or tokens on it.
2. Block other accounts from your home directory. By default it is readable by the `staff` group, which includes `ci`:

   ```bash
   chmod 700 ~
   ```

3. Prepare Xcode, because `ci` is not allowed to:

   ```bash
   sudo xcodebuild -license accept
   sudo xcodebuild -runFirstLaunch
   ```

   If you get an error about Command Line Tools, select Xcode first: `sudo xcode-select -s /Applications/Xcode.app`.

4. From the repository root, copy the directory before installing anything in it:

   ```bash
   sudo cp -R host-runners /Users/ci/
   sudo chown -R ci:staff /Users/ci/host-runners
   ```

### 2. Install the runners

Log in to `ci` through the login screen, not over SSH, `su` or `sudo -u`: the runners need `ci`'s own login session, and the script refuses to run without it. Fast user switching is fine. In Terminal:

```bash
cd ~/host-runners
cp .env.example .env    # set GITHUB_TARGET
./setup.sh install
```

The script uses `gh` if it is logged in. Otherwise it shows the address of the page where you can copy a registration token. Paste the token in the terminal: it expires after an hour and is not stored anywhere. To skip the question, set `RUNNER_TOKEN` (and `RUNNER_REMOVE_TOKEN` for removal) in the environment.

For an organization, set `RUNNER_GROUP` in `.env` to a runner group that only your private repositories can use.

If an earlier version of this script installed the runners with `svc.sh`, `install` replaces those services.

Do not log in to `gh` on the `ci` account. Jobs could use that login.

### 3. Set up the workflow

```yaml
jobs:
  build:
    runs-on: [self-hosted, mac-build]
    timeout-minutes: 30
    steps:
      - uses: actions/checkout@v7   # pin to a full commit SHA
      - run: |
          xcodebuild build -scheme App \
            -derivedDataPath "$CI_DERIVED_DATA" \
            -clonedSourcePackagesDirPath "$CI_SPM_DIR" \
            -jobs "$CI_XCODE_JOBS" \
            $CI_XCODEBUILD_FLAGS
```

`$CI_XCODEBUILD_FLAGS` is empty unless the sandbox is on. Leave it unquoted.

- **`mac-build`:** builds, and tests that start neither a simulator nor the app.
- **`mac-ui`:** simulators, UI tests, running the macOS app and code signing. Keep `UI_COUNT` at 1, otherwise these jobs no longer run one at a time.
- **Code signing:** keep the certificate in GitHub secrets. Import it into a temporary keychain and delete that keychain in an `if: always()` step, as described in [GitHub's guide](https://docs.github.com/en/actions/how-tos/deploy/deploy-to-third-party-platforms/sign-xcode-applications).
- **Tools:** do not change anything globally in a job (`brew upgrade`, `xcode-select`). It would change the environment of the other jobs.

### 4. Optional: sandbox the `mac-build` runners

Set `BUILD_SANDBOX=1` in `.env`, run `./setup.sh install`, then `./setup.sh stop && ./setup.sh start`. Restarting interrupts running jobs. The `mac-ui` runner is never sandboxed, because simulators start programs outside the sandbox anyway.

The sandbox uses macOS's built-in `sandbox-exec`. It is meant to limit the damage from a malicious dependency:

| Blocked | Still possible |
|---|---|
| reading home directories, except the Git configuration and some of `~/Library` | reading this runner's own files and credentials |
| reading or changing other runners, `setup.sh` and the sandbox profile | changing this runner's own files, which affects its later jobs |
| writing to `/tmp` | listing the directories above the runner (names only) |
| writing outside this runner, except the account's temporary and cache directories under `/var/folders`, the SwiftPM cache and disk images mounted at `/Volumes/<UUID>` | changing those shared temporary and cache directories, and disk images mounted that way |
| starting apps, simulators and LaunchAgents, changing preferences (`defaults write`) | using the network, including your local network |
| the Docker socket, the SSH agent, stopping or debugging processes of other runners, typing into the terminal that ran `setup.sh` | listing all processes of the account and **reading their environment variables** |

> **Warning:** this is an extra layer, not a security boundary like a VM. Apple marks `sandbox-exec` as deprecated, and a determined attacker may find a way out. Keep the separate account, and use [`tart-cilicon`](../tart-cilicon/README.md) for untrusted code.

> **Warning:** a sandboxed job can still reach `mac-ui` jobs on the same account. It can read the environment variables of their processes, including secrets passed through `env:`. It can also leave files in the temporary and cache directories they use. The sandbox cannot block this. To separate them, install `mac-ui` on a second macOS account: there set `BUILD_COUNT=0`, and on the first account `UI_COUNT=0`.

What changes in jobs:

- **Swift packages:** macOS does not allow a sandbox inside a sandbox, so Xcode and SwiftPM must not start their own. `xcodebuild` needs `$CI_XCODEBUILD_FLAGS`. `swift build` and `swift test` need `--disable-sandbox`.
- **Build settings:** `sandbox/xcode.xcconfig` is applied to every `xcodebuild` automatically. It turns off script sandboxing and the sandbox for Swift macros, overriding project settings.
- **Simulators do not work.** Building for iOS does, but it prints `CoreSimulatorService connection became invalid`. You can ignore this message.
- **Temporary files** go to the runner's own `TMPDIR`. `/tmp` is not writable, so steps that write there directly fail: use `$TMPDIR` or `$RUNNER_TEMP`.
- **Do not pass `-packageCachePath`** to `xcodebuild`: with it, SwiftPM starts its own sandbox and package resolution fails.
- **Other tools** cannot write to their caches in the home directory, for example `~/.cocoapods` or `~/.npm`. Move the cache with the tool's own setting, or add the path to `sandbox/build.sb`.
- **Preferences** cannot be changed, so `defaults write` fails. Pass settings to `xcodebuild` as arguments instead.
- **Code signing** belongs on `mac-ui`. Keychain files are not readable here.

To turn the sandbox off again, run `./setup.sh uninstall` first, then set `BUILD_SANDBOX=0` and install. `install` refuses otherwise, because files changed by an earlier job would run without the sandbox.

To check the sandbox on this Mac, for example after a macOS update or after you change the profile, run `tests/sandbox-test.sh`.

## Maintenance

- **After a restart,** unlock the disk and log in to `ci`. The runners start only then. Do not turn off FileVault to avoid this.
- **Once `ci` is logged in,** you can switch to your own account, but do not log `ci` out. UI tests may need the active session, so check that they work this way.
- **To prevent sleep on power,** run `sudo pmset -c sleep 0`.
- **Updates:** the runner updates itself. Run `./setup.sh stop` before updating macOS or Xcode.
- **`stop` and `uninstall`** interrupt running jobs.
- **Lowering `BUILD_COUNT` or `UI_COUNT`:** `install` offers to remove the runners above the new count.
- **If a runner does not start,** `./setup.sh status` shows its state, and `busy` while it runs a job, and `~/Library/Logs/local.github-runner.*` its output. `./setup.sh start` restarts runners that stopped.
- **If you suspect a compromise,** replace the secrets used in jobs and delete the whole `ci` account. Reinstalling the runners is not enough.
