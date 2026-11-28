#!/usr/bin/env bash
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
ROOT=$(mktemp -d "${TMPDIR:-/var/tmp}/syncthing-monitor-update-notifications.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
SHIMS="$ROOT/shims"
SUPPORT="$ROOT/support"
STATE_DIR="$ROOT/state"
CHECKOUT="$ROOT/checkout"
INSTALLER="$ROOT/installer"
LOG="$STATE_DIR/update.log"
export HOME="$ROOT/home"
export XDG_DATA_HOME="$ROOT/data"
export CALLS="$ROOT/notifications.log"
failures=0

if ((EUID == 0)); then
    echo "run this as a regular user"
    exit 1
fi
if [[ ! -S /run/user/$(id -u)/bus ]]; then
    echo "skipped: the system update only finishes while the owner's session bus exists"
    exit 0
fi

mkdir -p "$SHIMS" "$SUPPORT" "$STATE_DIR" "$HOME" "$XDG_DATA_HOME" "$CHECKOUT" "$INSTALLER"
for tool in bash cat cut dirname find sha256sum sort sed flock tee rm mkdir mv cp readlink basename env uname head tr touch getent id git grep wc mktemp ssh; do
    command -v "$tool" >/dev/null && ln -s "$(command -v "$tool")" "$SHIMS/$tool"
done
cat >"$SHIMS/runuser" <<'SHIM'
#!/bin/bash
shift 3
shift 2
while [[ $1 == *=* ]]; do shift; done
exec "$@"
SHIM
cat >"$SHIMS/sudo" <<'SHIM'
#!/bin/bash
exec "$@"
SHIM
cat >"$SHIMS/install" <<'SHIM'
#!/bin/bash
SHIM
cat >"$SHIMS/pacman" <<'SHIM'
#!/bin/bash
echo "kpackage 6.20-1"
SHIM
cat >"$SHIMS/gdbus" <<'SHIM'
#!/bin/bash
if [[ -n ${GDBUS_FAILS:-} ]]; then
    echo "$GDBUS_FAILS" >&2
    exit 1
fi
printf '%s\n' "$*" >>"$CALLS"
SHIM
chmod +x "$SHIMS/runuser" "$SHIMS/sudo" "$SHIMS/install" "$SHIMS/pacman" "$SHIMS/gdbus"

cp "$REPO/packaging/lib.sh" "$SUPPORT/"
sed "s|^SUPPORT=.*|SUPPORT=\"$SUPPORT\"|" "$REPO/packaging/system-update" >"$SUPPORT/system-update"
chmod +x "$SUPPORT/system-update"
cat >"$INSTALLER/install.sh" <<'SHIM'
#!/bin/bash
echo "the installer could not install the widget"
exit 1
SHIM
chmod +x "$INSTALLER/install.sh"
printf '%s\n%s\n%s\n' "$CHECKOUT" "$(id -un)" "$INSTALLER" >"$STATE_DIR/source"
git -C "$CHECKOUT" init --quiet
git -C "$CHECKOUT" -c user.name=test -c user.email=test@example.invalid commit --quiet --allow-empty -m initial

check() {
    local description=$1
    shift
    if "$@"; then
        echo "  ok    $description"
    else
        echo "  FAIL  $description"
        failures=$((failures + 1))
    fi
}

notified() {
    grep -qF -- "$1" "$CALLS" 2>/dev/null
}

notifications() {
    [[ -f $CALLS ]] || { echo 0; return; }
    wc -l <"$CALLS"
}

update() {
    PATH="$SHIMS" UPDATE_SOURCE_STATE="$STATE_DIR/source" "$SUPPORT/system-update" 2>&1 | cat >"$ROOT/update.out" || true
}

echo "A failed system update"
update
check "it records the failure" test -s "$STATE_DIR/update-failed"
check "it notifies once" test "$(notifications)" = 1
check "the notification says the update failed" notified "Syncthing Monitor update failed"
check "the notification is critical" notified "<byte 2>"
check "the notification never expires" notified "{'urgency': <byte 2>} 0"
check "the notification names the log" notified "$LOG"
check "the notification names the retry" notified "run ./install.sh in $CHECKOUT"
check "the log holds the reason" grep -q "the installer could not install the widget" "$LOG"
check "the failed marker holds the revision and the package fingerprint" grep -q "$(git -C "$CHECKOUT" rev-parse HEAD) [0-9a-f]\{64\}" "$STATE_DIR/update-failed"

echo "A later update with the same inputs"
: >"$CALLS"
cp "$LOG" "$ROOT/first.log"
update
check "it is skipped" grep -q "last update failed for these inputs, skipping" "$ROOT/update.out"
check "the skip notifies once" test "$(notifications)" = 1
check "the skip notification says the update was skipped" notified "Syncthing Monitor update skipped"
check "the skip notification is critical" notified "{'urgency': <byte 2>} 0"
check "the skip notification names the log" notified "$LOG"
check "the skip notification names the retry" notified "run ./install.sh in $CHECKOUT"
check "the skip leaves the failure log" cmp -s "$LOG" "$ROOT/first.log"

echo "A changed system library"
cp "$STATE_DIR/update-failed" "$ROOT/first.failed"
cat >"$SHIMS/pacman" <<'SHIM'
#!/bin/bash
echo "kpackage 6.21-1"
SHIM
: >"$CALLS"
update
check "it is tried again" notified "Syncthing Monitor update failed"
check "it is not skipped" test "$(grep -c 'last update failed' "$ROOT/update.out")" = 0
check "the failed marker follows the library versions" test "$(<"$STATE_DIR/update-failed")" != "$(<"$ROOT/first.failed")"

echo "A notification that cannot be sent"
rm -f "$STATE_DIR/update-failed"
: >"$CALLS"
GDBUS_FAILS="no notification service on the bus" update
check "the reason is logged" grep -q 'could not send the "Syncthing Monitor update failed" desktop notification: no notification service on the bus' "$ROOT/update.out"
check "the failure is still recorded" test -s "$STATE_DIR/update-failed"

echo "A missing installer"
rm -f "$STATE_DIR/update-failed"
rm "$INSTALLER/install.sh"
: >"$CALLS"
PATH="$SHIMS" UPDATE_SOURCE_STATE="$STATE_DIR/source" "$SUPPORT/system-update" 2>&1 | cat >"$ROOT/update.out" || true
check "it records the failure" test -s "$STATE_DIR/update-failed"
check "it notifies critically" notified "{'urgency': <byte 2>} 0"
check "the notification names the missing installer" notified "$INSTALLER/install.sh is missing"
check "the notification names the log" notified "$LOG"
check "the notification names the repair" notified "run ./install.sh in $CHECKOUT"
check "the log holds the reason" grep -q "$INSTALLER/install.sh is missing" "$LOG"
rm -f "$STATE_DIR/update-failed"
PATH="$SHIMS" UPDATE_SOURCE_STATE="$STATE_DIR/source" "$SUPPORT/system-update" >/dev/null 2>&1 && missing_status=0 || missing_status=$?
check "it exits nonzero" test "$missing_status" = 1

echo "A failed login update"
ORIGIN="$ROOT/origin.git"
PUSHER="$ROOT/pusher"
LOGIN_CHECKOUT="$ROOT/login-checkout"
USER_LOG="$HOME/.local/state/syncthing-monitor/update.log"
git init --quiet --bare --initial-branch=main "$ORIGIN"
git clone --quiet "$ORIGIN" "$PUSHER" 2>/dev/null
mkdir -p "$PUSHER/packaging"
cp "$REPO/install.sh" "$PUSHER/install.sh"
cp "$REPO/packaging/lib.sh" "$PUSHER/packaging/lib.sh"
git -C "$PUSHER" add -A
git -C "$PUSHER" -c user.name=test -c user.email=test@example.invalid commit --quiet -m first
git -C "$PUSHER" push --quiet origin HEAD:main
git clone --quiet "$ORIGIN" "$LOGIN_CHECKOUT"
git -C "$PUSHER" -c user.name=test -c user.email=test@example.invalid commit --quiet --allow-empty -m second
git -C "$PUSHER" push --quiet origin HEAD:main
rm "$SHIMS/install"
ln -s "$(command -v install)" "$SHIMS/install"
: >"$CALLS"
PATH="$SHIMS" SYNCTHING_MONITOR_SOURCE_DIR="$LOGIN_CHECKOUT" "$LOGIN_CHECKOUT/install.sh" --login-update 2>&1 | cat >"$ROOT/login.out" || true
check "it notifies once" test "$(notifications)" = 1
check "the notification says the update failed" notified "Syncthing Monitor update failed"
check "the notification is critical" notified "{'urgency': <byte 2>} 0"
check "the notification names the log" notified "$USER_LOG"
check "the notification names the retry" notified "run ./install.sh in $LOGIN_CHECKOUT"
check "the log holds the reason" grep -q "kpackagetool6 is required" "$USER_LOG"

if ((failures)); then
    echo "$failures check(s) failed"
    exit 1
fi
echo "All update notification checks passed."
