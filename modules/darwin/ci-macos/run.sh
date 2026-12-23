# shellcheck shell=bash
# Runs the job's macOS VM with the interface worker.sh expects of microvm.nix's runners: from
# the worker's state directory (the working directory), with the job in input.img, and the
# guest's report copied to status.img, where the worker reads it while the VM runs too.
#
# The VM is a fresh clone of the image for the job's label, deleted afterwards. It shares two folders with the
# guest: input/, read-only, with the job script (./job.sh), input.img's registration and
# handle, the runner's config and the paths of the tools, and status/, which the guest reports
# in. TART, IMAGES (`label=image` pairs, separated by spaces), VCPUS, MEMORY_MIB, CONFIG, PATHS, JOB, START_TIMEOUT (seconds),
# AUTHORIZED_KEYS (the SSH keys ./job.sh lets in, or empty) and ADDRESS (where the VM's address
# goes for ci-macos-ssh-proxy, or empty) are set by the Nix wrapper, and SLOT by the worker's
# agent.

# writeShellApplication sets errexit, but command substitutions drop it without this.
shopt -s inherit_errexit

name=ci-job-$SLOT

remove_vm() {
  [[ -z $ADDRESS ]] || rm -f "$ADDRESS"
  "$TART" stop "$name" --timeout 60 >/dev/null 2>&1 || true
  "$TART" delete "$name" >/dev/null 2>&1 || true
}

# A VM that outlived its worker
remove_vm

rm -rf input status
mkdir input status
tar -xf input.img -C input
cp "$CONFIG" input/config.json
cp "$PATHS" input/paths
install -m 0755 "$JOB" input/job.sh
[[ -z $AUTHORIZED_KEYS ]] || cp "$AUTHORIZED_KEYS" input/authorized_keys
: >status.img

label=$(<input/label)
image=
for pair in $IMAGES; do
  [[ ${pair%%=*} != "$label" ]] || image=${pair#*=}
done
if [[ -z $image ]]; then
  echo "error: there's no image for the label $label" >&2
  exit 1
fi

"$TART" clone "$image" "$name"
"$TART" set "$name" --cpu "$VCPUS" --memory "$MEMORY_MIB"

"$TART" run --no-graphics --dir "input:$PWD/input:ro" --dir "status:$PWD/status" "$name" &
vm=$!

# The worker stops this with SIGTERM, which shuts the guest down: its runner cancels the job
stop() {
  "$TART" stop "$name" --timeout 90 >/dev/null 2>&1 || kill "$vm" 2>/dev/null || true
}
trap stop TERM INT

# A guest whose job never starts, such as one that couldn't mount the shares, would otherwise
# run until the job's timeout
started=false
deadline=$((SECONDS + START_TIMEOUT))
while kill -0 "$vm" 2>/dev/null; do
  # The guest gets its address from vmnet's DHCP server a little after it boots
  if [[ -n $ADDRESS && ! -s $ADDRESS ]] && address=$("$TART" ip "$name" 2>/dev/null) &&
    [[ -n $address ]]; then
    printf '%s\n' "$address" >"$ADDRESS.tmp" && mv "$ADDRESS.tmp" "$ADDRESS"
  fi
  if ! $started; then
    if [[ -s status/status ]]; then
      started=true
      # the worker shuts down a VM whose runner hasn't started within START_TIMEOUT
      head -n 1 status/status >status.img
    elif ((SECONDS > deadline)); then
      echo "The VM didn't start its job within $START_TIMEOUT seconds" >&2
      stop
    fi
  fi
  sleep 5 &
  wait $! || true
done
wait "$vm" || true

head -n 1 status/status >status.img 2>/dev/null || true
[[ -z $ADDRESS ]] || rm -f "$ADDRESS"
"$TART" delete "$name" >/dev/null 2>&1 || true
rm -rf input status
