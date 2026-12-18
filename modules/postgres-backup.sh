#!/usr/bin/env bash
set -euo pipefail
umask 077

fail() { printf 'PostgreSQL backup: %s\n' "$*" >&2; exit 1; }

operation=$1 stage=$2 runtime=$3
marker=$runtime/postgres-stage-id
includes=$runtime/postgres-includes
root=${stage%/*}

check_stage_root() {
  [[ ! -L $root && -d $root && $(stat -c '%u:%a' -- "$root") == 0:700 ]] \
    || fail "expected a root-owned mode 0700 directory at $root"
}

case $operation in
  prepare)
    state=$4 database=$5 socket=$6 port=$7 pg_dump=$8
    [[ -d $state && ! -L $state ]] || fail "managed state is missing or not a real directory: $state"
    check_stage_root
    [[ ! -e $marker && ! -L $marker && ! -e $includes && ! -L $includes ]] \
      || fail "unexpected bookkeeping files in $runtime"
    mkdir -- "$stage" || fail "could not reserve $stage; if it already exists, inspect it with the backup stopped before removing it"
    # Record ownership of this particular directory, not just its pathname.
    if ! stat -c '%d:%i' -- "$stage" > "$marker"; then
      rmdir -- "$stage"
      fail "could not record staging directory identity at $marker"
    fi
    # The login user never opens a file in the root-only staging directory.
    # Clear inherited libpq settings and don't allow a password prompt.
    runuser -u postgres -- env -i "$pg_dump" --host="$socket" --port="$port" \
      --username=postgres --no-password --format=custom --lock-wait-timeout=60s \
      --dbname="$database" > "$stage/database.dump.partial" \
      || fail "pg_dump failed for $database"
    [[ -s $stage/database.dump.partial ]] || fail "pg_dump produced an empty archive for $database"
    mv -- "$stage/database.dump.partial" "$stage/database.dump"
    printf '%s\n' "$stage/database.dump" > "$includes"
    ;;
  cleanup)
    # A failed reservation never creates a marker. Do not remove stale files.
    [[ -e $marker ]] || exit 0
    check_stage_root
    [[ -d $stage && ! -L $stage && $(stat -c '%d:%i' -- "$stage") == "$(<"$marker")" ]] \
      || fail "staging directory has changed; refusing to remove $stage"
    rm -f -- "$stage/database.dump.partial" "$stage/database.dump"
    rmdir -- "$stage" || fail "unexpected contents at $stage; inspect with the backup stopped"
    rm -f -- "$includes" "$marker"
    ;;
  *) fail "unknown operation: $operation" ;;
esac
