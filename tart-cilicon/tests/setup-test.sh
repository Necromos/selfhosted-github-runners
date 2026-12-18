#!/bin/bash
# Runs setup.sh against stubs: a fake home, launchctl, tart, GitHub API and Cilicon download.
# Downloads nothing and creates no real LaunchAgents or VMs.
# Checks are strings run by eval, so their $variables are meant to stay unexpanded here,
# and variables and functions used only inside them look unused to shellcheck.
# shellcheck disable=SC2016,SC2034,SC2329
set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mktemp -d)"
WORK="$(cd "$WORK" && pwd -P)"
SETUP="$WORK/tart-cilicon"
FAKE_HOME="$WORK/home"
STUBS="$WORK/stubs"
FAILED=0
trap 'rm -rf "${WORK:?}"' EXIT

mkdir -p "$SETUP" "$STUBS" "$FAKE_HOME/Library/LaunchAgents" \
  "$FAKE_HOME/.tart/cache/OCIs/ghcr.io/cirruslabs/macos-golden-gate-xcode/27.2"
cp "$SRC/setup.sh" "$SETUP/"
touch "$WORK/loaded"
openssl genrsa -out "$WORK/key.pem" 2048 2>/dev/null

# Fake Cilicon release.
mkdir -p "$WORK/zip/Cilicon.app/Contents"
plutil -create xml1 "$WORK/zip/Cilicon.app/Contents/Info.plist"
plutil -insert CFBundleShortVersionString -string 9.9.9 "$WORK/zip/Cilicon.app/Contents/Info.plist"
(cd "$WORK/zip" && ditto -c -k --keepParent Cilicon.app "$WORK/cilicon.zip")
SHA="$(shasum -a 256 "$WORK/cilicon.zip" | awk '{ print $1 }')"

cat > "$STUBS/curl" <<EOF
#!/bin/bash
echo "curl \$*" >> "$WORK/log"
out=""; prev=""
for a in "\$@"; do [ "\$prev" = "-o" ] && out="\$a"; prev="\$a"; done
case "\$*" in
  *installation*) cat >/dev/null; echo '{"permissions":{"administration":"write"}}' ;;
  *api.github.com/repos/*) printf 404 ;;
  *releases/download*) cp "\${TEST_ZIP:-$WORK/cilicon.zip}" "\$out" ;;
  *) exit 99 ;;
esac
EOF
cat > "$STUBS/launchctl" <<EOF
#!/bin/bash
L="$WORK/loaded"
case "\$1" in
  managername) echo Aqua ;;
  manageruid) echo "\${TEST_MANAGER_UID:-\$(id -u)}" ;;
  print)
    case "\$2" in
      gui/*/*) grep -qx "\${2##*/}" "\$L" && printf '\tstate = running\n' ;;
      *) exit 0 ;;
    esac ;;
  bootstrap) basename "\$3" .plist >> "\$L" ;;
  bootout) grep -vx "\${2##*/}" "\$L" > "\$L.new"; mv "\$L.new" "\$L" ;;
  kickstart) ;;
  *) exit 1 ;;
esac
EOF
cat > "$STUBS/tart" <<'EOF'
#!/bin/bash
case "$1" in
  --version) echo 2.0 ;;
  clone) mkdir -p "$HOME/.tart/vms/$3" ;;
  delete) rm -rf "$HOME/.tart/vms/$2" ;;
  set | list) ;;
  *) exit 1 ;;
esac
EOF
# 64 GB, so the RAM check does not depend on the machine running the test.
printf '#!/bin/bash\necho "${TEST_MEMSIZE:-68719476736}"\n' > "$STUBS/sysctl"
chmod +x "$STUBS"/*

write_config() { # extra lines
  cat > "$SETUP/.env" <<EOF
GITHUB_TARGET="acme/app"
GITHUB_APP_ID="12345"
GITHUB_APP_KEY="$WORK/key.pem"
VM_RAM_GB=4
CILICON_VERSION="9.9.9"
CILICON_ASSET="Cilicon_9.9.9.zip"
CILICON_SHA256="$SHA"
$*
EOF
}

run() { # setup.sh arguments; stdin is passed on
  (cd "$SETUP" && HOME="$FAKE_HOME" TEST_MEMSIZE="${TEST_MEMSIZE:-}" PATH="$STUBS:/usr/bin:/bin:/usr/sbin:/sbin" ./setup.sh "$@") > "$WORK/out" 2>&1
}

check() { # description, shell condition
  if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; FAILED=1; sed 's/^/      /' "$WORK/out"; fi
}

loaded() { grep -qx "local.cilicon-$1" "$WORK/loaded"; }
vm() { [ -d "$FAKE_HOME/.tart/vms/cilicon-$1" ]; }
downloads() { grep -c "releases/download" "$WORK/log" 2>/dev/null || true; }

write_config
run install
rc=$?
check "install succeeds" '[ "$rc" -eq 0 ] && loaded 1 && loaded 2 && vm 1 && vm 2'
check "Cilicon is installed" '[ -d "$SETUP/cilicon/Cilicon.app" ]'
check "configs name the App ID" 'grep -q "appId: 12345" "$SETUP/cilicon/cilicon-1.yml"'

before="$(downloads)"
printf 'n\n' | run install
check "declining the restart leaves the VMs running" 'grep -q Cancelled "$WORK/out" && loaded 1 && loaded 2'
check "the installed version is not downloaded again" '[ "$(downloads)" = "$before" ]'

write_config "VM_COUNT=1"
printf 'y\nn\n' | run install
check "declining to delete a VM still starts the others" 'loaded 1 && ! loaded 2 && vm 2'
printf 'y\ny\n' | run install
check "accepting deletes the VM above VM_COUNT" '! vm 2 && loaded 1'

write_config "VM_COUNT=1" 'CILICON_VERSION="9.9.10"' "CILICON_SHA256=$(printf '%064d' 0)"
printf 'y\n' | run install
check "a wrong checksum stops before anything is stopped" 'grep -q "Checksum mismatch" "$WORK/out" && loaded 1'

TEST_MEMSIZE=8589934592 run install
check "too little RAM for the VMs is refused" 'grep -q "leave less than 8" "$WORK/out"'

write_config "GITHUB_APP_ID=Iv1.abc"
run install
check "a Client ID instead of the App ID is refused" 'grep -q "App ID, a number" "$WORK/out"'
write_config "VM_CPU=x"
run install
check "a non-numeric VM_CPU is refused" 'grep -q "VM_CPU must be a whole number" "$WORK/out"'

write_config
TEST_MANAGER_UID=0 run install
check "a session of another user is refused" 'grep -q "su, sudo -u and SSH do not work" "$WORK/out"'

run install < /dev/null
check "no terminal to confirm the restart fails clearly" 'grep -q "No terminal to answer" "$WORK/out"'

printf 'y\n' | run uninstall
check "uninstall removes services, VMs and Cilicon" '! loaded 1 && ! vm 1 && [ ! -e "$SETUP/cilicon" ]'

if [ "$FAILED" -ne 0 ]; then
  echo "Some checks failed."
  exit 1
fi
echo "All checks passed."
