# Contributing

Issues and pull requests are welcome. For security problems, follow [SECURITY.md](SECURITY.md) instead.

## Before you open a pull request

Run the tests on an Apple silicon Mac. They use stubs for GitHub, `launchctl`, Tart and the runner package, so they register nothing and create no real services or VMs:

```bash
host-runners/tests/setup-test.sh
host-runners/tests/sandbox-test.sh
tart-cilicon/tests/setup-test.sh
```

`sandbox-test.sh` uses the real macOS sandbox. Run it again after any change to `host-runners/sandbox/build.sb`, and for a change that affects builds, also build a real Xcode project inside the sandbox.

Check the scripts with [ShellCheck](https://www.shellcheck.net):

```bash
shellcheck host-runners/setup.sh host-runners/hooks/*.sh host-runners/tests/*.sh tart-cilicon/setup.sh tart-cilicon/tests/*.sh
```

CI runs both on every pull request.

## Conventions

- **Bash 3.2.** The scripts must run with the `/bin/bash` that ships with macOS, under `set -euo pipefail`.
- **No new dependencies.** Only tools that come with macOS, Xcode or the runner, plus Homebrew for Tart.
- **Secrets** never go into command-line arguments, which other processes can read with `ps`. Pass them through the environment or standard input.
- **Files that jobs can write** must never be executed, sourced or followed as symlinks by `setup.sh` outside the sandbox.
- **Docs** are in English. Keep the READMEs in step with the code: what is blocked, what is still possible, and what the user has to do.
- **Commits** follow [Conventional Commits](https://www.conventionalcommits.org): `feat:`, `fix:`, `docs:`, `test:`, `chore:`.
