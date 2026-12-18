#!/bin/bash
# Sets up ephemeral macOS VMs for GitHub Actions: Tart manages the image, Cilicon runs one VM per job.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
STATE="$ROOT/cilicon"
APP="$STATE/Cilicon.app"
AGENTS="$HOME/Library/LaunchAgents"
LABEL="local.cilicon"
DOMAIN="gui/$(id -u)"
TMP=""

# Cilicon only looks in ~/.tart. Tart must not delete other cached images on its own.
unset TART_HOME
export TART_NO_AUTO_PRUNE=1

log() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
cleanup() { if [ -n "$TMP" ]; then rm -rf "${TMP:?}"; fi; }
trap cleanup EXIT

# Pinned, because the app gets the GitHub App key. To update, check the release and change all three.
CILICON_VERSION_DEFAULT="2.4.3"
CILICON_ASSET_DEFAULT="Cilicon_2.4.3_28_adhoc.zip"
CILICON_SHA256_DEFAULT="d0af9c0712e0634c04ab4255e5e982603e247ad35012084c62336e2ee837d44b"

# Timeouts for API calls; downloads get their own.
CURL=(curl --connect-timeout 15 --max-time 60)

ask() { # question; succeeds on yes
  local answer
  read -r -p "$1 [y/N] " answer || die "No terminal to answer: run this in Terminal."
  [ "$answer" = "y" ] || [ "$answer" = "Y" ]
}

confirm() { ask "$1" || die "Cancelled."; }

is_number() { case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac; }

usage() {
  cat <<EOF
Usage: $0 <command>

  install    install Tart and Cilicon, download the image, start the VMs; asks before
             restarting VMs that are already running
  start      start the VMs
  stop       stop the VMs; a running job is interrupted
  status     show Cilicon services and Tart VMs
  uninstall  remove services, VMs and Cilicon; keeps Tart and the downloaded image
EOF
}

load_config() {
  [ -f "$ROOT/.env" ] || die "Missing $ROOT/.env. Copy .env.example to .env and fill it in."
  # shellcheck source=/dev/null
  . "$ROOT/.env"
  VM_COUNT="${VM_COUNT:-2}"
  VM_CPU="${VM_CPU:-6}"
  VM_RAM_GB="${VM_RAM_GB:-14}"
  VM_IMAGE="${VM_IMAGE:-ghcr.io/cirruslabs/macos-golden-gate-xcode:27.2}"
  VM_DISK_HEADROOM_GB="${VM_DISK_HEADROOM_GB:-60}"
  TART_STORAGE="${TART_STORAGE:-}"
  GITHUB_APP_KEY="${GITHUB_APP_KEY:-}"
  CILICON_VERSION="${CILICON_VERSION:-$CILICON_VERSION_DEFAULT}"
  CILICON_ASSET="${CILICON_ASSET:-$CILICON_ASSET_DEFAULT}"
  CILICON_SHA256="${CILICON_SHA256:-$CILICON_SHA256_DEFAULT}"
  [ -n "${GITHUB_TARGET:-}" ] || die "Set GITHUB_TARGET in .env."
  is_number "${GITHUB_APP_ID:-}" || die "Set GITHUB_APP_ID in .env to the App ID, a number (not the Client ID)."
  case "$VM_COUNT" in 1 | 2) ;; *) die "VM_COUNT must be 1 or 2: Apple allows two macOS VMs per Mac." ;; esac
  local name
  for name in VM_CPU VM_RAM_GB VM_DISK_HEADROOM_GB; do
    is_number "${!name}" || die "$name must be a whole number."
  done
  [ "$VM_CPU" -ge 1 ] || die "VM_CPU must be at least 1."
  [ "$VM_RAM_GB" -ge 1 ] || die "VM_RAM_GB must be at least 1."
}

