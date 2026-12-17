# shellcheck shell=bash
# Runs a command pinned to free, dedicated benchmark cores.
#
# CI workers share the cores through --ci, and never at the same time as a benchmark:
# - A benchmark holds a shared lock on demand.lock from the moment it starts waiting until
#   it exits. CI only reserves cores while nobody holds it, so CI starts no new jobs once a
#   benchmark is waiting.
# - A benchmark only starts once no core is held by CI, so it waits for running CI jobs.
#
# Waiting benchmarks start in the order they arrived:
# - Each waiter numbers itself from a counter and creates an entry named after that number
#   in the queue directory, holding a lock on it until it starts or exits. An entry nobody
#   holds belongs to a waiter that died, and is removed.
# - Only the oldest waiter reserves cores, so a benchmark that needs many cores can't be
#   overtaken indefinitely by smaller ones.
# - Every user can write these files, so the order holds only while users don't tamper
#   with them (partition.nix explains this trust model).
set -euo pipefail

# physical cores reserved for benchmarks
cores=(@cores@)
# CPU number of a core's second SMT thread, relative to the core
smt_offset="@smtOffset@"
lock_dir="@lockDir@"
queue_dir="$lock_dir/queue"

# exit status when cores weren't reserved (--ci) or not in time (--timeout)
not_reserved=75

