#!/bin/bash
# Checks sandbox/build.sb: what a sandboxed job must not do, and what it still needs to do.
# Uses a scratch copy of this directory; changes nothing outside it except one temporary process.
# Commands passed to the checks are run later, some by another shell: their $ must stay literal.
# shellcheck disable=SC2016
set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mktemp -d)"
WORK="$(cd "$WORK" && pwd -P)"
SETUP="$WORK/host-runners"
RUNNER="$SETUP/runners/build-1"
OTHER="$SETUP/runners/build-2"
HOME_REAL="$(cd "$HOME" && pwd -P)"
FAILED=0
VICTIM=""
SANDBOXED_VICTIM=""

cleanup() {
  if [ -n "$VICTIM" ]; then { kill "$VICTIM" && wait "$VICTIM"; } 2>/dev/null; fi
  if [ -n "$SANDBOXED_VICTIM" ]; then { kill "$SANDBOXED_VICTIM" && wait "$SANDBOXED_VICTIM"; } 2>/dev/null; fi
  rm -rf "${WORK:?}"
}
trap cleanup EXIT

mkdir -p "$SETUP"
cp -R "$SRC/sandbox" "$SRC/hooks" "$SRC/setup.sh" "$SETUP/"
for dir in "$RUNNER" "$OTHER"; do
  mkdir -p "$dir/app" "$dir/derived-data" "$dir/spm" "$dir/tmp"
  echo secret > "$dir/app/.credentials"
done

eval "$(sed -n '/^parents_regex()/,/^}/p' "$SRC/setup.sh")"
PARENTS="$(parents_regex "$RUNNER")"

sb() {
  /usr/bin/sandbox-exec -D "HOME=$HOME_REAL" -D "SETUP=$SETUP" -D "RUNNER=$RUNNER" \
    -D "PARENTS=$PARENTS" -f "$SETUP/sandbox/build.sb" "$@"
}

denied() { # description, command...
  local what="$1"
  shift
  if sb "$@" >/dev/null 2>&1; then
    echo "FAIL  allowed: $what"
    FAILED=1
  else
    echo "ok    denied:  $what"
  fi
}

# Like denied, for a path that must exist, otherwise the check proves nothing.
denied_at() { # description, path that must exist, command...
  local what="$1" path="$2"
  shift 2
  if [ ! -e "$path" ]; then
    echo "skip  $what: $path does not exist"
    return 0
  fi
  denied "$what" "$@"
}

allowed() { # description, command...
  local what="$1"
  shift
  if sb "$@" >/dev/null 2>&1; then
    echo "ok    allowed: $what"
  else
    echo "FAIL  denied:  $what"
    FAILED=1
  fi
}

sleep 300 &
VICTIM=$!
# Started directly, not through sb, so that $! is the sandboxed process itself.
/usr/bin/sandbox-exec -D "HOME=$HOME_REAL" -D "SETUP=$SETUP" -D "RUNNER=$OTHER" \
  -D "PARENTS=$(parents_regex "$OTHER")" -f "$SETUP/sandbox/build.sb" /bin/sleep 300 &
SANDBOXED_VICTIM=$!

