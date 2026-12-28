# shellcheck shell=bash
# Runs Forgejo CI jobs one at a time on this worker's cores, each in a fresh VM.
# URL, RUNNER_NAME, LABELS (registration form), REGISTRATION_TOKEN and API_TOKEN (secret
# files), STATE (the slot's state directory), DATA_DISK_MIB (the data disk's size), CLAIMS
# (directory shared by the workers), RUNNER (the VM's runner), TAP, HOST_ADDRESS,
# GUEST_ADDRESS, GATEWAY (all empty for a VM that gets its address from the hypervisor),
# JOB_TIMEOUT, START_TIMEOUT (seconds a VM gets to start its runner and take its job), CPUS (cpuset list, or
# empty), CHECK_IDLE (true to only start jobs while the host leaves the cores idle),
# IDLE_CPUS (cpuset list the check samples, or empty for CPUS), CI_CGROUP (cgroup directory
# whose CPU time the check doesn't count as the host's, or empty), MAX_BUSY (percent), SAMPLE
# (seconds), WAIT_WHILE (a command, or empty), LAUNCHER (a command prefix for the VM, or
# empty), PREPARE (a command that has to succeed before each VM starts, or empty),
# HOST_MIN_FREE_MIB (free space to leave on the disk under STATE, or empty to not check it),
# AVAILABLE_LABELS (a command that prints the names of the labels whose jobs can run right now,
# one a line, or empty when that's always all of LABELS),
# HOLD_DIRECTORY (where the host's update holds off new jobs, or empty without one), PS (the
# ps the update records its start time with),
# INTERVAL and WORKERS are set by the Nix wrapper, and SLOT by the service.
#
# It runs on Linux hosts (modules/nixos/ci-microvm) and macOS hosts (modules/darwin/ci-vz),
# so the Linux-only parts (/proc/stat, the tap device) only run where they're configured.

# writeShellApplication sets errexit, but command substitutions drop it without this.
shopt -s inherit_errexit

# expand the cpuset list the idle check samples, like 8-9,24-25, into /proc/stat names
cores=()
IFS=, read -ra ranges <<<"${IDLE_CPUS:-$CPUS}"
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

# prints the microseconds of CPU time that CI_CGROUP has used, or 0 without one
ci_usage() {
  if [[ -n $CI_CGROUP ]]; then
    sed -n 's/^usage_usec //p' "$CI_CGROUP/cpu.stat"
  else
    echo 0
  fi
}

# Succeeds when the host used at most MAX_BUSY percent of the sampled cores while
# sampling. When they're only this worker's, nothing of ours runs on them between jobs, so
# all of that use is the host's. When the workers share them, their VMs' use is CI_CGROUP's,
# which isn't counted.
cores_idle() {
  $CHECK_IDLE || return 0
  local busy1 total1 busy2 total2 ci1 ci2 host
  read -r busy1 total1 < <(jiffies)
  ci1=$(ci_usage)
  sleep "$SAMPLE"
  read -r busy2 total2 < <(jiffies)
  ci2=$(ci_usage)
  ((total2 > total1)) || return 1
  # /proc/stat counts in USER_HZ, which is 100 a second on Linux: 10000 microseconds each
  host=$((busy2 - busy1 - (ci2 - ci1) / 10000))
  ((host * 100 <= MAX_BUSY * (total2 - total1)))
}

# Succeeds while the host's update holds off new jobs, since its switch could restart this
# worker and cancel the job: while a file in HOLD_DIRECTORY names a running process (the
# update's) by its PID, and holds that process's start time as PS gives it, so a process that
# took the PID of an update that was killed before it could remove its file doesn't count.
updating() {
  [[ -n $HOLD_DIRECTORY ]] || return 1
  local file started
  for file in "$HOLD_DIRECTORY"/*; do
    [[ -f $file ]] || continue
    # in UTC and the C locale, like the update writes it
    started=$(LC_ALL=C TZ=UTC "$PS" -o lstart= -p "${file##*/}" 2>/dev/null) || continue
    if [[ -n $started && $started == "$(<"$file")" ]]; then
      return 0
    fi
  done
  return 1
}