base64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# Fails early when the GitHub App, its key or its installation is wrong.
check_github_app() {
  local now claims unsigned jwt url permission access
  [ -f "$GITHUB_APP_KEY" ] || die "GitHub App private key not found: $GITHUB_APP_KEY"
  chmod 600 "$GITHUB_APP_KEY"
  now="$(date +%s)"
  claims="{\"iat\":$((now - 30)),\"exp\":$((now + 300)),\"iss\":\"$GITHUB_APP_ID\"}"
  unsigned="$(printf '{"alg":"RS256","typ":"JWT"}' | base64url).$(printf '%s' "$claims" | base64url)"
  jwt="$unsigned.$(printf '%s' "$unsigned" | openssl dgst -sha256 -sign "$GITHUB_APP_KEY" -binary | base64url)"

  case "$GITHUB_TARGET" in
    */*) url="repos/$GITHUB_TARGET/installation"; permission="administration" ;;
    *) url="orgs/$GITHUB_TARGET/installation"; permission="organization_self_hosted_runners" ;;
  esac
  # The header goes through stdin, because arguments are visible in `ps`.
  access="$(printf 'header = "Authorization: Bearer %s"\n' "$jwt" |
    "${CURL[@]}" -fsS -K - "https://api.github.com/$url" | jq -r ".permissions.$permission // \"none\"")" ||
    die "GitHub App $GITHUB_APP_ID is not installed on $GITHUB_TARGET, or the key does not match."
  [ "$access" = "write" ] || die "The GitHub App needs write access to '$permission', it has: $access."
}

# Asks without credentials, so only a public repository answers 200.
require_private_repo() {
  local status
  case "$GITHUB_TARGET" in */*) ;; *) return 0 ;; esac
  status="$("${CURL[@]}" -sS -o /dev/null -w '%{http_code}' "https://api.github.com/repos/$GITHUB_TARGET")" ||
    die "Cannot reach api.github.com."
  case "$status" in
    404) ;;
    200) die "$GITHUB_TARGET is public: a pull request from anyone could run code in VMs on your network." ;;
    *) die "Cannot check whether $GITHUB_TARGET is public: GitHub answered $status. Try again later." ;;
  esac
}

preflight() {
  [ "$(uname -s)-$(uname -m)" = "Darwin-arm64" ] || die "Apple silicon Mac required."
  [ "$(id -u)" -ne 0 ] || die "Do not run as root."
  if [ "$(launchctl managername)" != "Aqua" ] || [ "$(launchctl manageruid)" != "$(id -u)" ] ||
    ! launchctl print "$DOMAIN" >/dev/null 2>&1; then
    die "Log in as $(id -un) on the login screen and run this in Terminal there. su, sudo -u and SSH do not work."
  fi
  local tool ram_gb
  for tool in jq openssl; do
    command -v "$tool" >/dev/null || die "Missing $tool."
  done
  command -v tart >/dev/null || command -v brew >/dev/null || die "Install Homebrew or Tart first."
  ram_gb=$(($(sysctl -n hw.memsize) / 1073741824))
  [ $((VM_COUNT * VM_RAM_GB + 8)) -le "$ram_gb" ] ||
    die "$VM_COUNT VMs with $VM_RAM_GB GB leave less than 8 of $ram_gb GB for macOS."
  require_private_repo
  check_github_app
}

link_storage() {
  [ -n "$TART_STORAGE" ] || return 0
  if [ -L "$HOME/.tart" ]; then
    [ "$(readlink "$HOME/.tart")" = "$TART_STORAGE" ] || die "$HOME/.tart already links elsewhere."
    [ -d "$TART_STORAGE" ] || die "Not available: $TART_STORAGE. Is the disk connected?"
    return 0
  fi
  [ ! -e "$HOME/.tart" ] || die "$HOME/.tart already exists. Move it to $TART_STORAGE yourself first."
  [ -d "$(dirname "$TART_STORAGE")" ] || die "Not available: $(dirname "$TART_STORAGE")"
  mkdir -p "$TART_STORAGE"
  diskutil info "$(df "$TART_STORAGE" | awk 'NR == 2 { print $1 }')" | grep 'APFS' >/dev/null ||
    die "$TART_STORAGE is not on an APFS volume."
  ln -s "$TART_STORAGE" "$HOME/.tart"
}

install_tart() {
  if ! command -v tart >/dev/null; then
    log "Installing Tart"
    brew tap openai/tools
    # Homebrew 7 loads formulae from other taps only once they are trusted.
    if brew trust --help >/dev/null 2>&1; then
      brew trust --formula openai/tools/softnet openai/tools/tart
    fi
    brew install openai/tools/tart
  fi
  log "Tart $(tart --version)"
}

installed_cilicon() {
  plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist" 2>/dev/null || true
}

