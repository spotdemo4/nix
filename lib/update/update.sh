#!/usr/bin/env bash
# Usage: update [--now] [REVISION]
#
# Updates the configuration checkout (/etc/nixos, or /etc/nix-darwin) to origin/main and
# switches to it. Automatic updates also collect garbage when it's due (trev.update.gc), after
# waiting until the host has been idle (trev.update.idle). --now updates right away, and
# leaves garbage collection to them.
# Shared by the NixOS and nix-darwin update modules.

DIRECTORY=@directory@
STATE_DIRECTORY=@stateDirectory@
RETRY_FILE=@retryFile@
WAIT_FOR_IDLE=@waitForIdle@
IDLE_MINUTES=@idleMinutes@
IDLE_CHECK=(@idleCheck@)
WRAPPER=(@wrapper@)
# keeps the host awake while it switches
INHIBIT=(@inhibit@)
SWITCH=@switch@
GC_ENABLE=@gcEnable@
GC_INTERVAL_DAYS=@gcIntervalDays@
GC=@gc@
# the current generation's updater, which a run waiting for idle switches to
CURRENT=@current@
# CI workers on the host start no jobs while a file here names a running process, since a
# switch can restart them and cancel their jobs. Each run makes one named after its own PID,
# holding the run's start time as ps gives it, so one run finishing doesn't release another's
# hold, and a killed run's file stops holding, even once another process has taken its PID.
HOLD_DIRECTORY=@holdDirectory@
HOLD_FILE="$HOLD_DIRECTORY/$$"
# the same ps as the CI workers', so the start times match
PS=@ps@
# modified when garbage was last collected
GC_STAMP="$STATE_DIRECTORY/gc"

ARGS=("$@")
AUTOMATIC=true
if [ "${1:-}" = "--now" ]; then
    AUTOMATIC=false
    WAIT_FOR_IDLE=false
    shift
fi

REVISION="${1:-}"
if [ -n "$REVISION" ] && [[ ! "$REVISION" =~ ^[0-9a-f]{40}$ ]]; then
    echo "invalid revision: $REVISION" >&2
    exit 1
fi

# Fetches origin, and sets UPDATE and TARGET_REVISION to whether and what to update to
function find_update() {
    echo "checking for updates"
    # a hung fetch would keep the lock, and with it every other update, forever
    if ! timeout 5m git fetch origin; then
        echo "could not fetch updates"
        exit 1
    fi

    UPDATE=false
    TARGET_REVISION="$(git rev-parse --verify origin/main)"
    if [ -n "$REVISION" ]; then
        if [ "$REVISION" != "$TARGET_REVISION" ]; then
            echo "ignoring revision that is not the current origin/main: $REVISION" >&2
            return
        fi

        if ! git merge-base --is-ancestor HEAD "$REVISION"; then
            echo "ignoring revision that is not a descendant of HEAD: $REVISION" >&2
            return
        fi
    fi

    if [ "$(git rev-parse HEAD)" != "$TARGET_REVISION" ] || [ -e "$RETRY_FILE" ]; then
        UPDATE=true
    fi
}

# Sets GC_DUE to whether this run should collect garbage
function find_gc() {
    GC_DUE=false
    if ! $AUTOMATIC || ! $GC_ENABLE; then
        return
    fi

    if [ ! -e "$GC_STAMP" ] ||
        (($(date +%s) - $(stat -c %Y "$GC_STAMP") >= GC_INTERVAL_DAYS * 86400)); then
        GC_DUE=true
    fi
}

# Finds what to do, or exits when there's nothing
function plan() {
    find_update
    find_gc
    if ! $UPDATE && ! $GC_DUE; then
        exit 0
    fi
}

# Starts over with the current generation's updater when the host switched to a generation
# with a different one, such as through the update command, while this run waited. The
# service doesn't restart when it changes, since that would stop a run in its own switch, so
# a run that waits for days would otherwise keep its old idle check and settings.
function follow_current_updater() {
    local current
    # -e, unlike -f, fails when the path is missing, such as before the first generation with it
    current="$(readlink -e "$CURRENT" 2>/dev/null)" || return 0
    if [ -x "$current" ] && [ "$current" != "$(readlink -e "$0")" ]; then
        echo "the host switched to a new updater while this run waited, so starting over with it"
        exec "$current" "${ARGS[@]}"
    fi
}

# Holds off new CI jobs until release_jobs, or until this run exits. The start time is in UTC
# and the C locale, like the workers read it, whatever the environment of the run.
function hold_jobs() {
    mkdir -p "$HOLD_DIRECTORY" &&
        LC_ALL=C TZ=UTC "$PS" -o lstart= -p $$ >"$HOLD_FILE"
}

function release_jobs() {
    rm -f "$HOLD_FILE"
}
trap release_jobs EXIT

# Returns once every check over the last IDLE_MINUTES found the host idle
function wait_for_idle() {
    echo "waiting until the host has been idle for $IDLE_MINUTES minutes"
    local idle_since=$SECONDS
    while ((SECONDS - idle_since < IDLE_MINUTES * 60)); do
        sleep 1m
        follow_current_updater
        if ! "${IDLE_CHECK[@]}"; then
            idle_since=$SECONDS
        fi
    done
    echo "host is idle"
}

# A job that starts between the last idle check and the switch would be cancelled by it. So
# this holds new jobs off, gives one that a worker was already starting a minute to show, and
# checks once more. Fails, releasing the hold, when the host got busy.
function hold_while_idle() {
    # this runs in a condition, where errexit doesn't apply
    if ! hold_jobs; then
        echo "could not hold new CI jobs off" >&2
        exit 1
    fi
    sleep 1m
    if "${IDLE_CHECK[@]}"; then
        return 0
    fi
    release_jobs
    echo "the host got busy again"
    return 1
}

exec 9>"$STATE_DIRECTORY/lock"
flock 9

cd "$DIRECTORY" || { echo "could not change directory to $DIRECTORY"; exit 1; }
plan

if $WAIT_FOR_IDLE; then
    while true; do
        # let other updates (e.g. the update command) run while this one waits
        flock --unlock 9
        wait_for_idle
        flock 9

        # origin/main may have moved on, or another run may have done the work, while this one
        # waited
        plan
        # held only from here, so waiting for the lock or a fetch doesn't keep jobs waiting
        if hold_while_idle; then
            break
        fi
    done
fi

if $GC_DUE; then
    # claimed while locked, so concurrent runs don't collect garbage too
    touch "$GC_STAMP"
fi

if $UPDATE; then
    echo "updating to $TARGET_REVISION"
    git reset --hard "$TARGET_REVISION"

    # the update command doesn't wait for running jobs, but still keeps new ones from starting
    hold_jobs
    if ! "${INHIBIT[@]}" "${WRAPPER[@]}" "$SWITCH"; then
        # keep older generations to roll back to while the switch fails
        if $GC_DUE; then
            rm -f "$GC_STAMP"
        fi
        exit 1
    fi
fi

# garbage collection doesn't touch the checkout, so the update command can run meanwhile,
# and doesn't restart workers, so jobs can too
flock --unlock 9
release_jobs

if $GC_DUE; then
    echo "collecting garbage"
    if ! "${WRAPPER[@]}" "$GC"; then
        rm -f "$GC_STAMP"
        exit 1
    fi
fi