# succeeds while the host asks for no new jobs, such as during an update or before a suspend
held() {
  updating && return 0
  [[ -n $WAIT_WHILE ]] && "$WAIT_WHILE"
}

# Prints the header that authenticates a request to Forgejo's API
auth_header() {
  printf 'Authorization: token %s\n' "$(sed -n 's/^TOKEN=//p' "$API_TOKEN")"
}

# Prints the waiting jobs that this runner can take, as a JSON array. Fails when Forgejo
# couldn't be asked.
waiting_jobs() {
  curl -fsS --max-time 30 -H @<(auth_header) \
    "${URL}api/v1/admin/actions/runners/jobs?labels=$(
      IFS=,
      echo "${label_names[*]}"
    )" |
    jq -c '
      # Forgejo answers null rather than [] when no job is waiting
      (. // [])
      | map(select(
        .status == "waiting"
        and (.runs_on | length > 0)
        and all(.runs_on[]; IN($ARGS.positional[]))
      ))
    ' --args "${label_names[@]}"
}

# Succeeds while the job with the given handle is still waiting for a runner. Fails with 1
# once it isn't, and with 2 when Forgejo couldn't be asked.
job_waiting() {
  local jobs
  jobs=$(waiting_jobs) || return 2
  jq -e --arg handle "$1" 'any(.[]; .handle == $handle)' <<<"$jobs" >/dev/null || return 1
}

