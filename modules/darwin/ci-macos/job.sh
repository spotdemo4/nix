#!/bin/bash
# Runs the one Forgejo job the host passed into this VM, and reports how it went. The image's
# job agent (./bootstrap.sh) runs it from the host's share, in the CI user's desktop session,
# where Safari and the simulators work.
#
# The host shares two folders, which macOS mounts under /Volumes/My Shared Files:
# - input, read-only: this script, the runner's one-job registration (runner.json), which the
#   runner's config (config.json) expects in ~/ci, the handle of the job to take, the Nix
#   store paths of the runner and the tools jobs get on their PATH (paths), which the image
#   already has unless they changed, and the SSH keys that may log in (authorized_keys), if
#   the host lets any.
# - status: the first line of its status file says `started` once the runner may have used
#   its registration, then `exit N` with the exit status of `forgejo-runner one-job`.
#
# The VM shuts itself down afterwards, which ends the host's `tart run`.

set -uo pipefail

shared="/Volumes/My Shared Files"
input=$shared/input
status=$shared/status/status

report() {
  printf '%s\n' "$1" >"$status.tmp" && mv "$status.tmp" "$status"
}

finish() {
  sudo -n /sbin/shutdown -h now
  exit 0
}

for _ in {1..60}; do
  [[ -s $input/handle && -d $shared/status ]] && break
  sleep 1
done
if [[ ! -s $input/handle ]]; then
  echo "error: the host passed no job" >&2
  finish
fi

# First, so a job that hangs while it's set up can be looked at too. The image's SSH server
# lets no one in otherwise: its build removed its key, and the CI user's password is random.
if [[ -s $input/authorized_keys ]]; then
  install -d -m 0700 "$HOME/.ssh"
  install -m 0600 "$input/authorized_keys" "$HOME/.ssh/authorized_keys"
fi

# The simulator runtimes' disk images aren't mounted at boot. The first simctl call mounts them
# under /Library/Developer/CoreSimulator/Volumes, and about a minute later cryptexd mounts them
# again under its own folder and the first mounts go. CoreSimulator shuts down any simulator
# booted from a runtime whose volume is going, which fails a job's tests if they're running
# then, so the runtimes are mounted now and the job waits for the move further down.
legacy_runtimes=/Library/Developer/CoreSimulator/Volumes/
/usr/bin/xcrun simctl runtime list >/dev/null 2>&1 || true

# Determinate Nix mounts its store volume, and starts its daemon, a little after login
nix=/nix/var/nix/profiles/default/bin
for _ in {1..120}; do
  "$nix/nix" store info >/dev/null 2>&1 && break
  sleep 1
done

# The runner and the tools jobs get, which the image has unless they changed since it was
# built. Jobs get them on their PATH from the runner's config.
paths=()
while IFS= read -r path; do
  [[ -n $path ]] && paths+=("$path")
done <"$input/paths"
if ! "$nix/nix-store" --realise "${paths[@]}" >/dev/null; then
  echo "error: could not fetch the runner and tools" >&2
  finish
fi

# The runtimes' move to cryptexd's folder, if it hasn't happened yet. A job that comes after a
# move that never finishes may still get a working simulator, so it isn't failed for it.
for _ in {1..180}; do
  /sbin/mount | grep -qF " on $legacy_runtimes" || break
  sleep 1
done
if /sbin/mount | grep -qF " on $legacy_runtimes"; then
  echo "warning: the simulator runtimes are still mounted under $legacy_runtimes" >&2
fi

mkdir -p "$HOME/ci"
cp "$input/runner.json" "$HOME/ci/runner.json"

# From here on, the runner may use its registration, so the host must not reuse it
report started
code=0
cd "$HOME" &&
  "${paths[0]}/bin/forgejo-runner" one-job --config "$input/config.json" --handle "$(<"$input/handle")" ||
  code=$?
report "exit $code"
finish
