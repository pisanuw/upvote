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
# the move, other apps' objects and made-up rows. Then it runs the files as
# the Supabase admin workflow would (as-runner.mjs: one query, only the
# returned rows), in the release order, with the refusals, the pre-check's
# blind spots, the post-check's failures, the moves under steady traffic
# (live-check.mjs), a read-only file's connection left open (linger.mjs),
# and the app's database calls with the clients before and after. Any
# unexpected result stops it with exit 1.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
MOVE=$(dirname "$HERE")
ROOT=$(cd "$MOVE/../../../.." && pwd)
PGHOST=${PGHOST:-localhost}
PGPORT=${PGPORT:-54329}
DB=${SIM_DB:-upv_sim}
LIVE_ROUNDS=${LIVE_ROUNDS:-5}
case "$PGHOST" in
  localhost | 127.0.0.1) ;;
  *) echo "run.sh runs against a local Postgres only, not $PGHOST" >&2; exit 2 ;;
esac
export PGHOST PGPORT
URL="postgresql://postgres@$PGHOST:$PGPORT/$DB"
ADMIN=(psql -X -q -v ON_ERROR_STOP=1 -U supabase_admin)
APP=(psql -X -q -v ON_ERROR_STOP=1 -P pager=off -U postgres -d "$DB")
SIM="$ROOT/node_modules/.upv-sim"
mkdir -p "$SIM"
OUT="$SIM/out.txt"

