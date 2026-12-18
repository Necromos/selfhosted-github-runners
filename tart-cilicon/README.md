# Disposable VMs: Tart and Cilicon

Each job gets a fresh macOS VM with Xcode, deleted when the job ends. By default, 2 VMs labeled `mac-vm` run at once.

- **[Tart](https://github.com/openai/tart)** downloads the system image and creates the template VMs from it.
- **[Cilicon](https://github.com/traderepublic/Cilicon)** repeats one cycle: clone the template, register a runner, run one job, delete the clone.

Cilicon handles one VM per instance, so the script starts two instances. Its authors do not officially support this. If you run into problems, set `VM_COUNT=1`.

## What is where

| Path | Contents |
|---|---|
| `setup.sh` | installation and management |
| `.env` | configuration and the path to the key, not the key itself |
| `cilicon/` | the Cilicon app, its generated configuration and logs |
| `~/.tart/cache` | the downloaded image |
| `~/.tart/vms/cilicon-1`, `cilicon-2` | template VMs |
| `~/.tart/cilicon-clones` | clones used by current jobs |
| `~/Library/LaunchAgents/local.cilicon-*` | services that start Cilicon at login |
| `tests/setup-test.sh` | checks `setup.sh` against stubs, without GitHub, Tart or VMs |

## Requirements

- An Apple silicon Mac with a macOS version that can run the image (macOS 27 by default).
- 48 GB of RAM for the default settings. On a smaller machine, lower `VM_RAM_GB` or `VM_COUNT`.
- About 154 GB of free disk space: 94 GB for the image and 60 GB of headroom. To use an external APFS disk, set `TART_STORAGE`.
- `jq`, and Homebrew if Tart is not installed yet. `gh` is not needed.

## Secure setup

### 1. Choose the machine

Preferably use a Mac dedicated to CI. If a VM does not stop within 30 seconds, **Cilicon restarts the whole computer**, which can cause unsaved work to be lost.

### 2. Create a GitHub App

1. In your account or organization settings, open **Developer settings > GitHub Apps > New GitHub App**.
2. Turn off the webhook and grant a single permission:
   - for a repository: **Administration: Read and write**,
   - for an organization: **Self-hosted runners: Read and write**.
3. Install the app with **Only select repositories** and choose only the ones you need.
4. Generate a private key and move it outside this directory:

   ```bash
   mkdir -p ~/.config/cilicon
   mv ~/Downloads/<name>.private-key.pem ~/.config/cilicon/github-app.pem
   chmod 700 ~/.config/cilicon
   chmod 600 ~/.config/cilicon/github-app.pem
   ```

> **Warning:** `Administration` allows changing repository settings, not just runners. Protect this key like an administrator password. If you have an organization, register the runners there, because that needs a narrower permission.

The key stays on the host. Only a short-lived registration token reaches the VM.

### 3. Install

Log in to the account on the login screen, not over SSH, `su` or `sudo -u`. In Terminal:

```bash
cp .env.example .env    # set GITHUB_TARGET and GITHUB_APP_ID
./setup.sh install
```

Before it downloads the image, the script checks the key against GitHub and the free disk space, and sets the key's permissions to `600`. If macOS asks whether Cilicon may access the local network, allow it: Cilicon cannot connect to the VMs otherwise.

### 4. Restrict the network

The VMs use NAT, so a job can reach this Mac and your local network. The script does not block this.

- Put the Mac on a separate VLAN or guest network with no access to your NAS, router or other computers.
- Turn off services you do not need in **System Settings > General > Sharing**.

The VMs have a well-known login, `admin`/`admin`, which Cilicon uses to connect. Do not expose them to the network.

### 5. Set up the workflow

```yaml
jobs:
  test:
    runs-on: [self-hosted, mac-vm]
    timeout-minutes: 45
    steps:
      - uses: actions/checkout@v7   # pin to a full commit SHA
      - run: xcodebuild test -scheme App -destination 'platform=iOS Simulator,name=<simulator>'
```

Tests on a physical iPhone and Docker do not work in these VMs. Metal features are limited.

## Maintenance

- **After a restart,** unlock the disk and log in. Cilicon then starts by itself. Do not turn off FileVault to avoid this.
- **To prevent sleep on power,** run `sudo pmset -c sleep 0`.
- **Changing the Xcode version:** changing `VM_IMAGE` alone does not replace existing templates. Run `./setup.sh uninstall`, change `VM_IMAGE` and install again. To free up space, delete the old image with `tart delete <image>`.
- **Updating Cilicon:** the script installs a pinned version and checks its SHA-256. The release is ad-hoc signed, so the checksum is the only check. To update, review the new release, set `CILICON_VERSION`, `CILICON_ASSET` and `CILICON_SHA256` in `.env`, then run `install`.
- **`stop` and `uninstall`** interrupt running jobs. `install` asks before restarting running VMs.
- **Lowering `VM_COUNT`:** `install` offers to delete the template VM that is no longer used.
- **If the key leaks,** delete it in the GitHub App settings and generate a new one.
