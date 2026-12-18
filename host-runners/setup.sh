#!/bin/bash
# Sets up GitHub Actions runners directly on this Mac, without VMs.
# Jobs run with all permissions of the current user. Use trusted, private repositories only.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
RUNNERS_DIR="$ROOT/runners"
HOOK="$ROOT/hooks/job-started.sh"
SANDBOX_DIR="$ROOT/sandbox"
AGENTS="$HOME/Library/LaunchAgents"
DOMAIN="gui/$(id -u)"
# Includes a hash of this directory, so two copies of this setup do not touch each other's services.
# Runner names on GitHub do not include it: give each copy its own GITHUB_TARGET.
LABEL_PREFIX="local.github-runner.$(printf '%s' "$ROOT" | shasum | cut -c 1-8)"
CURL=(curl --connect-timeout 15 --max-time 60)
DOWNLOAD=""

log() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
cleanup() { if [ -n "$DOWNLOAD" ]; then rm -rf "${DOWNLOAD:?}"; fi; }
trap cleanup EXIT

usage() {
  cat <<EOF
Usage: $0 <command>

  install    download, register and start the runners (safe to re-run)
  start      start all runners
  stop       stop all runners; a running job is interrupted
  status     show local services and which runners are running a job
  uninstall  stop, unregister and delete all runners

GitHub access: the script uses gh if it is installed and logged in, otherwise it asks for
a token from the GitHub website. Set RUNNER_TOKEN (registration) or RUNNER_REMOVE_TOKEN
(removal) to skip the question.
EOF
}

ask() { # question; succeeds on yes
  local answer
  read -r -p "$1 [y/N] " answer || die "No terminal to answer: run this in Terminal."
  [ "$answer" = "y" ] || [ "$answer" = "Y" ]
}

confirm() { ask "$1" || die "Cancelled."; }

load_config() {
  [ -f "$ROOT/.env" ] || die "Missing $ROOT/.env. Copy .env.example to .env and fill it in."
  # shellcheck source=/dev/null
  . "$ROOT/.env"
  [ -n "${GITHUB_TARGET:-}" ] || die "Set GITHUB_TARGET in .env."
  BUILD_COUNT="${BUILD_COUNT:-3}"
  UI_COUNT="${UI_COUNT:-1}"
  BUILD_SANDBOX="${BUILD_SANDBOX:-0}"
  RUNNER_GROUP="${RUNNER_GROUP:-}"
  XCODE_APP="${XCODE_APP:-/Applications/Xcode.app}"
  XCODE_JOBS="${XCODE_JOBS:-4}"
  RUNNER_PATH="${RUNNER_PATH:-/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin}"
  case "$BUILD_SANDBOX" in 0 | 1) ;; *) die "BUILD_SANDBOX must be 0 or 1." ;; esac
  local name
  for name in BUILD_COUNT UI_COUNT XCODE_JOBS; do
    case "${!name}" in '' | *[!0-9]* | 0?*) die "$name must be a whole number without leading zeros." ;; esac
  done
  case "$GITHUB_TARGET" in
    */*)
      API="repos/$GITHUB_TARGET"
      [ -z "$RUNNER_GROUP" ] || die "RUNNER_GROUP works only for organizations."
      ;;
    *) API="orgs/$GITHUB_TARGET" ;;
  esac
}

# launchd must see this account's own login session: su, sudo -u and SSH do not provide one.
require_gui_session() {
  local user home
  user="$(id -un)"
  home="$(dscl . -read "/Users/$user" NFSHomeDirectory 2>/dev/null | awk '{ print $2 }')" ||
    die "Cannot read the home directory of $user. Use a local account."
  [ "$HOME" = "$home" ] ||
    die "HOME is $HOME, but the home of $user is $home. Do not use sudo -u: log in as $user."
  if [ "$(launchctl managername)" != "Aqua" ] || [ "$(launchctl manageruid)" != "$(id -u)" ] ||
    ! launchctl print "$DOMAIN" >/dev/null 2>&1; then
    die "Log in as $user on the login screen (fast user switching is fine) and run this in Terminal there. su, sudo -u and SSH do not work."
  fi
}

# Asks without credentials, so only a public repository answers 200.
require_private_repo() {
  local status
  case "$GITHUB_TARGET" in */*) ;; *) return 0 ;; esac
  status="$("${CURL[@]}" -sS -o /dev/null -w '%{http_code}' "https://api.github.com/repos/$GITHUB_TARGET")" ||
    die "Cannot reach api.github.com."
  case "$status" in
    404) ;;
    200) die "$GITHUB_TARGET is public: a pull request from anyone could run code on this Mac." ;;
    *) die "Cannot check whether $GITHUB_TARGET is public: GitHub answered $status. Try again later." ;;
  esac
}

