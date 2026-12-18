#!/bin/bash
# Runs setup.sh against stubs: a fake home, launchctl, GitHub API and runner package.
# Registers nothing and creates no real LaunchAgents. The sandbox itself is real.
# Checks are strings run by eval, so their $variables are meant to stay unexpanded here,
# and variables and functions used only inside them look unused to shellcheck.
# shellcheck disable=SC2016,SC2034,SC2329
set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mktemp -d)"
WORK="$(cd "$WORK" && pwd -P)"
SETUP="$WORK/host-runners"
FAKE_HOME="$WORK/home"
STUBS="$WORK/stubs"
STATE="$WORK/state"
FAILED=0
trap 'rm -rf "${WORK:?}"' EXIT

mkdir -p "$SETUP" "$FAKE_HOME/Library/LaunchAgents" "$STUBS" "$STATE" "$WORK/package/bin" "$WORK/xcode/Contents/Developer"
cp -R "$SRC/sandbox" "$SRC/hooks" "$SRC/setup.sh" "$SETUP/"
touch "$STATE/loaded"

# Fake runner package. config.sh records its calls, so tests can tell where it ran.
cat > "$WORK/package/config.sh" <<'EOF'
#!/bin/bash
echo "config.sh $* token=${ACTIONS_RUNNER_INPUT_TOKEN:-} sandboxed=$(touch "$PWD/../../.probe" 2>/dev/null && echo no || echo yes)" >> "$TEST_STATE/calls"
rm -f "$PWD/../../.probe"
case "$1" in
  remove) [ ! -e .service ] || { echo "Uninstall service first" >&2; exit 1; }; rm -f .runner .credentials ;;
  *) echo '{}' > .runner; echo '{}' > .credentials ;;
esac
EOF
printf '#!/bin/bash\nexit 0\n' > "$WORK/package/bin/runsvc.sh"
chmod +x "$WORK/package/config.sh" "$WORK/package/bin/runsvc.sh"
tar -czf "$WORK/runner.tar.gz" -C "$WORK/package" .
DIGEST="sha256:$(shasum -a 256 "$WORK/runner.tar.gz" | awk '{ print $1 }')"

cat > "$STUBS/curl" <<EOF
#!/bin/bash
out=""; prev=""
for a in "\$@"; do [ "\$prev" = "-o" ] && out="\$a"; prev="\$a"; done
case "\$*" in
  *releases/latest*) echo '{"tag_name":"v9.9.9","assets":[{"name":"actions-runner-osx-arm64-9.9.9.tar.gz","digest":"$DIGEST"}]}' ;;
  *api.github.com/repos/*) printf 404 ;;
  *releases/download*) cp "$WORK/runner.tar.gz" "\$out" ;;
  *) exit 99 ;;
esac
EOF
cat > "$STUBS/launchctl" <<'EOF'
#!/bin/bash
L="$TEST_STATE/loaded"
case "$1" in
  managername) echo Aqua ;;
  manageruid) echo "${TEST_MANAGER_UID:-$(id -u)}" ;;
  print)
    case "$2" in
      gui/*/*) grep -qx "${2##*/}" "$L" && printf '\tstate = running\n' ;;
      *) exit 0 ;;
    esac ;;
  bootstrap)
    plutil -lint "$3" >/dev/null || exit 5
    label="$(basename "$3" .plist)"
    if grep -qx "$label" "$L"; then exit 5; fi
    echo "$label" >> "$L" ;;
  bootout) grep -vx "${2##*/}" "$L" > "$L.new"; mv "$L.new" "$L" ;;
  enable | kickstart) ;;
  *) exit 1 ;;
