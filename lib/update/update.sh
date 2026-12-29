#!/usr/bin/env bash
# Usage: update [REVISION]
#
# Updates the configuration checkout (/etc/nixos, or /etc/nix-darwin) to origin/main and
# switches to it right away. Services that a restart would interrupt in the middle of their work
# aren't restarted by the switch, but restart later, once they're done: the CI workers between
# two jobs, and others through lib/restart-when-idle.
# Shared by the NixOS and nix-darwin update modules.

DIRECTORY=@directory@
STATE_DIRECTORY=@stateDirectory@
RETRY_FILE=@retryFile@
WRAPPER=(@wrapper@)
# keeps the host awake while it switches
INHIBIT=(@inhibit@)
SWITCH=@switch@

REVISION="${1:-}"
if [ -n "$REVISION" ] && [[ ! "$REVISION" =~ ^[0-9a-f]{40}$ ]]; then
    echo "invalid revision: $REVISION" >&2
    exit 1
fi

exec 9>"$STATE_DIRECTORY/lock"
flock 9

cd "$DIRECTORY" || { echo "could not change directory to $DIRECTORY"; exit 1; }

echo "checking for updates"
# a hung fetch would keep the lock, and with it every other update, forever
if ! timeout 5m git fetch origin; then
    echo "could not fetch updates"
    exit 1
fi

TARGET_REVISION="$(git rev-parse --verify origin/main)"
if [ -n "$REVISION" ]; then
    if [ "$REVISION" != "$TARGET_REVISION" ]; then
        echo "ignoring revision that is not the current origin/main: $REVISION" >&2
        exit 0
    fi

    if ! git merge-base --is-ancestor HEAD "$REVISION"; then
        echo "ignoring revision that is not a descendant of HEAD: $REVISION" >&2
        exit 0
    fi
fi

if [ "$(git rev-parse HEAD)" = "$TARGET_REVISION" ] && [ ! -e "$RETRY_FILE" ]; then
    exit 0
fi

echo "updating to $TARGET_REVISION"
git reset --hard "$TARGET_REVISION"
"${INHIBIT[@]}" "${WRAPPER[@]}" "$SWITCH"