preflight() {
  [ "$(uname -s)-$(uname -m)" = "Darwin-arm64" ] || die "Apple silicon Mac required."
  [ "$(id -u)" -ne 0 ] || die "Do not run as root."
  case "$ROOT" in *[[:space:]]*) die "The path must not contain spaces: $ROOT" ;; esac
  require_gui_session
  command -v jq >/dev/null || die "Missing jq. It is built into macOS 15 and later."
  [ -d "$XCODE_APP/Contents/Developer" ] || die "Xcode not found: $XCODE_APP"
  DEVELOPER_DIR="$XCODE_APP/Contents/Developer" xcodebuild -version >/dev/null ||
    die "Xcode is not ready. Open it once and accept the license."
  if [ "$BUILD_SANDBOX" = "1" ]; then
    wrap 1 "$RUNNERS_DIR/build-1" /usr/bin/true
    "${COMMAND[@]}" || die "The sandbox profile $SANDBOX_DIR/build.sb does not work. Check your changes to it."
  fi

  require_private_repo

  local groups
  groups=" $(id -Gn) "
  if [[ "$groups" == *" admin "* ]]; then
    warn "$USER is an administrator. Jobs will be able to read this account's files, SSH keys and tokens."
    warn "A separate standard account is safer: run this script there instead."
    confirm "Install the runners under $USER anyway?"
  fi
}

