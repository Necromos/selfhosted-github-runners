# Self-hosted GitHub Actions runners on a single Mac

Two independent ways to run parallel CI jobs for macOS and iOS apps.

| Directory | What it sets up | Isolation | When to use it |
|---|---|---|---|
| [`host-runners/`](host-runners/README.md) | 3 `mac-build` runners and 1 `mac-ui` runner directly on macOS | none by default, optional sandbox for `mac-build` | trusted code, more than 2 jobs at once, a physical iPhone, full GPU access |
| [`tart-cilicon/`](tart-cilicon/README.md) | 2 `mac-vm` runners, each job in a fresh VM | a separate, disposable system | the default choice when 2 jobs at once are enough |

Each directory contains:

- `setup.sh`: installation and management (`install`, `start`, `stop`, `status`, `uninstall`)
- `.env.example`: configuration template, copied to `.env`
- `README.md`: secure setup, step by step

The directories do not depend on each other. Copy only the one you need to the runner machine.

## Quick start

You need an Apple silicon Mac and a **private** repository, or an organization. Read the rules below first.

**Runners on the host**, see [`host-runners/README.md`](host-runners/README.md) for the separate account to create first:

```bash
cd host-runners
cp .env.example .env      # set GITHUB_TARGET to owner/repo or your organization
./setup.sh install        # asks for a registration token from GitHub
./setup.sh status         # build-1: running, idle
```

```yaml
jobs:
  build:
    runs-on: [self-hosted, mac-build]   # or mac-ui for simulators and signing
```

**Disposable VMs**, see [`tart-cilicon/README.md`](tart-cilicon/README.md) for the GitHub App to create first:

```bash
cd tart-cilicon
cp .env.example .env      # set GITHUB_TARGET, GITHUB_APP_ID and GITHUB_APP_KEY
./setup.sh install        # downloads about 94 GB
```

```yaml
jobs:
  test:
    runs-on: [self-hosted, mac-vm]
```

Run everything from Terminal on the Mac itself, logged in on the login screen: not over SSH, `su` or `sudo -u`.

## Why it is built this way

- **Two setups:** VMs give every job a clean, isolated system, but Apple allows at most 2 macOS VMs per Mac. Runners on the host have no such limit, but their jobs share an account, simulators and a disk.
- **Separate `build` and `ui` runners:** simulators, UI tests and code signing do not cope well with parallel jobs. A single `ui` runner handles them one at a time while builds run in parallel.
- **Not both at once:** two VMs take 28 GB of RAM by default.

## Rules for both setups

1. **Private repositories only.** In a public repository, anyone can run code on this Mac through a pull request. The scripts refuse to install for a public repository. They do not check this for organizations: restrict access with a runner group instead (`RUNNER_GROUP` in `host-runners/.env`).
2. **Repository settings, Settings > Actions > General:**
   - turn off **Run workflows from fork pull requests**,
   - set the default `GITHUB_TOKEN` permissions to read-only,
   - turn on **Require actions to be pinned to a full-length commit SHA**.
3. **Anyone who can change a workflow can run any code on the runner.** Treat write access to the repository as access to this machine.
4. **Set `timeout-minutes`** on every job. A stuck job blocks its runner.
5. **Do not commit `.env` or `*.pem` files.** `.gitignore` excludes them.

## Tested with

`host-runners`: macOS 27.0, Xcode 27.3 and actions/runner 2.339.0 on Apple silicon, with real jobs. `tart-cilicon` with Cilicon 2.4.3 has so far been checked only against stubs, not with real VMs. Each setup has tests that run without GitHub, real services or VMs: see [CONTRIBUTING.md](CONTRIBUTING.md).

## Contributing, security and license

- [CONTRIBUTING.md](CONTRIBUTING.md): tests, conventions.
- [SECURITY.md](SECURITY.md): how to report a vulnerability privately.
- [CHANGELOG.md](CHANGELOG.md): changes.
- [MIT License](LICENSE).