# Downloads the pinned Cilicon into $TMP/app when it is missing or another version is installed.
download_cilicon() {
  [ "$(installed_cilicon)" != "$CILICON_VERSION" ] || return 0
  local url="https://github.com/traderepublic/Cilicon/releases/download/v$CILICON_VERSION/$CILICON_ASSET"
  log "Downloading $CILICON_ASSET"
  TMP="$(mktemp -d)"
  curl --connect-timeout 15 --max-time 600 -fL --progress-bar -o "$TMP/cilicon.zip" "$url" ||
    die "Cannot download $url"
  [ "$(shasum -a 256 "$TMP/cilicon.zip" | awk '{ print $1 }')" = "$CILICON_SHA256" ] ||
    die "Checksum mismatch for $CILICON_ASSET. Check CILICON_SHA256."
  ditto -x -k "$TMP/cilicon.zip" "$TMP/app"
  [ -d "$TMP/app/Cilicon.app" ] || die "$CILICON_ASSET does not contain Cilicon.app."
}

# Call with Cilicon stopped.
place_cilicon() {
  [ -n "$TMP" ] && [ -d "$TMP/app/Cilicon.app" ] || return 0
  mkdir -p "$STATE"
  rm -rf "${APP:?}"
  mv "$TMP/app/Cilicon.app" "$APP"
  log "Installed Cilicon $CILICON_VERSION"
}

vm_exists() { [ -d "$HOME/.tart/vms/$1" ]; }

check_disk() {
  local path registry repo tag token size_gb free_gb
  path="${VM_IMAGE%:*}"
  tag="${VM_IMAGE##*:}"
  [ ! -e "$HOME/.tart/cache/OCIs/$path/$tag" ] || return 0
  registry="${path%%/*}"
  repo="${path#*/}"
  [ "$registry" = "ghcr.io" ] || { log "Cannot check the image size on $registry"; return 0; }
  token="$("${CURL[@]}" -fsS "https://ghcr.io/token?scope=repository:$repo:pull" | jq -r .token)" ||
    die "Cannot get a ghcr.io token for $repo. Check VM_IMAGE and the network."
  size_gb="$("${CURL[@]}" -fsS -H "Authorization: Bearer $token" \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
    "https://ghcr.io/v2/$repo/manifests/$tag" |
    jq -r '(.annotations["org.cirruslabs.tart.uncompressed-disk-size"] | tonumber) / 1e9 | ceil')" ||
    die "Cannot read the size of $VM_IMAGE. Does this tag exist?"
  mkdir -p "$HOME/.tart/"
  free_gb="$(df -k "$HOME/.tart/" | awk 'NR == 2 { printf "%d", $4 * 1024 / 1e9 }')"
  log "The image needs up to $size_gb GB, $free_gb GB is free"
  [ "$free_gb" -ge $((size_gb + VM_DISK_HEADROOM_GB)) ] ||
    die "Need $((size_gb + VM_DISK_HEADROOM_GB)) GB free ($size_gb image + $VM_DISK_HEADROOM_GB headroom). Free up space or set TART_STORAGE."
}

write_config() { # number
  local n="$1" repository=""
  case "$GITHUB_TARGET" in */*) repository="    repository: \"${GITHUB_TARGET#*/}\"" ;; esac
  # `source` must start with ~/: Cilicon 2.4.3 drops the leading slash of absolute paths.
  cat > "$STATE/cilicon-$n.yml" <<EOF
source: "~/.tart/vms/cilicon-$n"
vmClonePath: "$TART_REAL/cilicon-clones/$n"
runnerName: "$(hostname -s)-vm-$n"
sshConnectMaxRetries: 30
hardware:
  ramGigabytes: $VM_RAM_GB
  cpuCores: $VM_CPU
provisioner:
  type: github
  config:
    appId: $GITHUB_APP_ID
    organization: "${GITHUB_TARGET%%/*}"
$repository
    privateKeyPath: "$GITHUB_APP_KEY"
    extraLabels:
      - mac-vm
EOF
}

write_agent() { # number
  local n="$1" plist="$AGENTS/$LABEL-$1.plist"
  mkdir -p "$AGENTS"
  plutil -create xml1 "$plist"
  plutil -insert Label -string "$LABEL-$n" "$plist"
  plutil -insert ProgramArguments -json '[]' "$plist"
  plutil -insert ProgramArguments.0 -string "$APP/Contents/MacOS/Cilicon" "$plist"
  plutil -insert ProgramArguments.1 -string "-config-path" "$plist"
  plutil -insert ProgramArguments.2 -string "$STATE/cilicon-$n.yml" "$plist"
  plutil -insert RunAtLoad -bool true "$plist"
  plutil -insert LimitLoadToSessionType -string Aqua "$plist"
  plutil -insert StandardOutPath -string "$STATE/cilicon-$n.log" "$plist"
  plutil -insert StandardErrorPath -string "$STATE/cilicon-$n.log" "$plist"
}