# Prints the handle and first label of the oldest waiting job that this runner can take right
# now and that no other worker has claimed, and claims it. Fails when there's none.
claim_job() {
  local jobs handle label available=("${label_names[@]}")
  if [[ -n $AVAILABLE_LABELS ]]; then
    mapfile -t available < <("$AVAILABLE_LABELS")
    ((${#available[@]} > 0)) || return 1
  fi
  jobs=$(waiting_jobs | jq -r '
    map(select(all(.runs_on[]; IN($ARGS.positional[]))))
    | sort_by(.id) | .[] | "\(.handle) \(.runs_on[0])"
  ' --args "${available[@]}") || return 1
  while read -r handle label; do
    # mkdir is atomic, so only one worker gets each job
    if [[ -n $handle ]] && mkdir "$CLAIMS/$handle" 2>/dev/null; then
      echo "$handle $label"
      return 0
    fi
  done <<<"$jobs"
  return 1
}

# Succeeds once Forgejo has deleted the runner of the slot's registration, which it does when
# the runner's job is over: right after the runner reported the end of a job that ran to its
# end, and right away for a cancelled one. The runner never learns of the cancel, since only
# Forgejo could tell it, and Forgejo turns it away from then on, so it runs the job to its end.
runner_deleted() {
  local id code
  id=$(jq -r '.id // 0' "$STATE/runner.json" 2>/dev/null) || return 1
  ((id > 0)) || return 1
  code=$(
    curl -s --max-time 30 -o /dev/null -w '%{http_code}' -H @<(auth_header) \
      "${URL}api/v1/admin/actions/runners/$id"
  ) || return 1
  [[ $code == 404 ]]
}

# Prints the status Forgejo gives the runner of the slot's registration: offline until the
# runner first asks Forgejo for anything, idle or active while it keeps asking, as a runner
# does all through its job, and offline again a minute after it stops. Fails when Forgejo
# couldn't be asked, or has deleted the runner.
runner_status() {
  local id
  id=$(jq -r '.id // 0' "$STATE/runner.json" 2>/dev/null) || return 1
  ((id > 0)) || return 1
  curl -fsS --max-time 30 -H @<(auth_header) "${URL}api/v1/admin/actions/runners/$id" |
    jq -er .status
}

# Prints the line the guest last reported on the status disk: nothing before its runner has
# started, then `started`, then `exit N`
guest_status() {
  head -n 1 "$STATE/status.img" | tr -d '\0' | sed 's/ *$//'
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
# Seconds a guest gets to power off after its shutdown command, which a frozen guest never
# does, before its VM is stopped from the host
shutdown_grace=60

# Asks the guest to power off with the runner's shutdown command, and stops the VM from the
# host when that didn't work in time. $vm is the timeout running the VM (a launcher execs into
# it), which passes SIGTERM on to the VM, and SIGKILLs it if it's still there 60 seconds later.
# QEMU exits on SIGTERM without the guest's help. A runner without a shutdown command (the
# macOS hosts') only gets SIGTERM, and forces its guest off itself.
shutdown_vm() {
  if [[ -x $RUNNER/bin/microvm-shutdown ]]; then
    if (cd "$STATE" && timeout "$shutdown_grace" "$RUNNER/bin/microvm-shutdown"); then
      return
    fi
    echo "The VM didn't power off within $shutdown_grace seconds, so stopping it" >&2
  fi
  kill "$vm" 2>/dev/null || true
}

# Stopping the unit only signals this script (KillMode=mixed), which shuts the VM down so
# the guest's runner can cancel its job; systemd kills what's left after TimeoutStopSec.
stop() {
  stopping=true
  if [[ -n $vm ]]; then
    echo "Shutting down the VM, which cancels its job" >&2
    shutdown_vm
  fi
}

# succeeds when the host is ready for a VM, such as with its firewall rules in place
prepare() {
  [[ -z $PREPARE ]] || "$PREPARE"
}
trap stop TERM INT

# Prints the MiB that the sparse data disk at the given path can still take up on the
# host's disk: its size, which is the given MiB for a disk that's missing or smaller (the VM
# grows it to that) and its own for a bigger one (a disk is never shrunk), less what its
# guest has already written
room_mib() {
  local path=$1 size=$2 apparent=0 blocks=0 block=0 room
  if [[ -e $path ]]; then
    read -r apparent blocks block < <(stat -c '%s %b %B' "$path")
  fi
  apparent=$((apparent / 1048576))
  ((apparent > size)) && size=$apparent
  room=$((size - blocks * block / 1048576))
  echo $((room > 0 ? room : 0))
}

# Data disks are sparse, so together the slots' disks may be bigger than the free space on
# the host's disk, and jobs that fill them at once fill the host's. QEMU then pauses each VM
# whose writes fail, so their jobs freeze without a word until Forgejo gives up on them, and
# the host's own services fail too. So a worker only starts a VM when the host's disk has
# room for every running VM's data disk to grow to its full size, this slot's included, and
# HOST_MIN_FREE_MIB on top. Each running VM's worker keeps a reservation in CLAIMS with its
# disk's size and path, and the workers take turns under a lock to check and reserve, so two
# can't both take the same room. A reservation only counts what its disk hasn't taken up yet,
# which the free space no longer has. Fails, reserving nothing, when there isn't room.
reservation=$CLAIMS/disk-$SLOT

# Drops a data disk the VM can't use, which only holds caches, so the VM gets a new one:
# - one made before DATA_DISK_MIB went down, which can take up more of the host's disk
# - one without the btrfs filesystem the guest mounts, such as the ext4 ones of older versions
drop_unusable_disk() {
  local apparent magic reason
  apparent=$(stat -c %s "$STATE/data.img" 2>/dev/null) || return 0
  # btrfs's superblock is 64 KiB in, with its magic another 64 bytes in
  magic=$(dd if="$STATE/data.img" bs=1 skip=65600 count=8 status=none | tr -d '\0')
  if ((apparent > DATA_DISK_MIB * 1048576)); then
    reason="is bigger than its $DATA_DISK_MIB MiB"
  elif [[ $magic != _BHRfS_M ]]; then
    reason="isn't btrfs"
  else
    return 0
  fi
  echo "Replacing the data disk, which $reason, with a new one" >&2
  # the disk check counts a disk it couldn't drop at its own size, so the job can go on
  rm -f "$STATE/data.img" || echo "Couldn't remove the data disk, so keeping it" >&2
}

reserve_disk() {
  [[ -n $HOST_MIN_FREE_MIB ]] || return 0
  (
    flock 9
    local need free file size image
    need=$(room_mib "$STATE/data.img" "$DATA_DISK_MIB")
    for file in "$CLAIMS"/disk-*; do
      [[ -f $file && $file != "$reservation" ]] || continue
      read -r size image <"$file"
      need=$((need + $(room_mib "$image" "$size")))
    done
    free=$(df --output=avail -m "$STATE" | tail -n 1)
    ((free - need >= HOST_MIN_FREE_MIB)) || exit 1
    echo "$DATA_DISK_MIB $STATE/data.img" >"$reservation"
  ) 9>"$CLAIMS/disk.lock"
}

release_disk() {
  [[ -n $HOST_MIN_FREE_MIB ]] || return 0
  (
    flock 9
    rm -f "$reservation"
  ) 9>"$CLAIMS/disk.lock"
}

# A worker that restarts has no VM left, since stopping its unit stops its VM
release_disk
# whether the last job this worker claimed found no room, so it only says so once in a row
no_room=false

# Runs the job with the given handle and label in a VM, and sets vm_status to the line the guest
# reported, to "busy" when the launcher couldn't start it, or to "over" when its job ended
# before the VM did, such as by being cancelled. Not in a command substitution, whose
# subshell the trap above couldn't reach.
run_vm() {
  local handle=$1 label=$2 input launcher status=0 sleeper finished deleted_at='' shut_down=false
  # Whether the job has stopped waiting since the VM started: its runner took it, or it was
  # cancelled or taken by another runner, which the runner finds out itself
  local left_waiting=false waiting started_at left_at
  # Whether Forgejo has seen the VM's runner, the status it last gave it while it hadn't,
  # and the seconds after the job stopped waiting by which a runner that took it would have
  # been seen
  local runner_seen=false runner_state offline_grace=90
  # Seconds a VM whose job is over gets to end on its own, as it does after a job that ran
  # to its end, before it's shut down
  local grace=30
  input=$(mktemp -d)
  cp "$STATE/runner.json" "$input/runner.json"
  echo "$handle" >"$input/handle"
  echo "$label" >"$input/label"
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
  # went up grows here, and the guest grows its filesystem to match. One made before its
  # size went down was dropped before the job (drop_unusable_disk).
  truncate --no-create -s ">${DATA_DISK_MIB}M" "$STATE/data.img"

  setup_tap
  read -ra launcher <<<"$LAUNCHER"
  (cd "$STATE" && exec "${launcher[@]}" timeout --kill-after=60 "$JOB_TIMEOUT" "$RUNNER/bin/microvm-run") &
  vm=$!
  started_at=$SECONDS
  # Wakes up every INTERVAL seconds to check whether the job is over, and early when a
  # signal runs the trap, until the VM is really gone
  while :; do
    sleep "$INTERVAL" &
    sleeper=$!
    # which wait unsets when a signal interrupts it
    finished=
    if wait -n -p finished "$vm" "$sleeper"; then status=0; else status=$?; fi
    kill "$sleeper" 2>/dev/null || true
    [[ ${finished-} == "$vm" ]] && break
    if $stopping || $shut_down; then
      continue
    fi
    if [[ -z $deleted_at ]]; then
      # Look for the runner from the moment the guest starts it until Forgejo has seen it.
      # Forgejo keeps a runner online for a minute after each request, and the modules keep
      # INTERVAL to at most 30 seconds, which leaves the rest of the minute for this loop's
      # requests, so a runner that reached Forgejo at all, if only to take the job and then
      # stall, is seen. runner_state is empty when Forgejo couldn't be asked.
      runner_state=
      if ! $runner_seen && [[ -n $(guest_status) ]]; then
        runner_state=$(runner_status) || runner_state=
        if [[ -n $runner_state && $runner_state != offline ]]; then
          runner_seen=true
        fi
      fi
      if runner_deleted; then
        echo "Forgejo deleted the runner of job $handle, so the job is over"
        deleted_at=$SECONDS
      elif ((SECONDS - started_at >= START_TIMEOUT)) && [[ -z $(guest_status) ]]; then
        # A guest whose runner never starts, such as one that missed one of its devices, would
        # otherwise hold the worker until JOB_TIMEOUT. Its runner can't have taken the job,
        # whether or not the job is still waiting: another host's VM may have taken it. Its
        # registration stays unused.
        echo "The VM for job $handle didn't start its runner within $START_TIMEOUT seconds, so shutting it down" >&2
        shut_down=true
        shutdown_vm
      elif ! $left_waiting && ((SECONDS - started_at >= START_TIMEOUT)); then
        # A runner that started but doesn't take its job would otherwise hold the worker
        # until JOB_TIMEOUT
        waiting=0
        job_waiting "$handle" || waiting=$?
        if ((waiting == 0)); then
          echo "The VM didn't take job $handle within $START_TIMEOUT seconds, so shutting it down" >&2
          shut_down=true
          shutdown_vm
        elif ((waiting == 1)); then
          left_waiting=true
          left_at=$SECONDS
        fi
      elif $left_waiting && [[ $runner_state == offline ]] &&
        ((SECONDS - left_at >= offline_grace)); then
        # A runner that started but never reached Forgejo, such as one whose guest lost its
        # network or disks, can't have taken the job: another host's VM took it, or it was
        # cancelled. It would otherwise hold the worker until JOB_TIMEOUT. A runner Forgejo
        # has seen may run the job, and Forgejo deletes it if it stops reporting.
        echo "Job $handle went to another runner, and the VM's runner never reached Forgejo, so shutting the VM down" >&2
        shut_down=true
        shutdown_vm
      fi
    elif ((SECONDS - deleted_at >= grace)); then
      echo "Shutting down the VM, whose job is over" >&2
      shut_down=true
      shutdown_vm
    fi
  done
  vm=
  if ((status == 75)) && [[ -n $LAUNCHER ]]; then
    vm_status=busy
    return
  fi
  vm_status=$(guest_status)
  # Whatever the guest reported as it went down, its registration is used up
  if [[ -n $deleted_at && $vm_status != "exit 0" ]]; then
    vm_status=over
  fi
}

# Spread the workers out so they don't all ask Forgejo at the same moment
sleep $(((SLOT - 1) * INTERVAL / WORKERS))

failures=0
while ! $stopping; do
  if held || ! cores_idle || ! claimed=$(claim_job); then
    sleep "$INTERVAL" &
    wait $! || true
    continue
  fi
  read -r handle label <<<"$claimed"

  $stopping || drop_unusable_disk
  if ! $stopping && ! reserve_disk; then
    # another slot, or another host, may have room for the job
    if ! $no_room; then
      echo "The host's disk has no room for another VM's data disk to grow to its full size, so leaving jobs until it has" >&2
      no_room=true
    fi
    rmdir "$CLAIMS/$handle"
    sleep "$INTERVAL"
    continue
  fi
  no_room=false

  # An update may have started holding jobs off since the check before the claim: registering
  # can take a while, and the update only checks a minute after it starts holding that no job
  # is running. Checking right before the VM starts leaves it no window.
  if $stopping || ! prepare || ! register || updating; then
    release_disk
    rmdir "$CLAIMS/$handle"
    $stopping || sleep "$INTERVAL"
    continue
  fi

  echo "Starting a VM for job $handle"
  run_vm "$handle" "$label"
  release_disk
  rmdir "$CLAIMS/$handle"
  case $vm_status in
  "exit 0")
    echo "Finished job $handle"
    failures=0
    rm -f "$STATE/runner.json"
    ;;
  over)
    echo "Job $handle ended before its VM did, such as by being cancelled"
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
