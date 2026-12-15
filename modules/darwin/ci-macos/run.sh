# shellcheck shell=bash
# Runs the job's macOS VM with the interface worker.sh expects of microvm.nix's runners: from
# the worker's state directory (the working directory), with the job in input.img, and the
# guest's report written to status.img once the VM is gone.
#
# The VM is a fresh clone of the image, deleted afterwards. It shares two folders with the
# guest: input/, read-only, with the job script (./job.sh), input.img's registration and
# handle, the runner's config and the paths of the tools, and status/, which the guest reports
# in. TART, IMAGE, VCPUS, MEMORY_MIB, CONFIG, PATHS, JOB and START_TIMEOUT (seconds) are set by
# the Nix wrapper, and SLOT by the worker's agent.

# writeShellApplication sets errexit, but command substitutions drop it without this.
shopt -s inherit_errexit

name=ci-job-$SLOT

remove_vm() {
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
: >status.img

"$TART" clone "$IMAGE" "$name"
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
  if ! $started; then
    if [[ -s status/status ]]; then
      started=true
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
"$TART" delete "$name" >/dev/null 2>&1 || true
rm -rf input status
