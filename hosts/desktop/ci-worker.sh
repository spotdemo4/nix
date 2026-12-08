# shellcheck shell=bash
# Runs Forgejo CI jobs one at a time on this worker's cores, but only starts one while the
# desktop leaves those cores idle, and while no suspend is coming.
# CONFIGS (one runner config per scope), CONTAINER_HOST (podman socket), SLICE_DIR (the slot's
# cgroup), CPUS (cpuset list), MAX_BUSY (percent), SAMPLE (seconds), IDLE_FILE, IDLE_USER,
# INTERVAL and WORKERS are set by the Nix wrapper, and SLOT by the unit.

# writeShellApplication sets errexit, but command substitutions drop it without this.
shopt -s inherit_errexit

# expand a cpuset list like 8-9,24-25 into /proc/stat names
cores=()
IFS=, read -ra ranges <<<"$CPUS"
for range in "${ranges[@]}"; do
  for ((cpu = ${range%-*}; cpu <= ${range#*-}; cpu++)); do
    cores+=("cpu$cpu")
  done
done

# prints the busy and total jiffies of this worker's cores
jiffies() {
  local name user nice system idle iowait irq softirq steal busy=0 total=0
  while read -r name user nice system idle iowait irq softirq steal _; do
    for core in "${cores[@]}"; do
      if [[ $name == "$core" ]]; then
        busy=$((busy + user + nice + system + irq + softirq + steal))
        total=$((total + user + nice + system + idle + iowait + irq + softirq + steal))
      fi
    done
  done </proc/stat
  echo "$busy $total"
}

# succeeds when the desktop used at most MAX_BUSY percent of this worker's cores while
# sampling; between jobs nothing of ours runs on them, so all of that use is the desktop's
cores_idle() {
  local busy1 total1 busy2 total2
  read -r busy1 total1 < <(jiffies)
  sleep "$SAMPLE"
  read -r busy2 total2 < <(jiffies)
  ((total2 > total1)) || return 1
  (((busy2 - busy1) * 100 <= MAX_BUSY * (total2 - total1)))
}

# hypridle suspends 25 minutes after it marks the user idle; without it nothing suspends
suspend_coming() {
  pgrep -x -u "$IDLE_USER" hypridle >/dev/null &&
    test -e "/run/user/$(id -u "$IDLE_USER")/$IDLE_FILE"
}

# Removes the containers running in this worker's slot. Only call it while no runner runs
# here: then any container is left over from a runner that crashed mid-job without removing
# it, and it would hold the slot's cores and memory, and keep the worker from taking jobs,
# until removed. A crash can't be told apart by exit status, since a Go panic exits with 2
# like finding no job.
remove_leftovers() {
  local scope id
  for scope in "$SLICE_DIR"/libpod-*.scope; do
    # skips conmon's scopes, and the pattern itself when nothing matches
    [[ $(basename "$scope") =~ ^libpod-([0-9a-f]{64})\.scope$ ]] || continue
    id=${BASH_REMATCH[1]}
    echo "Removing container $id, left running in this slot by a previous job" >&2
    podman rm --force --volumes "$id" >/dev/null ||
      echo "Failed to remove container $id" >&2
  done
}

# Spread the workers out so they don't all ask Forgejo at the same moment
sleep $(((SLOT - 1) * INTERVAL / WORKERS))

read -ra runner_configs <<<"$CONFIGS"
while true; do
  remove_leftovers

  if suspend_coming || ! cores_idle; then
    sleep "$INTERVAL"
    continue
  fi

  ran=false
  for config in "${runner_configs[@]}"; do
    status=0
    # Asking for a job when none is waiting is the common case, so drop its error message
    forgejo-runner one-job --config "$config" \
      2> >(grep --line-buffered -vx "Error: no task received" >&2) || status=$?
    case $status in
    0)
      echo "Finished a job from $config"
      ran=true
      ;;
    2) ;; # no job waiting in this scope
    *)
      echo "forgejo-runner one-job with $config exited with $status" >&2
      ;;
    esac
  done

  # Check again right away after a job, since more are likely queued
  $ran || sleep "$INTERVAL"
done