usage() {
  cat <<EOF
Usage: bench-run [-c N] [-t TIME] [--] COMMAND [ARGS...]
       bench-run --status

Runs COMMAND pinned to N dedicated physical cores (both SMT threads of each),
waiting until that many cores are free. Waiting benchmarks start in the order
they arrived. The cores stay reserved until COMMAND and every process that
inherited them exit.

CI jobs use the cores while no benchmark needs them. Once a benchmark is
waiting, CI starts no new jobs, and the benchmark starts when the running CI
jobs finish. CI stays paused until every benchmark has exited.

Options:
  -c, --cores N     number of physical cores to reserve (1-${#cores[@]}, default 1)
  -t, --timeout T   give up after T (e.g. 90, 30m, 2h) and exit ${not_reserved}
  -s, --status      show which cores are in use and which benchmarks are waiting
      --ci          for CI workers: reserve cores only while no benchmark is
                    waiting or running, without waiting; exit ${not_reserved} otherwise
      --idle        exit 0 if no benchmark is waiting or running, 1 otherwise
  -h, --help        show this help and the guide to this host
EOF
}

# The guide to this host, also shown at login (partition.nix)
guide() {
  cat <<'EOF'
@guide@
EOF
}

lock_file() {
  echo "$lock_dir/core$1.lock"
}

# Serializes reservation attempts, so concurrent attempts don't see each
# other's partial reservations as busy cores.
lock_allocation() {
  exec {allocation_fd}<>"$lock_dir/allocation.lock"
  flock "$allocation_fd"
}

unlock_allocation() {
  exec {allocation_fd}>&-
}

# Succeeds when no benchmark is waiting or running
benchmarks_idle() {
  local fd idle=false
  exec {fd}<>"$lock_dir/demand.lock"
  if flock -n -x "$fd"; then
    idle=true
  fi
  exec {fd}>&-
  $idle
}

# Like benchmarks_idle, but waits out CI workers' brief checks of demand.lock instead of
# mistaking them for a benchmark
idle() {
  local fd
  exec {fd}<>"$lock_dir/demand.lock"
  flock -x -w 1 "$fd"
}

# Describes a lock or queue entry's holder, from what it wrote and when
describe() {
  echo "$(<"$1") (since $(date -r "$1" +%H:%M))"
}

# Describes who holds a core
holder() {
  describe "$(lock_file "$1")"
}

# This process's queue entry while it waits, and the fd holding its lock
queue_entry=
queue_fd=

# Sets `queue` to the waiting benchmarks' entries, oldest first, and removes entries
# whose waiter has died. Call it with the allocation lock held, so that no entry is
# between being created and being locked.
list_queue() {
  local entry fd
  queue=()
  for entry in "$queue_dir"/*; do
    # Only bench-run's own entries, which are regular files: opening a FIFO would block
    # while holding the allocation lock, and removing a directory would fail
    if [[ ! -f $entry || -L $entry ]]; then
      continue
    fi
    # a waiter that is exiting removes its entry without the allocation lock
    if ! { exec {fd}<"$entry"; } 2>/dev/null; then
      continue
    fi
    if flock -n "$fd"; then
      rm -f "$entry" || true
    else
      queue+=("$entry")
    fi
    exec {fd}<&-
  done
}

# Adds this process to the end of the queue
join_queue() {
  local ticket entry fd error
  lock_allocation
  ticket=$(<"$lock_dir/ticket")
  # every user can write the file, and bash would evaluate anything else as an expression
  if [[ ! $ticket =~ ^[0-9]{1,18}$ ]]; then
    ticket=0
  fi
  # A ticket that was set back or replaced must not put this waiter ahead of live ones
  list_queue
  for entry in "${queue[@]}"; do
    if [[ ${entry##*/} =~ ^0*([0-9]{1,18})$ ]] && ((10#${BASH_REMATCH[1]} > 10#$ticket)); then
      ticket=${BASH_REMATCH[1]}
    fi
  done
  # Only use an entry this process created and locked, so it never truncates, waits on or
  # (from the EXIT trap) removes another waiter's entry.
  while true; do
    ticket=$((10#$ticket + 1))
    # zero-padded, so that the entries sort in arrival order
    entry=$(printf '%s/%020d' "$queue_dir" "$ticket")
    # noclobber still opens an existing FIFO or device, so skip every name that exists
    if [[ -e $entry || -L $entry ]]; then
      continue
    fi
    if ! error=$( (
      set -C
      echo "pid $$, $count core(s): $*" >"$entry"
    ) 2>&1); then
      if [[ -e $entry ]]; then
        continue
      fi
      echo "bench-run: can't join the queue: $error" >&2
      exit 1
    fi
    exec {fd}<"$entry"
    if flock -n "$fd"; then
      break
    fi
    exec {fd}<&-
  done
  echo "$ticket" >"$lock_dir/ticket"
  queue_entry=$entry
  queue_fd=$fd
  unlock_allocation
}

leave_queue() {
  if [[ -n $queue_entry ]]; then
    rm -f "$queue_entry"
    exec {queue_fd}<&-
    queue_entry=
  fi
}

status() {
  local core fd i
  lock_allocation
  for core in "${cores[@]}"; do
    exec {fd}<"$(lock_file "$core")"
    if flock -n "$fd"; then
      echo "core $core: free"
    else
      echo "core $core: $(holder "$core")"
    fi
    exec {fd}<&-
  done
  list_queue
  if ((${#queue[@]} == 0)); then
    echo "queue: empty"
  fi
  for i in "${!queue[@]}"; do
    echo "queue $((i + 1)): $(describe "${queue[i]}")"
  done
  if benchmarks_idle; then
    echo "CI: may use free cores"
  else
    echo "CI: paused, a benchmark is waiting or running"
  fi
  unlock_allocation
}

# Converts 90, 90s, 30m or 2h to seconds
parse_duration() {
  [[ $1 =~ ^([0-9]+)([smh]?)$ ]] || return 1
  local n=${BASH_REMATCH[1]}
  case ${BASH_REMATCH[2]} in
  m) n=$((n * 60)) ;;
  h) n=$((n * 3600)) ;;
  esac
  echo "$n"
}

count=1
timeout=
ci=false
while (($#)); do
  case $1 in
  -c | --cores)
    if (($# < 2)); then
      usage >&2
      exit 2
    fi
    count=$2
    shift 2
    ;;
  --cores=*)
    count=${1#*=}
    shift
    ;;
  -t | --timeout)
    if (($# < 2)); then
      usage >&2
      exit 2
    fi
    timeout=$2
    shift 2
    ;;
  --timeout=*)
    timeout=${1#*=}
    shift
    ;;
  --ci)
    ci=true
    shift
    ;;
  -s | --status)
    status
    exit 0
    ;;
  --idle)
    idle || exit 1
    exit 0
    ;;
  -h | --help)
    usage
    echo
    guide
    exit 0
    ;;
  --)
    shift
    break
    ;;
  -*)
    echo "bench-run: unknown option: $1" >&2
    usage >&2
    exit 2
    ;;
  *)
    break
    ;;
  esac
done

if (($# == 0)); then
  usage >&2
  exit 2
fi

if [[ ! $count =~ ^[1-9][0-9]*$ ]] || ((count > ${#cores[@]})); then
  echo "bench-run: core count must be between 1 and ${#cores[@]}" >&2
  exit 2
fi

if [[ -n $timeout ]] && ! timeout=$(parse_duration "$timeout"); then
  echo "bench-run: timeout must look like 90, 90s, 30m or 2h" >&2
  exit 2
fi

held_cores=()
held_fds=()
# CI jobs holding cores, which a benchmark has to wait for
ci_jobs=()
# number of benchmarks that arrived earlier and are still waiting
ahead=0

# Locks `count` free cores. Releases everything on failure, so a waiting job
# never sits on a partial reservation.
acquire() {
  local core fd lock
  held_cores=()
  held_fds=()
  ci_jobs=()
  ahead=0
  lock_allocation

  if $ci && ! benchmarks_idle; then
    unlock_allocation
    return 1
  fi

  if ! $ci; then
    list_queue
    # if this entry went missing, every remaining waiter goes first
    while ((ahead < ${#queue[@]})) && [[ ${queue[ahead]} != "$queue_entry" ]]; do
      ahead=$((ahead + 1))
    done
    if ((ahead > 0)); then
      unlock_allocation
      return 1
    fi
  fi

  for core in "${cores[@]}"; do
    lock=$(lock_file "$core")
    exec {fd}<>"$lock"
    if flock -n "$fd"; then
      if ((${#held_cores[@]} < count)); then
        held_cores+=("$core")
        held_fds+=("$fd")
        continue
      fi
    elif [[ $(<"$lock") == "ci "* ]]; then
      ci_jobs+=("core $core: $(holder "$core")")
    fi
    exec {fd}>&-
  done

  if ((${#held_cores[@]} == count)) && { $ci || ((${#ci_jobs[@]} == 0)); }; then
    # Written before unlocking, so other attempts never see a stale holder
    for core in "${held_cores[@]}"; do
      # exec keeps this PID, so it ends up being COMMAND's
      if $ci; then
        echo "ci pid $$: $*" >"$(lock_file "$core")"
      else
        echo "pid $$: $*" >"$(lock_file "$core")"
      fi
    done
    # before unlocking, so the next waiter only becomes first once these cores are taken
    leave_queue
    unlock_allocation
    return 0
  fi

  for fd in "${held_fds[@]}"; do
    exec {fd}>&-
  done
  held_cores=()
  held_fds=()
  unlock_allocation
  return 1
}

if $ci; then
  acquire "$@" || exit "$not_reserved"
else
  # Held until COMMAND exits, which keeps CI from starting jobs while this waits and runs
  exec {demand_fd}<>"$lock_dir/demand.lock"
  flock -s "$demand_fd"

  trap leave_queue EXIT
  join_queue "$@"

  reason=
  until acquire "$@"; do
    if ((ahead)); then
      next="waiting for $ahead earlier benchmark(s) to start (bench-run --status lists them)"
    elif ((${#ci_jobs[@]})); then
      next="waiting for CI to finish (it starts no new jobs meanwhile):$(printf '\n  %s' "${ci_jobs[@]}")"
    else
      next="waiting for $count free core(s)..."
    fi
    if [[ $next != "$reason" ]]; then
      echo "bench-run: $next" >&2
      reason=$next
    fi
    if [[ -n $timeout ]] && ((SECONDS >= timeout)); then
      echo "bench-run: gave up after ${timeout}s" >&2
      exit "$not_reserved"
    fi
    sleep 1
  done
fi

cpus=()
for core in "${held_cores[@]}"; do
  cpus+=("$core" "$((core + smt_offset))")
done
cpu_list=$(
  IFS=,
  echo "${cpus[*]}"
)

if ! $ci; then
  echo "bench-run: core(s) ${held_cores[*]} (CPUs $cpu_list)" >&2
fi
export BENCH_RUN_CPUS=$cpu_list

# the lock fds are inherited, holding the reservation for COMMAND's lifetime
exec taskset --cpu-list "$cpu_list" "$@"