# Sets TOKEN. Uses RUNNER_TOKEN or RUNNER_REMOVE_TOKEN, then gh if it has access, then asks.
get_token() { # registration|remove
  local page
  if [ "$1" = "registration" ]; then TOKEN="${RUNNER_TOKEN:-}"; else TOKEN="${RUNNER_REMOVE_TOKEN:-}"; fi
  [ -z "$TOKEN" ] || return 0
  if command -v gh >/dev/null; then
    TOKEN="$(gh api -X POST "$API/actions/runners/$1-token" --jq .token 2>/dev/null)" || TOKEN=""
    [ -z "$TOKEN" ] || return 0
  fi

  case "$GITHUB_TARGET" in
    */*) page="https://github.com/$GITHUB_TARGET/settings/actions/runners" ;;
    *) page="https://github.com/organizations/$GITHUB_TARGET/settings/actions/runners" ;;
  esac
  if [ "$1" = "registration" ]; then
    printf 'Open %s/new and copy the value after --token.\n' "$page" >&2
    printf 'One token works for all runners and expires after an hour.\n' >&2
  else
    printf 'Open %s, select a runner, click Remove and copy the value after --token.\n' "$page" >&2
    printf 'Leave it empty to clean up only this Mac and remove the runners on GitHub yourself.\n' >&2
  fi
  read -r -s -p "Token (hidden): " TOKEN ||
    die "No terminal to ask for a token. Set RUNNER_TOKEN or RUNNER_REMOVE_TOKEN."
  printf '\n' >&2
}

# Downloads into the setup directory, which sandboxed jobs cannot write, so the checked
# archive cannot be replaced before it is extracted.
download_runner() {
  local release version asset digest actual
  release="$("${CURL[@]}" -fsS https://api.github.com/repos/actions/runner/releases/latest)" ||
    die "Cannot read the latest runner release."
  version="$(jq -r '.tag_name // empty' <<<"$release")"
  version="${version#v}"
  [ -n "$version" ] || die "Cannot read the latest runner version."
  asset="actions-runner-osx-arm64-$version.tar.gz"
  digest="$(jq -r --arg name "$asset" '.assets[] | select(.name == $name) | .digest // empty' <<<"$release")"
  [ -n "$digest" ] || die "No published checksum for $asset."

  mkdir -p "$RUNNERS_DIR"
  DOWNLOAD="$(mktemp -d "$RUNNERS_DIR/.download.XXXXXX")"
  ARCHIVE="$DOWNLOAD/$asset"
  log "Downloading runner $version"
  curl --connect-timeout 15 --max-time 1800 -fL --progress-bar -o "$ARCHIVE" \
    "https://github.com/actions/runner/releases/download/v$version/$asset" ||
    die "Cannot download $asset."
  actual="sha256:$(shasum -a 256 "$ARCHIVE" | awk '{ print $1 }')"
  [ "$actual" = "$digest" ] || die "Checksum mismatch for $asset."
}

is_loaded() { launchctl print "$DOMAIN/$1" >/dev/null 2>&1; }

start_agent() { # plist
  local label home
  label="$(basename "$1" .plist)"
  if is_loaded "$label"; then
    # Starts the runner again if it exited; does nothing while it runs.
    launchctl kickstart "$DOMAIN/$label"
    log "Started ${label#"$LABEL_PREFIX".}"
    return 0
  fi
  launchctl enable "$DOMAIN/$label"
  # The configuration the service now runs with; install compares against it.
  home="$RUNNERS_DIR/${label#"$LABEL_PREFIX".}"
  if [ -f "$home/config.pending" ]; then mv -f "$home/config.pending" "$home/config.sum"; fi
  if ! launchctl bootstrap "$DOMAIN" "$1" || ! is_loaded "$label"; then
    printf 'To find out why, run:\n  plutil -lint %s\n  launchctl print-disabled %s | grep %s\n  log show --last 5m --predicate %s\n' \
      "$1" "$DOMAIN" "$label" "'subsystem == \"com.apple.xpc.launchd\"'" >&2
    die "Cannot start $label."
  fi
  log "Started ${label#"$LABEL_PREFIX".}"
}

stop_label() { # label
  local i
  is_loaded "$1" || return 0
  launchctl bootout "$DOMAIN/$1" || true
  for ((i = 0; i < 30; i++)); do
    is_loaded "$1" || return 0
    sleep 1
  done
  die "$1 did not stop."
}

# Removes a LaunchAgent created by svc.sh in an earlier version of this script.
remove_legacy_service() { # app dir
  local plist name
  [ -e "$1/.service" ] || [ -L "$1/.service" ] || return 0
  plist="$(head -n 1 "$1/.service" 2>/dev/null || true)"
  name="${plist#"$AGENTS"/}"
  # The file is in the runner's directory, so only a path of the expected form is trusted.
  case "$plist:$name" in
    "$AGENTS"/actions.runner.*.plist:*/*) warn "Ignoring unexpected path in $1/.service" ;;
    "$AGENTS"/actions.runner.*.plist:*)
      # Earlier versions kept no marker: the old service shows whether it was sandboxed.
      if [ "$(plutil -extract ProgramArguments.0 raw "$plist" 2>/dev/null || true)" = "/usr/bin/sandbox-exec" ]; then
        touch "$(dirname "$1")/sandboxed"
      fi
      stop_label "$(basename "$name" .plist)"
      rm -f "$plist"
      rm -rf "${HOME:?}/Library/Logs/$(basename "$name" .plist)"
      ;;
    *) warn "Ignoring unexpected path in $1/.service" ;;
  esac
  rm -f "$1/.service"
}

