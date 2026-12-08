# shellcheck shell=bash
# Runs the one Forgejo job the desktop passed into this VM, and reports how it went on the
# status disk. CONFIG (runner config), INPUT (the unpacked input disk), DATA (the data disk's
# mount point) and STATUS_DISK (the status disk) are set by the Nix wrapper.

# writeShellApplication sets errexit, but command substitutions drop it without this.
shopt -s inherit_errexit

# Writes one line at the start of the status disk, which the desktop reads after the VM exits
report() {
  printf '%-63s\n' "$1" | dd of="$STATUS_DISK" conv=notrunc,fsync status=none
}

mkdir -p "$HOME"

# A VM stopped mid-job leaves its containers in podman's store on the data disk, where they
# would hold space until removed
podman rm --all --force --volumes >/dev/null
podman volume prune --force >/dev/null

# From here on, the runner may use its registration, so the desktop must not reuse it
report started
status=0
forgejo-runner one-job --config "$CONFIG" --handle "$(<"$INPUT/handle")" || status=$?
report "exit $status"

# The images stay on the data disk for the next jobs, until it's mostly full
used=$(df --output=pcent "$DATA" | tail -n 1 | tr -dc 0-9)
if ((used > 75)); then
  echo "The data disk is ${used}% full, so removing all images"
  podman system prune --all --force --volumes >/dev/null
fi
