#!/bin/bash
# Runs the one Forgejo job the host passed into this VM, and reports how it went. The image's
# job agent (./bootstrap.sh) runs it from the host's share, in the CI user's desktop session,
# where Safari and the simulators work.
#
# The host shares two folders, which macOS mounts under /Volumes/My Shared Files:
# - input, read-only: this script, the runner's one-job registration (runner.json), which the
#   runner's config (config.json) expects in ~/ci, the handle of the job to take, and the Nix
#   store paths of the runner and the tools jobs get on their PATH (paths), which the image
#   already has unless they changed.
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
