#!/bin/sh
# Starts a throwaway local stand-in for a Supabase project, runs the given command against it,
# and removes it. Needs Postgres 15+ (initdb, pg_ctl, psql), PostgREST and Deno on the PATH.
#
#   development/supabase/tests/run.sh swift test --package-path development/ClipletKitTests --filter Live
#
# The command gets CLIPLET_TEST_URL and CLIPLET_TEST_KEY.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d /tmp/cliplet-sb.XXXXXX)
base=${CLIPLET_TEST_PORT:-55430}
export PGHOST="$work" PGPORT="$base" PGUSER=postgres
rest_pid= gw_pid=
cleanup() {
  [ -n "$gw_pid" ] && kill "$gw_pid" 2>/dev/null || true
  [ -n "$rest_pid" ] && kill "$rest_pid" 2>/dev/null || true
  pg_ctl -D "$work/data" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

initdb -D "$work/data" -U postgres -A trust --no-sync --locale=C -E UTF8 >/dev/null
pg_ctl -D "$work/data" -l "$work/pg.log" -w \
  -o "-k $work -p $base -c listen_addresses= -c fsync=off" start >/dev/null
psql -q -v ON_ERROR_STOP=1 -d postgres -f "$here/stubs.sql"
# Twice: the file says running it again is safe.
for _ in 1 2; do
  psql -q -v ON_ERROR_STOP=1 -d postgres --single-transaction \
    -f "$here/../../../clipletLinux/crates/sync/setup.sql" >/dev/null 2>"$work/setup.log" || { cat "$work/setup.log" >&2; exit 1; }
done

export JWT_SECRET=local-test-secret-that-is-long-enough
PGRST_DB_URI="postgresql://authenticator@/postgres?host=$work&port=$base" PGRST_DB_SCHEMAS=public \
  PGRST_DB_ANON_ROLE=anon PGRST_JWT_SECRET=$JWT_SECRET PGRST_DB_MAX_ROWS=1000 \
  PGRST_SERVER_HOST=127.0.0.1 PGRST_SERVER_PORT=$((base + 1)) postgrest >"$work/rest.log" 2>&1 &
rest_pid=$!
POSTGREST_URL="http://127.0.0.1:$((base + 1))" GATEWAY_PORT=$((base + 2)) \
  deno run -A --no-lock "$here/gateway.ts" >"$work/gateway.log" 2>&1 &
gw_pid=$!

export CLIPLET_TEST_URL="http://127.0.0.1:$((base + 2))" CLIPLET_TEST_KEY=sb_secret_test
i=0
until curl -fs -H "apikey: $CLIPLET_TEST_KEY" "$CLIPLET_TEST_URL/rest/v1/cliplet_devices?select=id" >/dev/null 2>&1; do
  i=$((i + 1))
  if [ $i -gt 150 ]; then echo "the local stack did not start:" >&2; cat "$work"/*.log >&2; exit 1; fi
  sleep 0.2
done
status=0
"$@" || status=$?
[ -s "$work/gateway.log" ] && grep -v 'gateway ready' "$work/gateway.log" >&2 || true
exit $status
