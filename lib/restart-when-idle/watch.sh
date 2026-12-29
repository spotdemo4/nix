# shellcheck shell=bash
# Restarts a service once it's idle, when a switch changed it but left it running.
#
# UNIT, STAMP (below), INTERVAL (seconds between checks), QUIET_CHECKS (how many checks in a row
# have to find it idle) and IDLE_CHECK (a command that succeeds while it's idle) are set by the
# Nix wrapper, along with SCOPE: --user for the user's service manager, or --system.
#
# The service's start hook (`watch --record`) writes the definition it started with to STAMP.
# A service without one started before it had the hook, so it counts as changed.

# Prints a hash of the unit's files. By their contents: the paths of drop-ins change whenever any
# other unit does.
definition() {
  local paths path files=()
  paths=$(systemctl "$SCOPE" show --property FragmentPath --property DropInPaths --value "$UNIT") ||
    return 1
  for path in $paths; do
    files+=("$path")
  done
  ((${#files[@]} > 0)) || return 1
  cat "${files[@]}" | sha256sum | cut -d ' ' -f 1
}

if [[ ${1:-} == --record ]]; then
  mkdir -p "${STAMP%/*}"
  # so that a failure below counts as changed, instead of leaving the last start's
  rm -f "$STAMP"
  current=$(definition)
  echo "$current" >"$STAMP"
  exit 0
fi

quiet=0
# the changed definition that was last announced, and that was last restarted for, so a service
# whose start hook fails isn't restarted over and over
announced=
restarted=
while sleep "$INTERVAL"; do
  # a stopped service starts with its new definition anyway
  if ! systemctl "$SCOPE" --quiet is-active "$UNIT" ||
    ! current=$(definition) ||
    [[ $current == "$restarted" || $current == "$(cat "$STAMP" 2>/dev/null || true)" ]]; then
    quiet=0
    continue
  fi

  if [[ $current != "$announced" ]]; then
    echo "$UNIT changed, so restarting it once it's idle"
    announced=$current
  fi
  if ! "$IDLE_CHECK"; then
    quiet=0
    continue
  fi
  quiet=$((quiet + 1))
  if ((quiet < QUIET_CHECKS)); then
    continue
  fi

  echo "$UNIT is idle, so restarting it"
  quiet=0
  restarted=$current
  systemctl "$SCOPE" restart "$UNIT" || echo "could not restart $UNIT" >&2
done
