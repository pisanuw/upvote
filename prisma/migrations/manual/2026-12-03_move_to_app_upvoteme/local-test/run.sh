#!/usr/bin/env bash
# Local test of the schema move, on a throwaway local Postgres only.
#
# Needs a local cluster whose superuser is supabase_admin with trust
# authentication, e.g.:
#   initdb -D <dir> -U supabase_admin --auth=trust
#   pg_ctl -D <dir> -o "-p 54329 -c shared_preload_libraries=pg_stat_statements" start
# and `npm ci` in the repository. Then:
#   PGPORT=54329 prisma/migrations/manual/2026-12-03_move_to_app_upvoteme/local-test/run.sh
#
# It creates Supabase's roles, a scratch database (SIM_DB, default upv_sim),
# UpvoteMe's tables in public with `prisma db push` from the schema before
# the move, other apps' objects and made-up rows, then runs precheck,
# migrate, postcheck, cleanup and rollback in the release order, the
# refusals, and the app's database calls with the clients before and after.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
MOVE=$(dirname "$HERE")
ROOT=$(cd "$MOVE/../../../.." && pwd)
PGHOST=${PGHOST:-localhost}
PGPORT=${PGPORT:-54329}
DB=${SIM_DB:-upv_sim}
case "$PGHOST" in
  localhost | 127.0.0.1 | /*) ;;
  *) echo "run.sh runs against a local Postgres only, not $PGHOST" >&2; exit 2 ;;
esac
export PGHOST PGPORT
URL="postgresql://postgres@$PGHOST:$PGPORT/$DB"
ADMIN=(psql -X -q -v ON_ERROR_STOP=1 -U supabase_admin)
APP=(psql -X -v ON_ERROR_STOP=1 -P pager=off -U postgres -d "$DB")
SIM="$ROOT/node_modules/.upv-sim"

step() { printf '\n=== %s ===\n' "$*"; }
sql() { "${APP[@]}" -f "$MOVE/$1" 2>&1 | grep -v '^\(BEGIN\|SET\|DO\|COMMIT\)$'; }
counts() {
  "${APP[@]}" -At -c "select string_agg(n.nspname || '.' || c.relname || '=' ||
      (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', n.nspname, c.relname), false, true, '')))[1]::text, ' ' order by c.relname)
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where c.relkind = 'r' and (c.relname ~ '^[A-Z]' or n.nspname = 'wcv' or c.relname in ('profiles', 'quizzes', 'chess_kv'))
      and n.nspname in ('public', 'app_upvoteme', 'wcv')"
}
app() { # app <before|after>: the app's database calls with that client
  local dir=client
  [ "$1" = before ] && dir=client-before
  local out status=0
  out=$(node "$HERE/app-check.mjs" "$ROOT/node_modules/.prisma/$dir" "$URL" 2>&1) || status=$?
  printf '%s\n' "$out" | tr -d '\n' | sed 's/  */ /g'
  echo
  return "$status"
}
expect_fail() {
  if "$@" > "$SIM/out.txt" 2>&1; then cat "$SIM/out.txt"; echo "UNEXPECTED: it worked"; exit 1; fi
  grep -o 'ERROR: .*\|FAIL [^:]*\|The table `[^`]*` does not exist\|relation "[^"]*" does not exist' "$SIM/out.txt" | head -2 || true
  echo "(failed, as it should)"
}

step "Supabase-like roles and a fresh database $DB"
"${ADMIN[@]}" -d postgres <<'SQL'
do $$ begin
  if not exists (select from pg_roles where rolname = 'postgres') then
    create role postgres login createrole createdb replication bypassrls; end if;
  if not exists (select from pg_roles where rolname = 'anon') then create role anon nologin noinherit; end if;
  if not exists (select from pg_roles where rolname = 'authenticated') then create role authenticated nologin noinherit; end if;
  if not exists (select from pg_roles where rolname = 'service_role') then create role service_role nologin noinherit bypassrls; end if;
  if not exists (select from pg_roles where rolname = 'authenticator') then create role authenticator login noinherit; end if;
end $$;
grant anon, authenticated, service_role to authenticator;
grant anon, authenticated, service_role to postgres;
SQL
"${ADMIN[@]}" -d postgres -c "drop database if exists $DB" -c "create database $DB" -c "grant all on database $DB to postgres"
"${ADMIN[@]}" -d "$DB" -f "$HERE/supabase-sim.sql" 2>&1 | grep -v 'wal_level\|HINT' || true

