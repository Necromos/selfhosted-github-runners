# Security policy

These scripts run CI jobs on a Mac, so a flaw in them can expose that machine.

## Reporting a vulnerability

Report it privately through GitHub: open the **Security** tab of this repository and choose **Report a vulnerability**. Do not open a public issue.

Include the setup (`host-runners` or `tart-cilicon`), the macOS and Xcode versions, and the steps to reproduce.

## In scope

- A way out of the optional `mac-build` sandbox (`host-runners/sandbox/build.sb`) that the README does not already list as possible.
- A way for a job to make `setup.sh` run its code outside the sandbox, or with the user's terminal.
- Secrets (registration tokens, the GitHub App key) exposed to jobs, logs or other accounts.
- The runner archive or the pinned Cilicon release used without checking its checksum.

## Known limits

The README of each setup lists what it does not protect against, for example that sandboxed jobs can read the environment of other jobs on the same account, and that `sandbox-exec` is deprecated by Apple. Also known: the Tart VM image is pulled by tag, not by digest, Tart comes from a Homebrew tap without a pinned version, and the runner's checksum comes from the same GitHub release as the file. These are not vulnerabilities in this project, but better solutions are welcome as pull requests.