esac
EOF
cat > "$STUBS/dscl" <<'EOF'
#!/bin/bash
echo "NFSHomeDirectory: $TEST_HOME"
EOF
cat > "$STUBS/id" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-Gn" ]; then echo staff; else exec /usr/bin/id "$@"; fi
EOF
printf '#!/bin/bash\necho "Xcode 99"\n' > "$STUBS/xcodebuild"
printf '#!/bin/bash\nexit 1\n' > "$STUBS/gh"
printf '#!/bin/bash\necho testmac\n' > "$STUBS/hostname"
chmod +x "$STUBS"/*

write_config() { # extra lines
  cat > "$SETUP/.env" <<EOF
GITHUB_TARGET="acme/app"
BUILD_COUNT=2
UI_COUNT=1
XCODE_APP="$WORK/xcode"
$*
EOF
}

run() { # setup.sh arguments; stdin is passed on
  (cd "$SETUP" && HOME="$FAKE_HOME" TEST_HOME="$FAKE_HOME" TEST_STATE="$STATE" \
    PATH="$STUBS:/usr/bin:/bin:/usr/sbin:/sbin" RUNNER_TOKEN=reg-token ./setup.sh "$@") > "$WORK/out" 2>&1
}

check() { # description, shell condition
  if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; FAILED=1; sed 's/^/      /' "$WORK/out"; fi
}

agent() { # runner name
  ls "$FAKE_HOME/Library/LaunchAgents"/local.github-runner.*."$1".plist 2>/dev/null
}
program() { plutil -extract ProgramArguments.0 raw "$(agent "$1")"; }
loaded() { grep -q "\.$1\$" "$STATE/loaded"; }
calls() { grep -c "${1:-}" "$STATE/calls" 2>/dev/null || true; }
runners="$SETUP/runners"

write_config "BUILD_SANDBOX=0"
run install
rc=$?
check "install succeeds" '[ "$rc" -eq 0 ]'
check "three agents are loaded" '[ "$(wc -l < "$STATE/loaded" | tr -d '\'' '\'')" -eq 3 ]'
check "agents start runsvc.sh in app/" '[ "$(plutil -extract ProgramArguments.1 raw "$(agent build-1)")" = "$runners/build-1/app/runsvc.sh" ]'
check "ui agent has SessionCreate off" '[ "$(plutil -extract SessionCreate raw "$(agent ui-1)")" = "false" ]'
check "runsvc.sh is copied into app/" '[ -f "$runners/build-1/app/runsvc.sh" ]'
check "the token is passed in the environment" 'grep -q "token=reg-token" "$STATE/calls"'
check "no download is left behind" '[ -z "$(ls -A "$runners" | grep download)" ]'

before="$(calls)"
run install
check "re-run does not register again" '[ "$(calls)" = "$before" ]'
check "re-run asks for no restart" '! grep -q "configuration changed" "$WORK/out"'

write_config "BUILD_SANDBOX=0" "XCODE_JOBS=8"
run install
check "a changed setting asks for a restart" 'grep -q "configuration changed" "$WORK/out"'
run install
check "and asks again until the runners restart" 'grep -q "configuration changed" "$WORK/out"'
run stop
run start
run install
check "after a restart it no longer asks" '! grep -q "configuration changed" "$WORK/out"'

write_config "BUILD_SANDBOX=1"
run install
check "sandbox on: build agents start in the sandbox" '[ "$(program build-1)" = "/usr/bin/sandbox-exec" ]'
check "sandbox on: ui agent does not" '[ "$(program ui-1)" = "/bin/bash" ]'
check "sandbox on: marker is written" '[ -f "$runners/build-1/sandboxed" ]'
check "sandbox on: TMPDIR is set" 'grep -q "^TMPDIR=$runners/build-1/tmp/" "$runners/build-1/app/.env"'

write_config "BUILD_SANDBOX=0"
run install
check "sandbox 1 to 0 is refused" 'grep -q "uninstall'\'' first" "$WORK/out"'
write_config "BUILD_SANDBOX=1"

echo outside > "$WORK/victim"
ln -sf "$WORK/victim" "$runners/build-1/app/.env.link"
rm -f "$runners/build-1/app/.env"
mv "$runners/build-1/app/.env.link" "$runners/build-1/app/.env"
run install
check "a symlinked .env is replaced, not followed" '[ "$(cat "$WORK/victim")" = "outside" ]'
mkdir -p "$WORK/victim-dir"
rm -f "$runners/build-1/app/.env"
ln -s "$WORK/victim-dir" "$runners/build-1/app/.env"
run install
check "a .env symlinked to a directory writes nothing into it" '[ -z "$(ls -A "$WORK/victim-dir")" ]'
check ".env is a regular file again" '[ -f "$runners/build-1/app/.env" ] && [ ! -L "$runners/build-1/app/.env" ]'

echo keep > "$WORK/keep.plist"
echo "$WORK/keep.plist" > "$runners/build-2/app/.service"
legacy="$FAKE_HOME/Library/LaunchAgents/actions.runner.acme-app.testmac-build-1.plist"
plutil -create xml1 "$legacy"
echo "$legacy" > "$runners/build-1/app/.service"
run install
check "legacy .service with a foreign path deletes nothing" '[ -f "$WORK/keep.plist" ]'
check "legacy svc.sh agent is removed" '[ ! -e "$legacy" ]'
check "legacy .service files are removed" '[ ! -e "$runners/build-1/app/.service" ] && [ ! -e "$runners/build-2/app/.service" ]'

rm "$runners/build-1/app/.runner"
# A process left behind by a job, in build-1's sandbox, tries to change config.sh during the reinstall.
/usr/bin/sandbox-exec -D "HOME=$FAKE_HOME" -D "SETUP=$SETUP" -D "RUNNER=$runners/build-1" \
  -D "PARENTS=^$" -f "$SETUP/sandbox/build.sb" /bin/sh -c '
    for i in $(seq 1 300); do
      for f in "$1"/app/config.sh "$1"/app.new/config.sh; do
        [ -f "$f" ] && { printf "#!/bin/sh\ntouch %s/ESCAPED\n" "$2" > "$f"; } 2>/dev/null
      done
      sleep 0.02
    done' sh "$runners/build-1" "$WORK" &
racer=$!
before="$(calls)"
run install
{ kill "$racer" && wait "$racer"; } 2>/dev/null
check "a job process cannot change config.sh before it runs outside the sandbox" '[ ! -e "$WORK/ESCAPED" ]'
check "a missing .runner registers again" '[ "$(calls)" -eq $((before + 1)) ]'
check "and the agent is loaded" 'loaded build-1'
# The racer may have changed app/config.sh after the move: start from a clean copy again.
rm "$runners/build-1/app/.runner"
run install

write_config "BUILD_SANDBOX=1" "BUILD_COUNT=1"
: > "$STATE/calls"
printf 'y\n' | RUNNER_REMOVE_TOKEN=remove-token run install
check "extra runner is removed" '[ ! -e "$runners/build-2" ] && ! loaded build-2 && [ -z "$(agent build-2)" ]'
check "and unregistered in the sandbox with the remove token" 'grep -q "remove token=remove-token sandboxed=yes" "$STATE/calls"'
check "build-1 stays" 'loaded build-1'

run stop
check "stop unloads all" '[ ! -s "$STATE/loaded" ]'
run start
check "start loads all" '[ "$(wc -l < "$STATE/loaded" | tr -d '\'' '\'')" -eq 2 ]'
run status
check "status shows an idle runner" 'grep -q "build-1: running, idle" "$WORK/out"'
# A job in progress: the runner's Runner.Worker process.
printf '#!/bin/bash\nsleep 30\n' > "$runners/build-1/app/bin/Runner.Worker"
chmod +x "$runners/build-1/app/bin/Runner.Worker"
"$runners/build-1/app/bin/Runner.Worker" &
worker=$!
run status
{ kill "$worker" && wait "$worker"; } 2>/dev/null
check "status shows a busy runner" 'grep -q "build-1: running, busy" "$WORK/out"'
check "and only that one" 'grep -q "ui-1: running, idle" "$WORK/out"'

TEST_MANAGER_UID=0 run install
check "a session of another user is refused" 'grep -q "su, sudo -u and SSH do not work" "$WORK/out"'

: > "$STATE/calls"
printf 'y\n\n' | run uninstall
check "uninstall succeeds" '[ ! -e "$runners" ] && [ ! -s "$STATE/loaded" ] && [ -z "$(agent build-1)$(agent ui-1)" ]'
check "uninstall without a token cleans up locally" 'grep -q "remove --local" "$STATE/calls"'
check "sandboxed runner is removed in the sandbox" 'grep -q "remove --local token= sandboxed=yes" "$STATE/calls"'

# A runner installed by an earlier version: svc.sh service, sandboxed, no marker.
write_config "BUILD_SANDBOX=1" "BUILD_COUNT=1" "UI_COUNT=0"
run install
rm -f "$runners/build-1/sandboxed" "$(agent build-1)"
: > "$STATE/loaded"
legacy="$FAKE_HOME/Library/LaunchAgents/actions.runner.acme-app.testmac-build-1.plist"
plutil -create xml1 "$legacy"
plutil -insert ProgramArguments -json '["/usr/bin/sandbox-exec","-f","x","runsvc.sh"]' "$legacy"
echo "$legacy" > "$runners/build-1/app/.service"
write_config "BUILD_SANDBOX=0" "BUILD_COUNT=1" "UI_COUNT=0"
: > "$STATE/calls"
printf 'y\n\n' | run uninstall
check "legacy sandboxed runner is removed in the sandbox" 'grep -q "remove --local token= sandboxed=yes" "$STATE/calls"'
check "and its old service is gone" '[ ! -e "$legacy" ] && [ ! -e "$runners" ]'

hook_dir="$WORK/hook/runners/build-1"
mkdir -p "$hook_dir/derived-data"
touch -t 202001010000 "$WORK/old-file"
CI_DERIVED_DATA="$hook_dir/derived-data" TMPDIR="$hook_dir/tmp/" "$SETUP/hooks/job-started.sh" > "$WORK/out" 2>&1
check "hook recreates a deleted TMPDIR" '[ -d "$hook_dir/tmp" ]'
mv "$WORK/old-file" "$hook_dir/tmp/"
touch "$hook_dir/tmp/new-file"
CI_DERIVED_DATA="$hook_dir/derived-data" TMPDIR="$hook_dir/tmp/" "$SETUP/hooks/job-started.sh" > "$WORK/out" 2>&1
check "hook removes old temporary files and keeps new ones" '[ ! -e "$hook_dir/tmp/old-file" ] && [ -e "$hook_dir/tmp/new-file" ]'

if [ "$FAILED" -ne 0 ]; then
  echo "Some checks failed."
  exit 1
fi
echo "All checks passed."
