# shellcheck shell=bash
# Runs Forgejo CI jobs one at a time on this worker's cores, each in a fresh VM.
# URL, RUNNER_NAME, LABELS (registration form), REGISTRATION_TOKEN and API_TOKEN (secret
# files), STATE (the slot's state directory), DATA_DISK_MIB (the data disk's size), CLAIMS
# (directory shared by the workers), RUNNER (the VM's runner), TAP, HOST_ADDRESS,
# GUEST_ADDRESS, GATEWAY (all empty for a VM that gets its address from the hypervisor),
# JOB_TIMEOUT, CPUS (cpuset list, or empty), CHECK_IDLE (true to only start jobs while the
# host leaves the cores idle), MAX_BUSY (percent), SAMPLE (seconds), WAIT_WHILE (a command,
# or empty), LAUNCHER (a command prefix for the VM, or empty), PREPARE (a command that has to
# succeed before each VM starts, or empty), INTERVAL and WORKERS are set by the Nix wrapper,
# and SLOT by the service.
#
# It runs on Linux hosts (modules/nixos/ci-microvm) and macOS hosts (modules/darwin/ci-vz),
# so the Linux-only parts (/proc/stat, the tap device) only run where they're configured.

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

# the label names jobs ask for in runs-on, without their images
IFS=, read -ra label_specs <<<"$LABELS"
label_names=()
for label in "${label_specs[@]}"; do
  label_names+=("${label%%:*}")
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

# succeeds when the host used at most MAX_BUSY percent of this worker's cores while
# sampling; between jobs nothing of ours runs on them, so all of that use is the host's
cores_idle() {
  $CHECK_IDLE || return 0
  local busy1 total1 busy2 total2
  read -r busy1 total1 < <(jiffies)
  sleep "$SAMPLE"
  read -r busy2 total2 < <(jiffies)
  ((total2 > total1)) || return 1
  (((busy2 - busy1) * 100 <= MAX_BUSY * (total2 - total1)))
}

# succeeds while the host asks for no new jobs, such as before a suspend
held() {
  [[ -n $WAIT_WHILE ]] && "$WAIT_WHILE"
}

# Prints the handle of the oldest waiting job that this runner can take and that no other
# worker has claimed, and claims it. Fails when there's none.
claim_job() {
  local handles handle
  handles=$(
    curl -fsS --max-time 30 \
      -H @<(printf 'Authorization: token %s\n' "$(sed -n 's/^TOKEN=//p' "$API_TOKEN")") \
      "${URL}api/v1/admin/actions/runners/jobs?labels=$(
        IFS=,
        echo "${label_names[*]}"
      )" |
      jq -r '
        # Forgejo answers null rather than [] when no job is waiting
        (. // [])
        | map(select(
          .status == "waiting"
          and (.runs_on | length > 0)
          and all(.runs_on[]; IN($ARGS.positional[]))
        ))
        | sort_by(.id)
        | .[].handle
      ' --args "${label_names[@]}"
  ) || return 1
  for handle in $handles; do
    # mkdir is atomic, so only one worker gets each job
    if mkdir "$CLAIMS/$handle" 2>/dev/null; then
      echo "$handle"
      return 0
    fi
  done
  return 1
}

# Registers a runner that Forgejo deletes after it has run one job, unless the last VM left
# one unused. A job can read its VM's registration, so each one only ever reaches one job.
register() {
  [[ -s $STATE/runner.json ]] && return
  local dir token
  dir=$(mktemp -d)
  token=$(sed -n 's/^TOKEN=//p' "$REGISTRATION_TOKEN")
  [[ -n $token ]] || {
    echo "error: $REGISTRATION_TOKEN has no TOKEN" >&2
    return 1
  }
  (
    cd "$dir" || exit
    forgejo-runner register --no-interactive --ephemeral \
      --instance "$URL" \
      --token "$token" \
      --name "$RUNNER_NAME" \
      --labels "$LABELS" >/dev/null
  )
  mv "$dir/.runner" "$STATE/runner.json"
  rm -rf "$dir"
}

# The tap device stays between VMs; QEMU attaches to it as root, before dropping privileges
setup_tap() {
  [[ -n $TAP ]] || return 0
  if [[ ! -e /sys/class/net/$TAP ]]; then
    ip tuntap add dev "$TAP" mode tap vnet_hdr
  fi
  ip address replace "$HOST_ADDRESS" dev "$TAP"
  ip link set "$TAP" up
}