write_env() { # runner home, sandboxed
  cat <<EOF
LANG=en_US.UTF-8
DEVELOPER_DIR=$XCODE_APP/Contents/Developer
CI_DERIVED_DATA=$1/derived-data
CI_SPM_DIR=$1/spm
CI_XCODE_JOBS=$XCODE_JOBS
ACTIONS_RUNNER_HOOK_JOB_STARTED=$HOOK
EOF
  if [ "$2" = "1" ]; then
    cat <<EOF
TMPDIR=$1/tmp/
CI_XCODEBUILD_FLAGS=-IDEPackageSupportDisableManifestSandbox=YES -IDEPackageSupportDisablePluginExecutionSandbox=YES
XCODE_XCCONFIG_FILE=$SANDBOX_DIR/xcode.xcconfig
EOF
  fi
}

# Prints a regular expression that matches every directory above the given one.
parents_regex() { # directory
  local dir="${1%/*}" list=""
  while [ -n "$dir" ]; do
    list="$(printf '%s' "$dir" | sed 's/[][\.*^$+?(){}|]/\\&/g')${list:+|$list}"
    dir="${dir%/*}"
  done
  printf '^(%s)$' "$list"
}

# Sets COMMAND to a command that runs the given one directly or in the sandbox.
wrap() { # sandboxed, runner home, command...
  local sandboxed="$1" home="$2"
  shift 2
  COMMAND=("$@")
  if [ "$sandboxed" = "1" ]; then
    COMMAND=(/usr/bin/sandbox-exec -D "HOME=$(cd "$HOME" && pwd -P)" -D "SETUP=$ROOT"
      -D "RUNNER=$home" -D "PARENTS=$(parents_regex "$home")" -f "$SANDBOX_DIR/build.sb" "$@")
  fi
}

write_plist() { # file, label, runner home, role, sandboxed
  local file="$1" label="$2" home="$3" session=true
  [ "$4" = "build" ] || session=false # https://github.com/actions/runner/issues/3407
  # update.sh of the runner finds the service by the path <app>/runsvc.sh.
  wrap "$5" "$home" /bin/bash "$home/app/runsvc.sh"
  rm -f "$file"
  plutil -create xml1 "$file"
  plutil -insert Label -string "$label" "$file"
  plutil -insert ProgramArguments -json "$(jq -nc '$ARGS.positional' --args -- "${COMMAND[@]}")" "$file"
  plutil -insert WorkingDirectory -string "$home/app" "$file"
  plutil -insert RunAtLoad -bool true "$file"
  plutil -insert LimitLoadToSessionType -string Aqua "$file"
  plutil -insert ProcessType -string Interactive "$file"
  plutil -insert SessionCreate -bool "$session" "$file"
  plutil -insert EnvironmentVariables -json '{"ACTIONS_RUNNER_SVC":"1"}' "$file"
  plutil -insert StandardOutPath -string "$HOME/Library/Logs/$label/stdout.log" "$file"
  plutil -insert StandardErrorPath -string "$HOME/Library/Logs/$label/stderr.log" "$file"
}

# Jobs can write to app/. Renaming replaces a planted symlink instead of writing through it.
place() { # file outside app, destination in app
  if [ -d "$2" ] && [ ! -L "$2" ]; then die "$2 is a directory. Run '$0 uninstall' and install again."; fi
  mv -fh "$1" "$2"
}