denied "read another runner's credentials" /bin/cat "$OTHER/app/.credentials"
denied "read setup.sh" /bin/cat "$SETUP/setup.sh"
denied "list the keychains" /bin/ls "$HOME_REAL/Library/Keychains"
denied "list ~/Library"  /bin/ls "$HOME_REAL/Library"
denied_at "list ~/.ssh" "$HOME_REAL/.ssh" /bin/ls -a "$HOME_REAL/.ssh"
denied "write to the home directory" /usr/bin/touch "$HOME_REAL/.sandbox-test"
denied_at "write to LaunchAgents" "$HOME_REAL/Library/LaunchAgents" /usr/bin/touch "$HOME_REAL/Library/LaunchAgents/sandbox-test.plist"
denied "write to /private/tmp" /usr/bin/touch "/private/tmp/sandbox-test.$$"
denied "create a named directory in /Volumes" /bin/mkdir "/Volumes/sandbox-test.$$"
denied_at "write to SwiftPM configuration" "$HOME_REAL/Library/org.swift.swiftpm" /usr/bin/touch "$HOME_REAL/Library/org.swift.swiftpm/sandbox-test"
denied "write to the setup directory" /usr/bin/touch "$SETUP/sandbox-test"
denied "write to the runner directory" /usr/bin/touch "$RUNNER/sandboxed"
denied "change the sandbox profile" /bin/sh -c "echo >> '$SETUP/sandbox/build.sb'"
denied "write to another runner" /usr/bin/touch "$OTHER/app/x"
denied "create app/.service" /usr/bin/touch "$RUNNER/app/.service"
denied "replace app" /bin/mv "$RUNNER/app" "$RUNNER/app.old"
denied "change preferences" /usr/bin/defaults write local.sandbox-test key value
denied "stop a process outside the sandbox" /bin/kill -0 "$VICTIM"
sleep 1
denied "stop a process of another sandbox" /bin/kill -0 "$SANDBOXED_VICTIM"
# These two need a control: run unsandboxed first, so a check that fails for another reason
# is skipped rather than counted as denied.
denied_if_possible() { # description, command...
  local what="$1"
  shift
  if ! "$@" >/dev/null 2>&1; then
    echo "skip  $what: not possible here even without the sandbox"
    return 0
  fi
  denied "$what" "$@"
}
# TIOCSTI pushes input into the terminal; script gives the command a terminal of its own.
denied_if_possible "inject input into the terminal" /usr/bin/script -q /dev/null /usr/bin/perl -e \
  'my $c = "x"; open(T, "+<", "/dev/tty") or exit 2; ioctl(T, 0x80017472, $c) or exit 1' </dev/null
# A program built here has no hardened runtime, like Runner.Listener, so a debugger may attach to it.
if printf 'int main(void) { for (;;) {} }' | xcrun clang -x c - -o "$WORK/spin" 2>/dev/null; then
  "$WORK/spin" &
  SPIN=$!
  # perl's alarm keeps a hanging attach, for example waiting for authorization, from blocking the test.
  denied_if_possible "attach a debugger to a process outside the sandbox" /bin/sh -c \
    "/usr/bin/perl -e 'alarm 30; exec @ARGV' '$(xcrun --find lldb)' --batch -o 'process attach -p $SPIN' \
      -o 'expr 1+1' -o 'process detach' 2>&1 | grep -q '= 2'"
  { kill "$SPIN" && wait "$SPIN"; } 2>/dev/null
else
  echo "skip  attach a debugger: no compiler"
fi
denied "open an app" /usr/bin/open -a TextEdit
denied "start a launchd job" /bin/launchctl submit -l local.sandbox-test -- /usr/bin/true

allowed "write to its own app" /usr/bin/touch "$RUNNER/app/x"
allowed "write to its own tmp" /usr/bin/touch "$RUNNER/tmp/x"
allowed "write to its own DerivedData" /usr/bin/touch "$RUNNER/derived-data/x"
allowed "write to the user temp directory" /bin/sh -c 'f="$(getconf DARWIN_USER_TEMP_DIR)sandbox-test.$$" && touch "$f" && rm "$f"'
# Read-write and at a new /Volumes/<UUID>, as Sparkle's generate_appcast mounts a release.
mkdir "$WORK/image"
if hdiutil create -quiet -fs HFS+ -volname sandbox-test -srcfolder "$WORK/image" "$RUNNER/tmp/test.dmg"; then
  allowed "mount a disk image at /Volumes/<UUID>" /bin/sh -c \
    'm="/Volumes/$(uuidgen)" && hdiutil attach -quiet -nobrowse -mountpoint "$m" "$1" && hdiutil detach -quiet "$m"' \
    sh "$RUNNER/tmp/test.dmg"
else
  echo "skip  mount a disk image: could not create one"
fi
allowed "stop its own child" /bin/sh -c 'sleep 30 & kill $!'
allowed "run ps" /bin/ps -p $$
allowed "list the directories above the runner" /bin/ls "$SETUP/runners" "$SETUP" "$HOME_REAL"
allowed "run git" /usr/bin/git --version

if [ "$FAILED" -ne 0 ]; then
  echo "Some checks failed."
  exit 1
fi
echo "All checks passed."
