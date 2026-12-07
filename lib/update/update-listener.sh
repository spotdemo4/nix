#!/usr/bin/env bash

# Starts an update on each revision announced on the ntfy topic.
# Shared by the NixOS and nix-darwin update modules.

NTFY_URL=@ntfyUrl@
# command that starts an update to the revision it's given
TRIGGER=(@trigger@)

if [[ "${1:-}" == "--trigger" ]]; then
    revision="${NTFY_MESSAGE:-}"

    if [[ ! "$revision" =~ ^[0-9a-f]{40}$ ]]; then
        echo "ignoring invalid revision: $revision" >&2
        exit 0
    fi

    echo "received update notification for revision: $revision"
    exec "${TRIGGER[@]}" "$revision"
fi

exec ntfy subscribe "$NTFY_URL" "$0 --trigger"