create_instance() { # number
  local n="$1" vm="cilicon-$1"
  if ! vm_exists "$vm"; then
    log "Creating $vm from $VM_IMAGE"
    tart clone "$VM_IMAGE" "$vm"
    # Cilicon copies the MAC address of its source and finds the VM's IP by it,
    # so two instances need sources with different addresses.
    tart set "$vm" --random-mac --random-serial
  fi
  write_config "$n"
  write_agent "$n"
}

is_loaded() { launchctl print "$DOMAIN/$1" >/dev/null 2>&1; }

any_loaded() {
  local plist
  for plist in "$AGENTS/$LABEL"-[12].plist; do
    [ -f "$plist" ] || continue
    if is_loaded "$(basename "$plist" .plist)"; then return 0; fi
  done
  return 1
}

cmd_start() {
  local plist label found=0
  for plist in "$AGENTS/$LABEL"-[12].plist; do
    [ -f "$plist" ] || continue
    found=1
    label="$(basename "$plist" .plist)"
    if is_loaded "$label"; then
      # Reopens Cilicon if it was closed; does nothing while it runs.
      launchctl kickstart "$DOMAIN/$label"
    else
      launchctl bootstrap "$DOMAIN" "$plist"
    fi
    log "Started $label"
  done
  [ "$found" -eq 1 ] || die "Nothing installed. Run: $0 install"
}

cmd_stop() {
  local plist label i
  for plist in "$AGENTS/$LABEL"-[12].plist; do
    [ -f "$plist" ] || continue
    label="$(basename "$plist" .plist)"
    is_loaded "$label" || continue
    launchctl bootout "$DOMAIN/$label" || true
    for ((i = 0; i < 30; i++)); do
      is_loaded "$label" || break
      sleep 1
    done
    ! is_loaded "$label" || die "$label did not stop."
    log "Stopped $label"
  done
}

cmd_install() {
  load_config
  preflight
  link_storage
  check_disk
  install_tart
  download_cilicon
  if any_loaded; then
    confirm "Cilicon is running. Restart it now? Running jobs will be interrupted."
  fi
  cmd_stop
  place_cilicon
  mkdir -p "$HOME/.tart/cilicon-clones"
  TART_REAL="$(cd "$HOME/.tart" && pwd -P)"
  rm -f "${AGENTS:?}/${LABEL:?}"-[12].plist
  local i
  for ((i = 1; i <= VM_COUNT; i++)); do create_instance "$i"; done
  for ((i = VM_COUNT + 1; i <= 2; i++)); do
    if vm_exists "cilicon-$i"; then
      warn "VM_COUNT is $VM_COUNT, but the VM cilicon-$i still takes disk space."
      if ask "Delete cilicon-$i?"; then tart delete "cilicon-$i"; fi
    fi
  done
  cmd_start
  log "Done. Allow 'Local Network' access for Cilicon if macOS asks. Use 'runs-on: [self-hosted, mac-vm]'."
}

cmd_status() {
  local plist label state
  for plist in "$AGENTS/$LABEL"-[12].plist; do
    [ -f "$plist" ] || continue
    label="$(basename "$plist" .plist)"
    state="$(launchctl print "$DOMAIN/$label" 2>/dev/null | awk '/^\tstate = / { sub(/^\tstate = /, ""); print }')" || true
    printf '%s: %s\n' "$label" "${state:-stopped}"
  done
  if command -v tart >/dev/null; then tart list; fi
}

cmd_uninstall() {
  local vm
  confirm "Remove Cilicon, its services and its VMs? Running jobs will be interrupted."
  cmd_stop
  rm -f "${AGENTS:?}/${LABEL:?}"-[12].plist
  for vm in cilicon-1 cilicon-2; do
    if vm_exists "$vm"; then tart delete "$vm"; fi
  done
  rm -rf "${HOME:?}/.tart/cilicon-clones" "${ROOT:?}/cilicon"
  log "Tart and the downloaded image were kept. See: tart list"
}

case "${1:-}" in
  install) cmd_install ;;
  start) cmd_start ;;
  stop) cmd_stop ;;
  status) cmd_status ;;
  uninstall) cmd_uninstall ;;
  *) usage; exit 1 ;;
esac