step() { printf '\n=== %s ===\n' "$*"; }
# run <file>: as the admin workflow shows it.
run() { node "$HERE/as-runner.mjs" "$URL" "$MOVE/$1"; }
# expect <regex>... -- <command...>: the command succeeds and every regex
# matches a line of its output (one regex per row that must be there).
expect() {
  local patterns=() p
  while [ "$1" != "--" ]; do patterns+=("$1"); shift; done
  shift
  if ! "$@" > "$OUT" 2>&1; then cat "$OUT"; echo "UNEXPECTED: it failed"; exit 1; fi
  for p in "${patterns[@]}"; do
    if ! grep -Eq -- "$p" "$OUT"; then cat "$OUT"; echo "UNEXPECTED: no line matches /$p/"; exit 1; fi
    grep -E -- "$p" "$OUT" | head -1 | cut -c1-230
  done
}
# expect_fail <regex>... -- <command...>: the command fails, every regex
# matches a line of its output, and an error message fits in the
# workflow's 300 characters.
expect_fail() {
  local patterns=() p n
  while [ "$1" != "--" ]; do patterns+=("$1"); shift; done
  shift
  if "$@" > "$OUT" 2>&1; then cat "$OUT"; echo "UNEXPECTED: it worked"; exit 1; fi
  for p in "${patterns[@]}"; do
    if ! grep -Eq -- "$p" "$OUT"; then cat "$OUT"; echo "UNEXPECTED: failed, but no line matches /$p/"; exit 1; fi
    grep -E -- "$p" "$OUT" | head -1 | cut -c1-230
  done
  n=$(grep -Eo 'ERROR \(([0-9]+) characters\)' "$OUT" | grep -Eo '[0-9]+' | head -1 || true)
  if [ -n "$n" ] && [ "$n" -ge 300 ]; then cat "$OUT"; echo "UNEXPECTED: error of $n characters"; exit 1; fi
  echo "(failed, as it should)"
}
# The pre-check's verdict on this young local database: WARN for the short
# statistics window, and nothing else (the $ anchors it).
ONLY_WINDOW='verdict \| WARN \| go on only if the owner accepts: statistics cover 0 day\(s\) \(since [0-9T:Z-]+\); 7 wanted$'
counts() {
  "${APP[@]}" -At -c "select string_agg(n.nspname || '.' || c.relname || '=' ||
      (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', n.nspname, c.relname), false, true, '')))[1]::text, ' ' order by c.relname)
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where c.relkind = 'r' and (c.relname ~ '^[A-Z]' or n.nspname = 'wcv' or c.relname in ('profiles', 'quizzes', 'chess_kv'))
      and n.nspname in ('public', 'app_upvoteme', 'wcv')"
}
pgrst_read() { # pgrst_read <table>: the query PostgREST sends for GET /rest/v1/<table>
  printf 'WITH pgrst_source AS ( SELECT "public"."%s".* FROM "public"."%s" LIMIT 10 OFFSET 0 ) SELECT null::bigint AS total_result_set, pg_catalog.count(_postgrest_t) AS page_total, coalesce(json_agg(_postgrest_t), $$[]$$) AS body, nullif(current_setting($$response.headers$$, true), $$$$) AS response_headers, nullif(current_setting($$response.status$$, true), $$$$) AS response_status, $$$$ AS response_inserted FROM ( SELECT * FROM pgrst_source ) _postgrest_t' "$1" "$1"
}
fresh_stats() { # statistics reset, then the app's traffic, so only the next statements stand out
  "${ADMIN[@]}" -d "$DB" -c "select extensions.pg_stat_statements_reset()" > /dev/null
  app before > /dev/null
}
app() { # app <before|after>: the app's database calls with that client
  local dir=client
  [ "$1" = before ] && dir=client-before
  node "$HERE/app-check.mjs" "$ROOT/node_modules/.prisma/$dir" "$URL" | tr -d '\n' | sed 's/  */ /g' | cut -c1-200
  return "${PIPESTATUS[0]}"
}
# live <before|after> <file> <done-regex>: run the file under steady traffic
# from that client until its result matches (at most 4 tries; a try that
# gives up on a lock changes nothing). Any failed app call stops the test.
live() {
  local dir=client tries
  [ "$1" = before ] && dir=client-before
  for tries in 1 2 3 4; do
    node "$HERE/live-check.mjs" "$ROOT/node_modules/.prisma/$dir" "$URL" "$MOVE/$2" | tee "$OUT" | cut -c1-260
    grep -Eq -- "$3" "$OUT" && return 0
    grep -q '"sql":"error: [a-z]*\.sql: no lock on' "$OUT" || { echo "UNEXPECTED result"; exit 1; }
  done
  echo "UNEXPECTED: no success in 4 tries"; exit 1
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
  if not exists (select from pg_roles where rolname = 'other_app') then create role other_app nologin; end if;
end $$;
set client_min_messages = warning;
grant anon, authenticated, service_role to authenticator;
grant anon, authenticated, service_role to postgres with set true;
SQL
"${ADMIN[@]}" -d postgres -c "set client_min_messages = warning" -c "drop database if exists $DB" -c "create database $DB" -c "grant all on database $DB to postgres"
if ! "${ADMIN[@]}" -d "$DB" -f "$HERE/supabase-sim.sql" > "$SIM/setup.log" 2>&1; then cat "$SIM/setup.log"; exit 1; fi
"${ADMIN[@]}" -d "$DB" -Atc "select 'pg_stat_statements ' || extversion from pg_extension where extname = 'pg_stat_statements'"
# Fresh statistics: an earlier run on this cluster leaves its own behind.
"${ADMIN[@]}" -d "$DB" -c "select extensions.pg_stat_statements_reset()" > /dev/null

step "Before the move: prisma db push of the schema without app_upvoteme, as postgres"
sed '/@@schema(/d; /^  schemas  = /d; /^\/\/ /d' "$ROOT/prisma/schema.prisma" > "$SIM/before.prisma"
sed 's#^  engineType = "library"#&\n  output     = "../.prisma/client-before"#' "$SIM/before.prisma" > "$SIM/before-client.prisma"
(cd "$ROOT" && DATABASE_URL="$URL" npx prisma db push --schema "$SIM/before.prisma" 2>&1 | grep -i 'in sync\|error')
(cd "$ROOT" && DATABASE_URL= npx prisma generate --schema "$SIM/before-client.prisma" 2>&1 | grep Generated)
(cd "$ROOT" && DATABASE_URL= npx prisma generate 2>&1 | grep Generated)
"${APP[@]}" -f "$HERE/seed.sql"
counts

step "1. precheck.sql"
run precheck.sql
expect "$ONLY_WINDOW" 'same names elsewhere \| none$' 'schema app_upvoteme \| does not exist yet$' -- run precheck.sql

step "The app before the move: old client works, new client cannot (no app_upvoteme yet)"
app before
expect_fail 'app_upvoteme\.User` does not exist' -- app after

step "migrate.sql refuses, changing nothing, when ..."
echo "... a function elsewhere names a table:"
"${APP[@]}" -c "create function wcv.peek() returns bigint language sql as \$\$ select count(*) from public.\"Topic\" \$\$"
expect_fail 'STOP, nothing changed .*functions name them: wcv.peek' -- run migrate.sql
"${APP[@]}" -c "drop function wcv.peek()"
echo "... another app's table has a foreign key to User:"
"${APP[@]}" -c "create table wcv.links (user_id text references public.\"User\"(id))"
expect_fail 'STOP, nothing changed .*foreign keys cross the boundary' -- run migrate.sql
"${APP[@]}" -c "drop table wcv.links"
echo "... a column differs from prisma/schema.prisma:"
"${APP[@]}" -c "alter table public.\"Vote\" alter column value type bigint"
expect_fail 'STOP, nothing changed .*Vote: columns missing or of another type: value' -- run migrate.sql
"${APP[@]}" -c "alter table public.\"Vote\" alter column value type integer"
echo "... another role has a grant (the app might connect as it); the pre-check says STOP too:"
"${APP[@]}" -c "grant select on public.\"Topic\" to other_app"
expect_fail 'STOP, nothing changed .*other roles have grants \(other_app\)' -- run migrate.sql
expect 'verdict \| STOP \| .*other roles have grants \(other_app\)' -- run precheck.sql
"${APP[@]}" -c "revoke select on public.\"Topic\" from other_app"
echo "... a policy is on one of the eight; the pre-check says STOP too:"
"${APP[@]}" -c "create policy someone_elses on public.\"Topic\" for select to anon using (true)"
expect_fail 'STOP, nothing changed .*policies on Topic' -- run migrate.sql
expect 'verdict \| STOP \| .*policies on Topic' -- run precheck.sql
"${APP[@]}" -c "drop policy someone_elses on public.\"Topic\""
echo "... a trigger is on one of the eight; the pre-check says STOP too:"
"${APP[@]}" -c "create function wcv.noop() returns trigger language plpgsql as \$\$ begin return new; end \$\$" \
  -c "create trigger noop before insert on public.\"Vote\" for each row execute function wcv.noop()"
expect_fail 'STOP, nothing changed .*triggers on Vote.noop' -- run migrate.sql
expect 'verdict \| STOP \| .*triggers on the eight: Vote.noop' -- run precheck.sql
"${APP[@]}" -c "drop trigger noop on public.\"Vote\"" -c "drop function wcv.noop()"
echo "... the app holds a lock through all 10 tries (0.8 s each, 0.1 to 0.5 s apart):"
"${APP[@]}" -c "begin; lock table public.\"Vote\" in access share mode; select pg_sleep(16); commit;" > /dev/null &
LOCKER=$!
sleep 0.5
expect_fail 'migrate.sql: no lock on Vote within 800 ms, 10 tries .*nothing changed, run it again' -- run migrate.sql
wait "$LOCKER"
expect '^no app_upvoteme$' -- "${APP[@]}" -At -c "select coalesce((select nspname from pg_namespace where nspname = 'app_upvoteme'), 'no app_upvoteme')"
counts

step "precheck.sql reads the Data API evidence, and says STOP or WARN when it is missing or partial"
echo "... the statistics were just reset (no statement by the app since): STOP"
"${ADMIN[@]}" -d "$DB" -c "select extensions.pg_stat_statements_reset()" > /dev/null
expect 'statements on them by the owner \| postgres: 0 \(no evidence\)$' \
  'verdict \| STOP \| no statement on the eight by postgres recorded since' -- run precheck.sql
echo "... the app's traffic is back: WARN for the short window only"
app before > /dev/null
expect 'statements on them by the owner \| postgres: [1-9]' 'Data API statements \| 0$' 'Data API statements, what they did \| none$' \
  'Data API roles and row level security \| anon bypassrls false, authenticated bypassrls false; both held back by RLS: yes; RLS off on none$' \
  "$ONLY_WINDOW" -- run precheck.sql
echo "... a Data API role read another schema's table of the same name: not counted"
"${APP[@]}" -c "create table wcv.\"Session\" (id int)" -c "grant usage on schema wcv to anon" -c "grant select on wcv.\"Session\" to anon"
"${APP[@]}" -c "set role anon" -c "select count(*) from wcv.\"Session\"" > /dev/null
expect 'same names elsewhere \| wcv.Session \(r\)$' 'Data API statements \| 0$' "$ONLY_WINDOW" -- run precheck.sql
"${APP[@]}" -c "drop table wcv.\"Session\"" -c "revoke usage on schema wcv from anon"
echo "... a Data API role made a GraphQL call (which names no table): WARN"
"${ADMIN[@]}" -d "$DB" -c "create schema graphql" -c "create function graphql.resolve(q text) returns int language sql as 'select 1'" \
  -c "grant usage on schema graphql to anon" -c "grant execute on function graphql.resolve(text) to anon"
"${APP[@]}" -c "set role anon" -c "select graphql.resolve('{ topicCollection { edges { node { id } } } }')" > /dev/null
expect 'GraphQL statements by Data API roles \| 1 ' \
  'verdict \| WARN \| go on only if the owner accepts: statistics cover 0 day.* \| 1 GraphQL statement\(s\) by Data API roles' -- run precheck.sql
echo "... a Data API role read one of the eight and got a row (count(*) gives one even when it sees none): STOP"
"${APP[@]}" -c "set role anon" -c "select count(*) from public.\"Topic\"" > /dev/null
expect 'Data API statements \| 1$' \
  'Data API statements, what they did \| roles anon 1; reads 1, writes or locks 0; in PostgREST.s form 0; calls 1, rows 1 \(beyond PostgREST.s one a call: 1\); table or index pages read 0 \(track_planning off\); WAL records 0; per table: Topic 1; ' \
  'verdict \| STOP \| 1 Data API statement\(s\) used them \(1 row\(s\) returned\)$' -- run precheck.sql
echo "... postgres may not read other roles' statements (no pg_read_all_stats): STOP"
"${ADMIN[@]}" -d "$DB" -c "select extensions.pg_stat_statements_reset()" -c "drop schema graphql cascade" > /dev/null
app before > /dev/null
"${ADMIN[@]}" -d "$DB" -c "revoke pg_read_all_stats from postgres"
expect 'Data API statements \| could not read$' 'Data API statements, what they did \| could not read$' \
  "verdict \| STOP \| cannot read other roles' statements" -- run precheck.sql
"${ADMIN[@]}" -d "$DB" -c "grant pg_read_all_stats to postgres"
expect "$ONLY_WINDOW" -- run precheck.sql
echo "... anon and authenticated read two of the eight and got nothing (RLS on, no policy), once directly"
echo "    and once in PostgREST's form (one row a call, the JSON body): WARN, the owner decides"
"${APP[@]}" -c "set role anon" -c "select * from public.\"Topic\"" > /dev/null
"${APP[@]}" -c "set role authenticated" -c "$(pgrst_read Comment)" > /dev/null
expect 'Data API statements \| 2$' \
  'Data API statements, what they did \| roles anon 1, authenticated 1; reads 2, writes or locks 0; in PostgREST.s form 1; calls 2, rows 1 \(beyond PostgREST.s one a call: 0\); table or index pages read 0 \(track_planning off\); WAL records 0; per table: Comment 1, Topic 1; entries first recorded ' \
  'verdict \| WARN \| go on only if the owner accepts: statistics cover 0 day\(s\) \(since [0-9T:Z-]+\); 7 wanted \| 2 Data API read\(s\) by anon or authenticated that read no table or index page, returned no row beyond PostgREST.s one a call and wrote nothing: whoever sent them got no data, and after the move gets an error instead$' \
  -- run precheck.sql
echo "... then anon read rows of Topic while its RLS was off (it is on again now): STOP"
"${APP[@]}" -c "alter table public.\"Topic\" disable row level security" -c "set role anon" -c "select \"id\" from public.\"Topic\"" \
  -c "reset role" -c "alter table public.\"Topic\" enable row level security" > /dev/null
expect 'table \| Topic \| public, 2 row\(s\), owner postgres, RLS on, ' \
  'Data API statements, what they did \| roles anon 2, authenticated 1; reads 3, writes or locks 0; in PostgREST.s form 1; calls 3, rows 3 \(beyond PostgREST.s one a call: 2\); table or index pages read [1-9][0-9]* ' \
  'verdict \| STOP \| 3 Data API statement\(s\) used them \([1-9][0-9]* table or index page\(s\) read; 2 row\(s\) returned\)$' -- run precheck.sql
echo "... the same, in PostgREST's form (its one row a call hides the rows; the pages read do not): STOP"
fresh_stats
"${APP[@]}" -c "alter table public.\"Vote\" disable row level security" -c "set role anon" -c "$(pgrst_read Vote)" \
  -c "reset role" -c "alter table public.\"Vote\" enable row level security" > /dev/null
expect 'Data API statements, what they did \| roles anon 1; reads 1, writes or locks 0; in PostgREST.s form 1; calls 1, rows 1 \(beyond PostgREST.s one a call: 0\); table or index pages read [1-9]' \
  'verdict \| STOP \| 1 Data API statement\(s\) used them \([1-9][0-9]* table or index page\(s\) read\)$' -- run precheck.sql
echo "... anon updated one of the eight (RLS on: no row changed, no WAL): STOP, a write"
fresh_stats
"${APP[@]}" -c "set role anon" -c "update public.\"Vote\" set value = value" > /dev/null
expect 'Data API statements, what they did \| roles anon 1; reads 0, writes or locks 1; .*; WAL records 0; per table: Vote 1; ' \
  'verdict \| STOP \| 1 Data API statement\(s\) used them \(1 with a write or lock keyword(; [1-9][0-9]* table or index page\(s\) read)?\)$' -- run precheck.sql
echo "... service_role read one of the eight and got no row: STOP (row level security does not hold it back)"
fresh_stats
"${APP[@]}" -c "set role service_role" -c "select * from public.\"Topic\" where false" > /dev/null
expect 'Data API statements, what they did \| roles service_role 1; reads 1, writes or locks 0; in PostgREST.s form 0; calls 1, rows 0 \(beyond PostgREST.s one a call: 0\); table or index pages read 0 ' \
  'verdict \| STOP \| 1 Data API statement\(s\) used them \(1 by service_role or authenticator, which row level security does not hold back\)$' -- run precheck.sql
echo "... RLS is off on one of the eight now, and anon read it and got no row: STOP"
fresh_stats
"${APP[@]}" -c "alter table public.\"Session\" disable row level security" -c "set role anon" -c "select * from public.\"Session\" where false" > /dev/null
expect 'table \| Session \| public, 2 row\(s\), owner postgres, RLS OFF, ' 'Data API roles and row level security \| .*; RLS off on Session$' \
  'verdict \| STOP \| 1 Data API statement\(s\) used them \(RLS off on Session\)$' -- run precheck.sql
"${APP[@]}" -c "alter table public.\"Session\" enable row level security"
fresh_stats
expect "$ONLY_WINDOW" -- run precheck.sql
echo "(Evicted entries, pg_stat_statements.max: needs a cluster started with a small max; tested by hand, see the report.)"

step "migrate.sql and rollback.sql under steady traffic from the live (old) version, $LIVE_ROUNDS times each"
for i in $(seq 1 "$LIVE_ROUNDS"); do
  live before migrate.sql '"sql":"ok: result \| moved 8 table'
  live before rollback.sql '"sql":"ok: result \| moved 8 table\(s\) back'
done
counts

step "2. migrate.sql, while a pre-check's connection stays open (it ends itself after 5 s idle)"
node "$HERE/linger.mjs" "$URL" "$MOVE/precheck.sql" 8000 > "$SIM/linger.txt" &
LINGER=$!
sleep 1
expect 'result \| moved 8 table\(s\) now .*views created 8; grants revoked on 0; owner postgres; locks in [0-9]+ ms on try [0-9]+' \
  'Vote \| app_upvoteme, 6 row\(s\), RLS on, 0 polic\(ies\), grants \{postgres=arwdDxt/postgres\}, view in public: yes$' -- run migrate.sql
wait "$LINGER"
expect 'linger precheck.sql: ended by the server' -- cat "$SIM/linger.txt"
echo "... again, while the app has a write transaction open: no lock taken, done at once"
"${APP[@]}" -c "begin; lock table app_upvoteme.\"Vote\" in row exclusive mode; lock table app_upvoteme.\"Topic\" in row exclusive mode; select pg_sleep(3); commit;" > /dev/null &
LOCKER=$!
sleep 0.5
START=$(date +%s%N)
expect 'result \| moved 0 table\(s\) now; 8 already in app_upvoteme; views created 0; grants revoked on 0; owner postgres; no lock needed$' -- run migrate.sql
MS=$(( ($(date +%s%N) - START) / 1000000 ))
echo "took $MS ms"
[ "$MS" -lt 1500 ] || { echo "UNEXPECTED: the no-op run waited"; exit 1; }
wait "$LOCKER"

step "3. postcheck.sql (views still in public)"
run postcheck.sql
expect 'reads as anon and authenticated \| passed: 32 read\(s\)' 'views the move left in public \| 8 of 8' 'verdict \| PASS' -- run postcheck.sql
echo "... fails on a deliberate table grant to anon:"
"${APP[@]}" -c "grant select on app_upvoteme.\"Topic\" to anon"
expect 'Topic \| app_upvoteme, .*Data API access: anon,' 'verdict \| FAIL \| 1 table\(s\) with anon access$' -- run postcheck.sql
echo "... and, with usage on the schema too, the read as anon goes through:"
"${APP[@]}" -c "grant usage on schema app_upvoteme to anon"
expect_fail 'postcheck.sql FAIL: anon can read app_upvoteme."Topic"' -- run postcheck.sql
"${APP[@]}" -c "revoke usage on schema app_upvoteme from anon" -c "revoke select on app_upvoteme.\"Topic\" from anon"
echo "... fails, not 'refused', when postgres may not SET ROLE anon:"
"${ADMIN[@]}" -d "$DB" -c "grant anon to postgres with set false"
expect 'reads as anon and authenticated \| not run: postgres may not SET ROLE anon$' 'verdict \| FAIL \| access test not run' -- run postcheck.sql
"${ADMIN[@]}" -d "$DB" -c "grant anon to postgres with set true"
expect 'reads as anon and authenticated \| passed: 32 read\(s\)' 'verdict \| PASS' -- run postcheck.sql

step "Between migrate and deploy: the live (old) client works through the views; the new client works"
app before
app after

step "4. cleanup.sql under traffic from the new version"
live after cleanup.sql '"sql":"ok: result \| dropped 8 view'
expect 'reads as anon and authenticated \| passed: 16 read\(s\)' 'views the move left in public \| 0 of 8' 'verdict \| PASS' -- run postcheck.sql
echo "... the new client works, the old one no longer does"
app after
expect_fail 'public\.User` does not exist' -- app before
counts

step "Rollback after cleanup, without a gap: migrate.sql brings the views back, the old version works, then rollback.sql"
expect 'result \| moved 0 table\(s\) now; 8 already in app_upvoteme; views created 8; .*no lock needed$' -- run migrate.sql
app before
expect 'result \| moved 8 table\(s\) back to public .*; dropped 8 view\(s\); schema app_upvoteme dropped$' -- run rollback.sql
expect "$ONLY_WINDOW" 'Vote \| public, 6 row\(s\)' -- run precheck.sql
app before
counts

step "migrate.sql; rollback.sql while a post-check's connection stays open and the views are there; rollback.sql again (no-op)"
expect 'result \| moved 8 table\(s\) now' -- run migrate.sql
node "$HERE/linger.mjs" "$URL" "$MOVE/postcheck.sql" 8000 > "$SIM/linger.txt" &
LINGER=$!
sleep 1
expect 'result \| moved 8 table\(s\) back to public .*; dropped 8 view\(s\); schema app_upvoteme dropped$' -- run rollback.sql
wait "$LINGER"
expect 'linger postcheck.sql: ended by the server' -- cat "$SIM/linger.txt"
expect 'result \| moved 0 table\(s\) back to public; dropped 0 view\(s\); schema app_upvoteme absent$' -- run rollback.sql
expect "$ONLY_WINDOW" -- run precheck.sql

step "Final: migrate.sql; cleanup.sql while the new version holds a write lock on a table (cleanup locks views only)"
expect 'result \| moved 8 table\(s\) now' -- run migrate.sql
"${APP[@]}" -c "begin; lock table app_upvoteme.\"Comment\" in row exclusive mode; lock table app_upvoteme.\"Vote\" in row exclusive mode; select pg_sleep(3); commit;" > /dev/null &
LOCKER=$!
sleep 0.5
START=$(date +%s%N)
expect 'result \| dropped 8 view\(s\) in public .*; 8 of 8 tables in app_upvoteme$' -- run cleanup.sql
MS=$(( ($(date +%s%N) - START) / 1000000 ))
echo "took $MS ms"
[ "$MS" -lt 1500 ] || { echo "UNEXPECTED: cleanup waited for the tables"; exit 1; }
wait "$LOCKER"
expect 'table \| Account \| app_upvoteme, 2 row\(s\), RLS on, 0 polic\(ies\), Data API access: none, columns match, grants \{postgres=arwdDxt/postgres\}, in public: nothing$' \
  'table \| Vote \| app_upvoteme, 6 row\(s\), RLS on, 0 polic\(ies\), Data API access: none, columns match' \
  'verdict \| PASS' -- run postcheck.sql
app after
counts

step "prisma migrate diff from the moved database to prisma/schema.prisma (empty: they match)"
expect '^-- This is an empty migration\.$' -- bash -c "cd '$ROOT' && DATABASE_URL='$URL' npx prisma migrate diff --from-config-datasource --to-schema prisma/schema.prisma --script --exit-code 2>&1"
echo
echo "All checks passed."
