#!/usr/bin/env bash
# Collects garbage when it's due (trev.update.gc), once the host has been idle for a while
# (trev.update.gc.idle). It runs apart from the updates, so they don't wait for it.
# Shared by the NixOS and nix-darwin update modules.

STATE_DIRECTORY=@stateDirectory@
RETRY_FILE=@retryFile@
INTERVAL_DAYS=@intervalDays@
WAIT_FOR_IDLE=@waitForIdle@
IDLE_MINUTES=@idleMinutes@
IDLE_CHECK=(@idleCheck@)
WRAPPER=(@wrapper@)
COLLECT=@collect@
# modified when garbage was last collected
STAMP="$STATE_DIRECTORY/gc"

if [ -e "$STAMP" ] &&
    (($(date +%s) - $(stat -c %Y "$STAMP") < INTERVAL_DAYS * 86400)); then
    exit 0
fi

# Returns once every check over the last IDLE_MINUTES found the host idle
function wait_for_idle() {
    echo "waiting until the host has been idle for $IDLE_MINUTES minutes"
    local idle_since=$SECONDS
    while ((SECONDS - idle_since < IDLE_MINUTES * 60)); do
        sleep 1m
        if ! "${IDLE_CHECK[@]}"; then
            idle_since=$SECONDS
        fi
    done
    echo "host is idle"
}

if $WAIT_FOR_IDLE; then
    wait_for_idle
fi

# the file is there from the start of a switch until one succeeds
if [ -e "$RETRY_FILE" ]; then
    echo "the last update hasn't succeeded, so keeping older generations to roll back to"
    exit 0
fi

echo "collecting garbage"
"${WRAPPER[@]}" "$COLLECT"
touch "$STAMP"
