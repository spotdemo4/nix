# shellcheck shell=bash
# Runs the one Forgejo job the host passed into this VM, and reports how it went on the
# status disk. CONFIG (runner config), INPUT (the unpacked input disk), DATA (the data disk's
# mount point), STATUS_DISK (the status disk) and MIN_FREE_GIB are set by the Nix wrapper.

# writeShellApplication sets errexit, but command substitutions drop it without this.
shopt -s inherit_errexit

# Writes one line at the start of the status disk, which the host reads after the VM exits
report() {
  printf '%-63s\n' "$1" | dd of="$STATUS_DISK" conv=notrunc,fsync status=none
}

# MiB the data disk has free
free_mib() {
  df --output=avail --block-size=1M "$DATA" | tail -n 1 | tr -dc 0-9
}

# succeeds while the data disk has less than MIN_FREE_GIB free
low_on_space() {
  local free
  free=$(free_mib)
  if ((free < MIN_FREE_GIB * 1024)); then
    echo "The data disk has $((free / 1024)) GiB free, less than the $MIN_FREE_GIB GiB a job gets"
    return 0
  fi
  return 1
}

mkdir -p "$HOME"

# A VM stopped mid-job leaves its containers in podman's store on the data disk, where they
# would hold space until removed
podman rm --all --force --volumes >/dev/null
podman volume prune --force >/dev/null

# What earlier jobs left on the data disk stays for the next ones, as long as every job
# still starts with MIN_FREE_GIB free for its container's /nix store: the images go first,
# then the actions caches, which the runner only expires by age. Each cache goes whole,
# since the runner's database would still list entries whose files were gone.
if low_on_space; then
  echo "Removing all images"
  podman system prune --all --force --volumes >/dev/null
  if low_on_space; then
    echo "Removing the actions caches"
    rm -rf "$DATA/cache" "$HOME/.cache"
  fi
fi

# From here on, the runner may use its registration, so the host must not reuse it
report started
status=0
forgejo-runner one-job --config "$CONFIG" --handle "$(<"$INPUT/handle")" || status=$?
report "exit $status"