install_runner() { # name role
  local name="$1" role="$2"
  local home="$RUNNERS_DIR/$name"
  local app="$home/app" label="$LABEL_PREFIX.$1"
  local plist="$AGENTS/$LABEL_PREFIX.$1.plist"
  local sandboxed=0 sum
  if [ "$role" = "build" ]; then sandboxed="$BUILD_SANDBOX"; fi

  remove_legacy_service "$app"
  # The marker is outside app/, where jobs cannot change it.
  if [ -e "$home/sandboxed" ] && [ "$sandboxed" = "0" ]; then
    die "$name was installed with BUILD_SANDBOX=1. Files its jobs changed must not run outside the sandbox. Run '$0 uninstall' first."
  fi
  mkdir -p "$home/derived-data" "$home/spm"
  if [ "$sandboxed" = "1" ]; then
    mkdir -p "$home/tmp"
    touch "$home/sandboxed"
  fi

  if [ ! -f "$app/.runner" ]; then
    log "Installing $name"
    stop_label "$label"
    [ -n "${ARCHIVE:-}" ] || download_runner
    # Prepared in app.new, which sandboxed jobs cannot write: a process left behind by a job
    # could otherwise change config.sh before it runs here, outside the sandbox.
    rm -rf "${RUNNERS_DIR:?}/${name:?}/app.new"
    mkdir -p "$home/app.new"
    tar -xzf "$ARCHIVE" -C "$home/app.new"
    cp "$home/app.new/bin/runsvc.sh" "$home/app.new/runsvc.sh"

    if [ -z "${REGISTRATION_TOKEN:-}" ]; then
      get_token registration
      REGISTRATION_TOKEN="$TOKEN"
    fi
    [ -n "$REGISTRATION_TOKEN" ] || die "A registration token is required."
    local group=()
    if [ -n "$RUNNER_GROUP" ]; then group=(--runnergroup "$RUNNER_GROUP"); fi
    # Passed through the environment, because arguments are visible in `ps`.
    (cd "$home/app.new" && ACTIONS_RUNNER_INPUT_TOKEN="$REGISTRATION_TOKEN" ./config.sh \
      --unattended --replace \
      --url "https://github.com/$GITHUB_TARGET" \
      --name "$(hostname -s)-$name" \
      --labels "mac-$role" ${group[@]+"${group[@]}"})
    rm -rf "${RUNNERS_DIR:?}/${name:?}/app"
    mv "$home/app.new" "$app"
  fi

  printf '%s\n' "$RUNNER_PATH" > "$home/path.new"
  write_env "$home" "$sandboxed" > "$home/env.new"
  mkdir -p "$AGENTS" "$HOME/Library/Logs/$label"
  write_plist "$home/agent.new" "$label" "$home" "$role" "$sandboxed"
  sum="$(cat "$home/path.new" "$home/env.new" "$home/agent.new" | shasum)"
  place "$home/path.new" "$app/.path"
  place "$home/env.new" "$app/.env"
  mv -f "$home/agent.new" "$plist"
  printf '%s\n' "$sum" > "$home/config.pending"
  if is_loaded "$label" && [ "$sum" != "$(cat "$home/config.sum" 2>/dev/null || true)" ]; then
    RESTART_NEEDED=1
  fi
  start_agent "$plist"
}

remove_runner() { # runner home
  local home="$1" name app label sandboxed=0
  name="$(basename "$home")"
  app="$home/app"
  label="$LABEL_PREFIX.$name"
  stop_label "$label"
  rm -f "$AGENTS/$label.plist"
  remove_legacy_service "$app"
  if [ -f "$app/.runner" ]; then
    # Jobs could have changed config.sh, so it runs in the sandbox if the runner did.
    if [ -e "$home/sandboxed" ]; then sandboxed=1; fi
    case "$name:$BUILD_SANDBOX" in build-*:1) sandboxed=1 ;; esac
    if [ -n "$REMOVE_TOKEN" ]; then wrap "$sandboxed" "$home" ./config.sh remove
    else wrap "$sandboxed" "$home" ./config.sh remove --local; fi
    # No terminal and no other tokens: this config.sh may have been changed by a job.
    (cd "$app" && env -u RUNNER_TOKEN -u RUNNER_REMOVE_TOKEN -u REGISTRATION_TOKEN \
      ACTIONS_RUNNER_INPUT_TOKEN="$REMOVE_TOKEN" "${COMMAND[@]}" < /dev/null) ||
      die "Cannot unregister $name. Fix the cause and run the command again."
  fi
  rm -rf "${RUNNERS_DIR:?}/${name:?}" "${HOME:?}/Library/Logs/${label:?}"
  log "Removed $name"
}

agents() {
  local plist
  for plist in "$AGENTS/$LABEL_PREFIX".*.plist; do
    if [ -f "$plist" ]; then printf '%s\n' "$plist"; fi
  done
}