vm=
stopping=false
# Stopping the unit only signals this script (KillMode=mixed), which shuts the VM down so
# the guest's runner can cancel its job; systemd kills what's left after TimeoutStopSec.
# A runner without a shutdown command shuts the VM down on SIGTERM, which timeout passes on.
stop() {
  stopping=true
  if [[ -n $vm ]]; then
    echo "Shutting down the VM, which cancels its job" >&2
    if [[ -x $RUNNER/bin/microvm-shutdown ]] && (cd "$STATE" && "$RUNNER/bin/microvm-shutdown"); then
      return
    fi
    kill "$vm" 2>/dev/null || true
  fi
}

# succeeds when the host is ready for a VM, such as with its firewall rules in place
prepare() {
  [[ -z $PREPARE ]] || "$PREPARE"
}
trap stop TERM INT

# Runs the job with the given handle in a VM, and sets vm_status to the line the guest
# reported, or to "busy" when the launcher couldn't start it. Not in a command
# substitution, whose subshell the trap above couldn't reach.
run_vm() {
  local handle=$1 input launcher status=0
  input=$(mktemp -d)
  cp "$STATE/runner.json" "$input/runner.json"
  echo "$handle" >"$input/handle"
  if [[ -n $GUEST_ADDRESS ]]; then
    echo "$GUEST_ADDRESS" >"$input/address"
    echo "$GATEWAY" >"$input/gateway"
  fi
  tar -cf "$STATE/input.img" -C "$input" .
  rm -rf "$input"
  # zeroed, so a guest that never reports leaves it empty
  rm -f "$STATE/status.img"
  truncate -s 4096 "$STATE/status.img"
  # microvm-run only creates the data disk when it's missing, so one made before its size
  # went up grows here, and the guest grows its filesystem to match. Never shrinks it.
  truncate --no-create -s ">${DATA_DISK_MIB}M" "$STATE/data.img"

  setup_tap
  read -ra launcher <<<"$LAUNCHER"
  (cd "$STATE" && exec "${launcher[@]}" timeout --kill-after=60 "$JOB_TIMEOUT" "$RUNNER/bin/microvm-run") &
  vm=$!
  # wait returns early when a signal runs the trap, so wait until the VM is really gone
  while kill -0 "$vm" 2>/dev/null; do
    if wait "$vm"; then status=0; else status=$?; fi
  done
  vm=
  if ((status == 75)) && [[ -n $LAUNCHER ]]; then
    vm_status=busy
    return
  fi
  vm_status=$(head -n 1 "$STATE/status.img" | tr -d '\0' | sed 's/ *$//')
}

# Spread the workers out so they don't all ask Forgejo at the same moment
sleep $(((SLOT - 1) * INTERVAL / WORKERS))

failures=0
while ! $stopping; do
  if held || ! cores_idle || ! handle=$(claim_job); then
    sleep "$INTERVAL" &
    wait $! || true
    continue
  fi

  if $stopping || ! prepare || ! register; then
    rmdir "$CLAIMS/$handle"
    $stopping || sleep "$INTERVAL"
    continue
  fi

  echo "Starting a VM for job $handle"
  run_vm "$handle"
  rmdir "$CLAIMS/$handle"
  case $vm_status in
  "exit 0")
    echo "Finished job $handle"
    failures=0
    rm -f "$STATE/runner.json"
    ;;
  busy)
    # the launcher couldn't start the VM, and the registration is still unused
    echo "Couldn't start a VM for job $handle right now, so leaving it"
    sleep "$INTERVAL"
    ;;
  "exit 2")
    # another runner took the job first, and the registration is still unused
    echo "Job $handle was gone before the VM asked for it"
    failures=0
    ;;
  "")
    # the guest failed before its runner started, so the registration is still unused
    echo "The VM for job $handle exited before its runner started" >&2
    failures=$((failures + 1))
    ;;
  *)
    echo "The VM for job $handle reported '$vm_status'" >&2
    failures=$((failures + 1))
    rm -f "$STATE/runner.json"
    ;;
  esac

  # Back off while VMs keep failing, instead of starting one for every waiting job
  if ((failures > 0)) && ! $stopping; then
    sleep $((INTERVAL * (failures < 30 ? failures : 30)))
  fi
done