step "Before the move: prisma db push of the schema without app_upvoteme, as postgres"
mkdir -p "$SIM"
sed '/@@schema(/d; /^  schemas  = /d; /^\/\/ /d' "$ROOT/prisma/schema.prisma" > "$SIM/before.prisma"
sed 's#^  engineType = "library"#&\n  output     = "../.prisma/client-before"#' "$SIM/before.prisma" > "$SIM/before-client.prisma"
(cd "$ROOT" && DATABASE_URL="$URL" npx prisma db push --schema "$SIM/before.prisma" 2>&1 | grep -i 'in sync\|error')
(cd "$ROOT" && DATABASE_URL= npx prisma generate --schema "$SIM/before-client.prisma" 2>&1 | grep Generated)
(cd "$ROOT" && DATABASE_URL= npx prisma generate 2>&1 | grep Generated)
"${APP[@]}" -q -f "$HERE/seed.sql"
counts

step "1. precheck.sql"
sql precheck.sql

step "The app before the move: old client works, new client cannot (no app_upvoteme yet)"
app before
expect_fail app after

step "migrate.sql refuses when a function elsewhere names a table"
"${APP[@]}" -q -c "create function wcv.peek() returns bigint language sql as \$\$ select count(*) from public.\"Topic\" \$\$"
expect_fail "${APP[@]}" -f "$MOVE/migrate.sql"
"${APP[@]}" -q -c "drop function wcv.peek()"

step "migrate.sql refuses when another app's table has a foreign key to User"
"${APP[@]}" -q -c "create table wcv.links (user_id text references public.\"User\"(id))"
expect_fail "${APP[@]}" -f "$MOVE/migrate.sql"
"${APP[@]}" -q -c "drop table wcv.links"

step "migrate.sql refuses when a column differs from prisma/schema.prisma"
"${APP[@]}" -q -c "alter table public.\"Vote\" alter column value type bigint"
expect_fail "${APP[@]}" -f "$MOVE/migrate.sql"
"${APP[@]}" -q -c "alter table public.\"Vote\" alter column value type integer"

step "migrate.sql refuses when another role has grants on a table (the app might connect as it)"
"${ADMIN[@]}" -d postgres -c "do \$\$ begin if not exists (select from pg_roles where rolname = 'other_app') then create role other_app nologin; end if; end \$\$"
"${APP[@]}" -q -c "grant select on public.\"Topic\" to other_app"
expect_fail "${APP[@]}" -f "$MOVE/migrate.sql"
"${APP[@]}" -At -f "$MOVE/precheck.sql" | grep -E '^(context\|grantees|verdict)'
"${APP[@]}" -q -c "revoke select on public.\"Topic\" from other_app"

step "migrate.sql gives up after 5 s when the live app holds a lock, and changes nothing"
"${APP[@]}" -q -c "begin; lock table public.\"Topic\" in access share mode; select pg_sleep(8); commit;" > /dev/null &
LOCKER=$!
sleep 1
expect_fail "${APP[@]}" -f "$MOVE/migrate.sql"
wait "$LOCKER"
counts

step "2. migrate.sql"
sql migrate.sql
step "migrate.sql again (no-op)"
sql migrate.sql | grep NOTICE

step "3. postcheck.sql (views still in public)"
sql postcheck.sql

step "Between migrate and deploy: the live (old) client works through the views; the new client works"
app before
app after

step "4. cleanup.sql (after the new version is live)"
sql cleanup.sql
step "postcheck.sql after cleanup"
sql postcheck.sql | grep -E 'verdict|views the move|reads as'
step "After cleanup: the new client works, the old one no longer does"
app after
expect_fail app before
counts

step "rollback.sql after cleanup"
sql rollback.sql
step "precheck.sql after rollback"
sql precheck.sql | grep -E '^ table|verdict'
step "The old client works again"
app before

step "migrate.sql, then rollback.sql while the views are still there"
sql migrate.sql | grep NOTICE
sql rollback.sql | grep -E 'NOTICE|rows\)'
sql rollback.sql | grep NOTICE
sql precheck.sql | grep verdict

step "Final: migrate.sql, cleanup.sql, postcheck.sql"
sql migrate.sql | grep NOTICE
sql cleanup.sql | grep NOTICE
sql postcheck.sql | grep -E '^ table|verdict'
app after
counts

step "prisma migrate diff from the moved database to prisma/schema.prisma (empty: they match)"
(cd "$ROOT" && DATABASE_URL="$URL" npx prisma migrate diff --from-config-datasource --to-schema prisma/schema.prisma --script --exit-code 2>&1 | grep -- '^--')
