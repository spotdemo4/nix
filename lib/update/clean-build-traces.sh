# shellcheck shell=bash
# Run by the update modules' GC after collecting garbage, as root, with sqlite3 on PATH.
#
# Collecting a content-addressed derivation's output leaves its build trace, and Nix then
# refuses to register a rebuild with a different output, which non-reproducible builds
# always have (https://github.com/NixOS/nix/issues/15649). Traces whose outputs are gone are
# no use, since Nix can still ask the substituters. The table only exists once a store has
# used ca-derivations.

db=/nix/var/nix/db/db.sqlite

# waits for the Nix daemon's writes rather than failing on the locked database
sqlite() {
  sqlite3 -cmd '.timeout 60000' "$db" "$@"
}

if [ -n "$(sqlite "select name from sqlite_master where type = 'table' and name = 'BuildTraceV3'")" ]; then
  sqlite "delete from BuildTraceV3 where outputPath not in (select path from ValidPaths);
    select changes() || ' stale build traces deleted';"
fi
