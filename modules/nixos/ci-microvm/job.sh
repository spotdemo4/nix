# shellcheck shell=bash
# Runs the one Forgejo job the host passed into this VM, and reports how it went on the
# status disk. CONFIG (runner config), INPUT (the unpacked input disk), DATA (the data disk's
# mount point), STATUS_DISK (the status disk), MIN_FREE_GIB, and HOST_CACHE_PORT and
# HOST_CACHE_KEY (empty without a host cache) are set by the Nix wrapper.

# writeShellApplication sets errexit, but command substitutions drop it without this.
shopt -s inherit_errexit

# Writes one line at the start of the status disk, which the host reads after the VM exits
report() {
  printf '%-63s\n' "$1" | dd of="$STATUS_DISK" conv=notrunc,fsync status=none
}

# btrfs gives whole chunks of the disk to either data or metadata. A deleted job leaves data
# chunks that are mostly empty but still taken, and once no chunk is left for the metadata to
# grow into, writes fail for lack of space with most of the disk free. So when fewer are left
# than a job needs, this packs the data into fewer chunks, which gives the rest back.
reclaim_chunks() {
  local usage
  if ! usage=$(btrfs filesystem usage --raw "$DATA") ||
    [[ ! $usage =~ Device\ unallocated:[[:space:]]+([0-9]+) ]]; then
    echo "Couldn't read how much of the data disk is unallocated" >&2
    return 0
  fi
  if ((BASH_REMATCH[1] < MIN_FREE_GIB * 1024 ** 3)); then
    btrfs balance start -dusage=50 "$DATA" >/dev/null ||
      echo "Couldn't reclaim the data disk's mostly empty chunks" >&2
  fi
}

# MiB the data disk has free
free_mib() {
  # btrfs only counts what was just deleted as free once it's synced
  sync --file-system "$DATA"
  reclaim_chunks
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
# would hold space until removed. Every job leaves volumes too: the runner names its own, and
# so does buildx, and podman only prunes unnamed ones without --all.
podman rm --all --force --volumes >/dev/null
podman volume prune --all --force >/dev/null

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

# The host's binary cache is at the gateway, which differs per VM, so the jobs' nix settings
# are added to the runner's config here; the runner passes them to every job. Jobs try it
# before the other caches, and trust its key as well as theirs.
if [[ -n $HOST_CACHE_PORT ]]; then
  nix_config="extra-substituters = http://$(<"$INPUT/gateway"):$HOST_CACHE_PORT"$'\n'"extra-trusted-public-keys = $HOST_CACHE_KEY"
  jq --arg nix "$nix_config" '.runner.envs.NIX_CONFIG = $nix' "$CONFIG" >"$INPUT/runner.config.json"
  CONFIG=$INPUT/runner.config.json
fi

# From here on, the runner may use its registration, so the host must not reuse it
report started
status=0
forgejo-runner one-job --config "$CONFIG" --handle "$(<"$INPUT/handle")" || status=$?
report "exit $status"