# Runners above BUILD_COUNT or UI_COUNT, which install no longer manages.
extra_runners() {
  local home name n
  for home in "$RUNNERS_DIR"/*; do
    [ -d "$home" ] || continue
    name="$(basename "$home")"
    n="${name##*-}"
    case "$n" in '' | *[!0-9]*) continue ;; esac
    case "$name" in
      build-[0-9]*) [ "$n" -le "$BUILD_COUNT" ] || printf '%s\n' "$home" ;;
      ui-[0-9]*) [ "$n" -le "$UI_COUNT" ] || printf '%s\n' "$home" ;;
    esac
  done
}

cmd_install() {
  load_config
  preflight
  local i home extras
  for ((i = 1; i <= BUILD_COUNT; i++)); do install_runner "build-$i" build; done
  for ((i = 1; i <= UI_COUNT; i++)); do install_runner "ui-$i" ui; done

  extras="$(extra_runners)"
  if [ -n "$extras" ]; then
    warn "These runners are above BUILD_COUNT or UI_COUNT and still take jobs:"
    printf '%s\n' "$extras" | sed 's/^/  /' >&2
    if ask "Stop, unregister and delete them? Their running jobs will be interrupted."; then
      get_token remove
      REMOVE_TOKEN="$TOKEN"
      for home in $extras; do remove_runner "$home"; done
    fi
  fi
  if [ -n "${RESTART_NEEDED:-}" ]; then
    warn "The configuration changed. To apply it, interrupting running jobs: $0 stop && $0 start"
  fi
  log "Done. Use 'runs-on: [self-hosted, mac-build]' or 'runs-on: [self-hosted, mac-ui]'."
}

cmd_start() {
  require_gui_session
  local plist found=0
  for plist in $(agents); do
    found=1
    start_agent "$plist"
  done
  [ "$found" -eq 1 ] || die "No runners installed. Run: $0 install"
}

cmd_stop() {
  local plist label
  for plist in $(agents); do
    label="$(basename "$plist" .plist)"
    stop_label "$label"
    log "Stopped ${label#"$LABEL_PREFIX".}"
  done
}

# The runner starts a Runner.Worker process for each job and ends it with the job.
is_busy() { # runner name
  local worker
  worker="$(printf '%s' "$RUNNERS_DIR/$1/app/bin/Runner.Worker" | sed 's/[][\.*^$+?(){}|]/\\&/g')"
  pgrep -f "$worker" >/dev/null
}

cmd_status() {
  local plist label name state
  for plist in $(agents); do
    label="$(basename "$plist" .plist)"
    name="${label#"$LABEL_PREFIX".}"
    state="$(launchctl print "$DOMAIN/$label" 2>/dev/null | awk '/^\tstate = / { sub(/^\tstate = /, ""); print }')" || true
    state="${state:-stopped}"
    if [ "$state" = "running" ]; then
      if is_busy "$name"; then state="running, busy"; else state="running, idle"; fi
    fi
    printf '%s: %s\n' "$name" "$state"
  done
}

cmd_uninstall() {
  load_config
  require_gui_session
  [ -d "$RUNNERS_DIR" ] || [ -n "$(agents)" ] || die "Nothing to uninstall."
  confirm "Stop and unregister all runners and delete $RUNNERS_DIR? Running jobs will be interrupted."
  local home plist
  get_token remove
  REMOVE_TOKEN="$TOKEN"
  for home in "$RUNNERS_DIR"/*; do
    if [ -d "$home" ]; then remove_runner "$home"; fi
  done
  for plist in $(agents); do
    stop_label "$(basename "$plist" .plist)"
    rm -f "$plist"
  done
  rm -rf "${RUNNERS_DIR:?}"
}

case "${1:-}" in
  install) cmd_install ;;
  start) cmd_start ;;
  stop) cmd_stop ;;
  status) cmd_status ;;
  uninstall) cmd_uninstall ;;
  *) usage; exit 1 ;;
esac
