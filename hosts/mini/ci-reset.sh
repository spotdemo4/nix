# shellcheck shell=bash
# Puts the macOS runner back in the state a new job should find it in. The runner's agent runs it,
# as the runner user in its desktop session, before each job.
# - Stops the processes jobs left running: those with the MARKER variable the agent gives each
#   job (which daemons keep after they leave the job's process tree), those running from the
#   Nix store or the runner's state, and the simulators and Safari.
# - Shuts down and erases the iOS simulators.
# - Deletes what jobs write to the home folder, besides macOS's own folders, and to /tmp, and
#   job folders the runner didn't get to delete.
# Exits non-zero only when job processes survive, so no job runs next to them; files it can't
# delete are only warned about.
# HOME, MARKER, STATE and WORK are set by the Nix wrapper.

# writeShellApplication sets errexit, but command substitutions drop it without this.
shopt -s inherit_errexit nullglob dotglob

user=$(/usr/bin/id -un)
agent=$PPID
snapshot=$(mktemp)
trap 'rm -f "$snapshot"' EXIT

# Sets pids to the user's processes that jobs started, other than this script and the agent.
# ps writes to a file and the loops read it in this shell: subshells would be Nix store
# processes of this user too, and still running while ps lists them.
find_job_pids() {
  local pid rest path
  local -A found=()
  # The environment follows the arguments, so the marker is a word of its own
  /bin/ps -wwE -U "$user" -o pid=,command= >"$snapshot"
  while read -r pid rest; do
    [[ " $rest " != *" $MARKER=1 "* ]] || found[$pid]=1
  done <"$snapshot"
  # comm is the executable's full path, which may have spaces, so it goes last
  /bin/ps -U "$user" -o pid=,comm= >"$snapshot"
  while read -r pid path; do
    case $path in
    # /var is a link to /private/var
    /nix/store/* | "$STATE"/* | /private"$STATE"/* | /Library/Developer/* | /Applications/Xcode*.app/* | */Safari.app/Contents/MacOS/Safari)
      found[$pid]=1
      ;;
    esac
  done <"$snapshot"
  unset "found[$$]" "found[$agent]"
  pids=("${!found[@]}")
}

stop_processes() {
  local attempt
  for attempt in 1 2 3; do
    find_job_pids
    ((${#pids[@]})) || return 0
    echo "Stopping ${#pids[@]} processes left by jobs (attempt $attempt)"
    kill -TERM "${pids[@]}" 2>/dev/null || true
    # kill succeeds while any of them is still running
    for _ in {1..10}; do
      kill -0 "${pids[@]}" 2>/dev/null || break
      sleep 1
    done
    kill -KILL "${pids[@]}" 2>/dev/null || true
    sleep 1
  done
  find_job_pids
  if ((${#pids[@]})); then
    echo "error: processes left by jobs are still running: ${pids[*]}" >&2
    return 1
  fi
}

# Deletes paths, including read-only folders like Go's module cache, warning about what's left
remove() {
  (($#)) || return 0
  chmod -R u+w "$@" 2>/dev/null || true
  rm -rf "$@" 2>/dev/null || echo "warning: could not delete all of: $*" >&2
}

# Job processes first, so they can't recreate what's deleted or boot simulators again
stop_processes

if /usr/bin/xcrun --find simctl &>/dev/null; then
  /usr/bin/xcrun simctl shutdown all || echo "warning: could not shut down the simulators" >&2
  /usr/bin/xcrun simctl erase all || echo "warning: could not erase the simulators" >&2
  /usr/bin/xcrun simctl delete unavailable || true
  # the simulator services stay up after the devices shut down
  stop_processes
fi

# The home folder, besides the folders macOS creates. Desktop, Documents and Downloads are left
# alone: touching them asks for permission in the session, where nobody would answer.
keep=" Library Desktop Documents Downloads Movies Music Pictures Public .Trash .CFUserTextEncoding "
paths=()
for path in "$HOME"/*; do
  [[ $keep == *" ${path##*/} "* ]] || paths+=("$path")
done
remove "${paths[@]}"

# Caches jobs fill, but not macOS's own, which its services keep open, except Xcode's
paths=()
for path in "$HOME"/Library/Caches/*; do
  case ${path##*/} in
  com.apple.dt.*) paths+=("$path") ;;
  com.apple.*) ;;
  *) paths+=("$path") ;;
  esac
done
remove "${paths[@]}" \
  "$HOME"/Library/Developer/Xcode/{DerivedData,Archives,Products} \
  "$HOME"/Library/org.swift.swiftpm

paths=()
while IFS= read -r path; do
  paths+=("$path")
done < <(find /private/tmp -mindepth 1 -maxdepth 1 -user "$user" 2>/dev/null)
remove "${paths[@]}"

# The runner deletes a job's folder (16 hex digits) when the job ends, unless it's stopped
# first. Actions (in folders of 2 hex digits) and tools (in tool_cache) are cached on purpose,
# but empty folders pile up next to them.
paths=()
for path in "$WORK"/*; do
  [[ ! ${path##*/} =~ ^[0-9a-f]{16}$ ]] || paths+=("$path")
done
remove "${paths[@]}"
find "$WORK" -mindepth 1 -maxdepth 1 -type d -empty -delete 2>/dev/null || true
