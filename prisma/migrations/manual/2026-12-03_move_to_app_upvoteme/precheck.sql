-- UpvoteMe schema move, step 1: read-only pre-check (docs/schema-move.md).
--
-- Proves, before anything moves, that UpvoteMe's eight tables (Topic, Comment,
-- Vote, Attachment, User, Account, Session, VerificationToken) are in public,
-- have exactly the columns of prisma/schema.prisma, and that nothing else in
-- the shared project refers to them: no foreign key, view, policy, trigger or
-- function outside the eight, no policy or trigger on them, no cron job, and
-- no Data API traffic in pg_stat_statements (statements in this database
-- that name one of the eight in public, or with no schema). It says STOP
-- when it cannot see that traffic (no pg_read_all_stats, hidden statements,
-- or no statement by the app recorded since the statistics were reset), and
-- WARN when what it sees is partial: statistics younger than 7 days,
-- entries evicted since the reset, or GraphQL calls by the Data API roles
-- (GraphQL names no table). Data API statements are a STOP, except reads
-- by anon or authenticated that got nothing: they read no table or index
-- page, wrote nothing (no write keyword, no WAL) and returned no row beyond
-- PostgREST's one row a call, while row level security, with no policy,
-- holds both roles back. Those are a WARN for the owner to accept.
-- It also records the row counts that the post-check compares with.
--
-- Read-only: one transaction opened read only, never committed; if the
-- connection stays open, it ends itself after 5 s idle, so it never keeps
-- the tables' shared locks (which would make migrate.sql give up). The
-- output holds counts and catalogue facts only, never a row's content (the
-- Supabase admin workflow's log is public).
--
-- Run as postgres (Supabase admin workflow `sql`, or the dashboard's SQL
-- editor). The last row, "verdict", says GO, WARN (go on only if the owner
-- accepts the named limits) or STOP, with the reasons.

begin transaction read only;
set local statement_timeout = '60s';
set local idle_in_transaction_session_timeout = '5s';

with
expected(tbl, cols) as (values
  ('Topic',             'id:text:nn; title:text:nn; description:text:null; shortCode:text:nn; adminCode:text:nn; requiresAuthForVoting:boolean:nn; adminOwnerUserId:text:null; isLocked:boolean:nn; lastActivityAt:timestamp without time zone:nn; createdAt:timestamp without time zone:nn; updatedAt:timestamp without time zone:nn'),
  ('Comment',           'id:text:nn; topicId:text:nn; parentId:text:null; authorName:text:nn; body:text:nn; createdAt:timestamp without time zone:nn; updatedAt:timestamp without time zone:nn'),
  ('Vote',              'id:text:nn; commentId:text:nn; voterKey:text:nn; voterUserId:text:null; value:integer:nn; createdAt:timestamp without time zone:nn; updatedAt:timestamp without time zone:nn'),
  ('Attachment',        'id:text:nn; commentId:text:nn; fileName:text:nn; mimeType:text:nn; sizeBytes:integer:nn; storageBucket:text:nn; storagePath:text:nn; createdAt:timestamp without time zone:nn'),
  ('User',              'id:text:nn; name:text:null; email:text:null; emailVerified:timestamp without time zone:null; image:text:null'),
  ('Account',           'userId:text:nn; type:text:nn; provider:text:nn; providerAccountId:text:nn; refresh_token:text:null; access_token:text:null; expires_at:integer:null; token_type:text:null; scope:text:null; id_token:text:null; session_state:text:null'),
  ('Session',           'sessionToken:text:nn; userId:text:nn; expires:timestamp without time zone:nn'),
  ('VerificationToken', 'identifier:text:nn; token:text:nn; expires:timestamp without time zone:nn')
),
expected_cols as (
  select e.tbl, split_part(c, ':', 1) as col, split_part(c, ':', 2) as typ, split_part(c, ':', 3) = 'nn' as notnull
  from expected e, regexp_split_to_table(e.cols, ';\s*') as c
),
-- Every table, view or foreign table with one of the eight names, anywhere.
named as (
  select c.oid, n.nspname as sch, c.relname as tbl, c.relkind::text as relkind
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where c.relname in (select tbl from expected) and c.relkind in ('r', 'p', 'v', 'm', 'f')
    and n.nspname not in ('pg_catalog', 'information_schema')
),
-- The tables to move: ordinary tables in public.
src as (
  select c.oid, c.relname as tbl, pg_get_userbyid(c.relowner) as owner, c.relrowsecurity as rls,
    c.relforcerowsecurity as forced, c.relacl
  from pg_class c
  where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and c.relname in (select tbl from expected)
),
cols as (
  select s.tbl,
    (select string_agg(x.col, ' ' order by x.col) from expected_cols x where x.tbl = s.tbl and not exists (
       select 1 from pg_attribute a where a.attrelid = s.oid and a.attnum > 0 and not a.attisdropped
         and a.attname = x.col and a.atttypid::regtype::text = x.typ and a.attnotnull = x.notnull)) as missing,
    (select string_agg(a.attname, ' ' order by a.attnum) from pg_attribute a
       where a.attrelid = s.oid and a.attnum > 0 and not a.attisdropped
         and not exists (select 1 from expected_cols x where x.tbl = s.tbl and x.col = a.attname)) as extra
  from src s
),
-- Foreign keys with one end inside the eight and the other outside.
xfk as (
  select con.conrelid::regclass::text || '.' || con.conname || ' -> ' || con.confrelid::regclass::text as what
  from pg_constraint con
  where con.contype = 'f'
    and (con.conrelid in (select oid from src)) <> (con.confrelid in (select oid from src))
),
-- Objects outside the eight that depend on them (views, rules, policies,
-- triggers, defaults, SQL-standard function bodies, other constraints).
deps as (
  select d.classid, d.objid,
    case d.classid
      when 'pg_constraint'::regclass then (select conrelid from pg_constraint where oid = d.objid)
      when 'pg_rewrite'::regclass then (select ev_class from pg_rewrite where oid = d.objid)
      when 'pg_policy'::regclass then (select polrelid from pg_policy where oid = d.objid)
      when 'pg_trigger'::regclass then (select tgrelid from pg_trigger where oid = d.objid)
      when 'pg_attrdef'::regclass then (select adrelid from pg_attrdef where oid = d.objid)
      when 'pg_class'::regclass then d.objid
    end as rel
  from pg_depend d
  where d.refclassid = 'pg_class'::regclass and d.refobjid in (select oid from src) and d.deptype = 'n'
    and d.classid <> 'pg_publication_rel'::regclass
),
outside as (
  select distinct case
      when d.classid = 'pg_proc'::regclass then 'function ' || d.objid::regprocedure::text
      when d.rel is null then d.classid::regclass::text || ' ' || d.objid
      else d.classid::regclass::text || ' on ' || d.rel::regclass::text
    end as what
  from deps d
  where d.rel is null or d.rel not in (select oid from src)
),
-- Functions anywhere whose source names one of the eight (quoted, since the
-- names are mixed case).
fnrefs as (
  select p.oid::regprocedure::text as what
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname not in ('pg_catalog', 'information_schema')
    and p.prosrc ~ '"(Topic|Comment|Vote|Attachment|User|Account|Session|VerificationToken)"'
),
facts as (
  select
    (select count(*) from src) as n_src,
    (select count(distinct owner) from src) as n_owners,
    (select string_agg(distinct owner, ', ') from src) as owners,
    (select count(*) from cols where missing is not null) as n_bad_cols,
    (select string_agg(tbl || ' (' || missing || ')', '; ') from cols where missing is not null) as bad_cols,
    (select string_agg(tbl || ' (' || extra || ')', '; ') from cols where extra is not null) as extra_cols,
    (select count(*) from xfk) as n_xfk,
    (select string_agg(what, '; ') from xfk) as xfk,
    (select count(*) from pg_constraint con where con.contype = 'f'
       and con.conrelid in (select oid from src) and con.confrelid in (select oid from src)) as n_fk_inside,
    (select count(*) from outside) as n_outside,
    (select string_agg(what, '; ') from outside) as outside,
    (select count(*) from fnrefs) as n_fnrefs,
    (select string_agg(what, '; ') from fnrefs) as fnrefs,
    (select string_agg(sch || '.' || tbl || ' (' || relkind || ')', ', ') from named where sch <> 'public' or relkind <> 'r') as elsewhere,
    (select count(*) from pg_namespace where nspname = 'app_upvoteme') as has_schema,
    (select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'app_upvoteme') as in_schema,
    case when to_regclass('cron.job') is null then null else
      (xpath('/row/c/text()', query_to_xml($q$select count(*) as c from cron.job
        where command ~ '"(Topic|Comment|Vote|Attachment|User|Account|Session|VerificationToken)"'$q$, false, true, '')))[1]::text::int
    end as n_cron,
    coalesce(to_regclass('extensions.pg_stat_statements'), to_regclass('public.pg_stat_statements'))::text as pss,
    -- Roles with grants other than the owner and the Data API roles: if the
    -- app connected as one of them, it would need usage on app_upvoteme.
    (select string_agg(distinct pg_get_userbyid(a.grantee), ', ') from src s, aclexplode(s.relacl) a
      where a.grantee <> 0 and a.grantee <> (select relowner from pg_class where oid = s.oid)
        and pg_get_userbyid(a.grantee) not in ('anon', 'authenticated', 'service_role')) as other_grantees,
    (select min(owner) from src) as owner_name,
    -- UpvoteMe has no policy and no trigger: one means someone else set the
    -- table up for another use (a policy for the Data API, say).
    (select string_agg(distinct s.tbl, ', ') from src s join pg_policy p on p.polrelid = s.oid) as policy_tables,
    (select string_agg(s.tbl || '.' || g.tgname, ', ') from src s join pg_trigger g on g.tgrelid = s.oid and not g.tgisinternal) as triggers,
    (select rolsuper or pg_has_role(current_user, 'pg_read_all_stats', 'USAGE') from pg_roles where rolname = current_user) as can_read_stats,
    -- What holds the Data API's anon and authenticated back: row level
    -- security on every one of the eight, and neither role above it.
    (select string_agg(tbl, ', ' order by tbl) from src where not rls) as rls_off,
    (select string_agg(r.rolname || ' bypassrls ' || r.rolbypassrls, ', ' order by r.rolname)
       from pg_roles r where r.rolname in ('anon', 'authenticated')) as api_roles_rls,
    (select count(*) from pg_roles r where r.rolname in ('anon', 'authenticated')
       and (r.rolsuper or r.rolbypassrls or coalesce((select bool_or(pg_has_role(r.oid, c.relowner, 'USAGE'))
         from pg_class c where c.oid in (select oid from src)), false))) as n_api_unheld
),
facts2 as (
  select f.*,
    (select format('%I.%I', n.nspname, i.relname) from pg_class c join pg_namespace n on n.oid = c.relnamespace
       join pg_class i on i.relnamespace = n.oid and i.relname = 'pg_stat_statements_info'
      where c.oid = f.pss::regclass) as pss_info,
    -- Columns newer than some versions of pg_stat_statements: wal_records
    -- (1.8, PostgreSQL 13), stats_since (1.11, PostgreSQL 17).
    (select count(*) from pg_attribute a where f.pss is not null and a.attrelid = f.pss::regclass
       and a.attname = 'wal_records' and not a.attisdropped) > 0 as has_wal,
    (select count(*) from pg_attribute a where f.pss is not null and a.attrelid = f.pss::regclass
       and a.attname = 'stats_since' and not a.attisdropped) > 0 as has_since
  from facts f
),
-- Which roles ran statements on the eight since the statistics were last
-- reset (catalogue queries such as this one left out). The Data API runs as
-- anon, authenticated or service_role; UpvoteMe runs as the tables' owner.
-- Other roles' statements read '<insufficient privilege>' without
-- pg_read_all_stats, so the counts below say when they could not be read.
--
-- For the Data API statements, what they did, as counts: a write keyword
-- (DML, DDL, a lock; a statement that names the table "Comment" is not a
-- COMMENT ON, which the WAL count sees), PostgREST's form (it wraps every
-- request in a query that returns one row, whatever the body holds), rows
-- returned, the table and index pages read or hit (row level security with
-- no policy plans a read as "One-Time Filter: false", which reads no page),
-- WAL records, which of the eight each names, and when each entry was first
-- recorded (PostgreSQL 17; there is no time of the last call).
traffic_xml as (
  select case when f.pss is null then null else query_to_xml(format($q$
    with api as (
      select r.rolname, s.calls, s.rows, s.shared_blks_hit + s.shared_blks_read as pages, %8$s as wal, %9$s as since,
        s.query ~* %10$L as is_write, (s.query ~ 'pgrst_source' and s.query ~ '_postgrest_t') as pgrst, s.query
      from %1$s s join pg_roles r on r.oid = s.userid
      where s.dbid = %3$s and s.query ~ %7$L
        and r.rolname in ('anon', 'authenticated', 'service_role', 'authenticator'))
    select
      (select string_agg(rolname || ' ' || n, ', ' order by rolname)
       from (select rolname, count(*) as n from api group by rolname) x) as api_roles,
      (select count(*) from api where rolname not in ('anon', 'authenticated')) as n_api_other,
      (select count(*) from api where is_write) as n_api_write,
      (select count(*) from api where pgrst) as n_api_pgrst,
      (select coalesce(sum(calls), 0) from api) as api_calls,
      (select coalesce(sum(rows), 0) from api) as api_rows,
      (select coalesce(sum(case when pgrst then greatest(rows - calls, 0) else rows end), 0) from api) as api_rows_extra,
      (select coalesce(sum(pages), 0) from api) as api_pages,
      (select case when count(*) = count(wal) then coalesce(sum(wal), 0) end from api) as api_wal,
      (select string_agg(t || ' ' || n, ', ' order by t)
       from (select t, count(*) as n
             from api, unnest(array['Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken']) t
             where api.query ~ ('(^|[^.a-zA-Z0-9_"])"' || t || '"|"?public"?\."' || t || '"')
             group by t) x) as api_tables,
      (select to_char(min(since) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') from api) as api_first,
      (select to_char(max(since) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') from api) as api_last,
      (select string_agg(rolname || ' ' || n || ' statement(s) ' || calls || ' call(s)', '; ' order by calls desc)
       from (select r.rolname, count(*) as n, sum(s.calls)::bigint as calls
             from %1$s s join pg_roles r on r.oid = s.userid
             where s.dbid = %3$s and s.query ~ %7$L
               and s.query !~* 'pg_stat_statements|pg_class|pg_namespace|pg_attribute'
             group by r.rolname) x) as roles,
      (select count(*) from %1$s s join pg_roles r on r.oid = s.userid
       where s.dbid = %3$s and s.query ~ %7$L
         and r.rolname in ('anon', 'authenticated', 'service_role', 'authenticator')) as n_data_api,
      (select count(*) from %1$s s join pg_roles r on r.oid = s.userid
       where s.dbid = %3$s and r.rolname = %2$L
         and s.query ~ %7$L
         and s.query !~* 'pg_stat_statements|pg_class|pg_namespace|pg_attribute') as n_owner,
      (select count(*) from %1$s s where s.dbid = %3$s and s.query = '<insufficient privilege>') as n_hidden,
      (select count(*) from %1$s s join pg_roles r on r.oid = s.userid
       where s.dbid = %3$s and r.rolname in ('anon', 'authenticated', 'service_role', 'authenticator')
         and s.query ~* 'graphql\.resolve|graphql_public\.graphql') as n_graphql,
      %4$s as stats_reset, %5$s as reset_days, %6$s as dealloc$q$,
    f.pss, coalesce(f.owner_name, 'postgres'), (select oid from pg_database where datname = current_database()),
    case when f.pss_info is null then 'null::text'
      else format($q$(select to_char(stats_reset at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') from %s)$q$, f.pss_info) end,
    case when f.pss_info is null then 'null::int'
      else format($q$(select floor(extract(epoch from now() - stats_reset) / 86400)::int from %s)$q$, f.pss_info) end,
    case when f.pss_info is null then 'null::bigint' else format('(select dealloc from %s)', f.pss_info) end,
    -- One of the eight, quoted, either in public ("public"."Topic",
    -- public."Topic") or with no schema ("Topic", found through
    -- search_path); never another schema's table ("wcv"."Session").
    '(^|[^.a-zA-Z0-9_"])"(Topic|Comment|Vote|Attachment|User|Account|Session|VerificationToken)"'
      || '|"?public"?\."(Topic|Comment|Vote|Attachment|User|Account|Session|VerificationToken)"',
    case when f.has_wal then 's.wal_records' else 'null::numeric' end,
    case when f.has_since then 's.stats_since' else 'null::timestamptz' end,
    -- A write or a lock, as a whole word in any case ("createdAt" and
    -- "updatedAt" are not words "create" and "update").
    '\m(insert|update|delete|merge|truncate|copy|lock|alter|drop|create|grant|revoke|call|do|execute'
      || '|vacuum|analyze|cluster|reindex|refresh|share)\M'),
    false, true, '') end as x
  from facts2 f
),
traffic as (
  select (xpath('/row/roles/text()', x))[1]::text as roles,
    (xpath('/row/n_data_api/text()', x))[1]::text::int as n_data_api,
    (xpath('/row/api_roles/text()', x))[1]::text as api_roles,
    (xpath('/row/n_api_other/text()', x))[1]::text::int as n_api_other,
    (xpath('/row/n_api_write/text()', x))[1]::text::int as n_api_write,
    (xpath('/row/n_api_pgrst/text()', x))[1]::text::int as n_api_pgrst,
    (xpath('/row/api_calls/text()', x))[1]::text::numeric as api_calls,
    (xpath('/row/api_rows/text()', x))[1]::text::numeric as api_rows,
    (xpath('/row/api_rows_extra/text()', x))[1]::text::numeric as api_rows_extra,
    (xpath('/row/api_pages/text()', x))[1]::text::numeric as api_pages,
    (xpath('/row/api_wal/text()', x))[1]::text::numeric as api_wal,
    (xpath('/row/api_tables/text()', x))[1]::text as api_tables,
    (xpath('/row/api_first/text()', x))[1]::text as api_first,
    (xpath('/row/api_last/text()', x))[1]::text as api_last,
    (xpath('/row/n_owner/text()', x))[1]::text::int as n_owner,
    (xpath('/row/n_hidden/text()', x))[1]::text::int as n_hidden,
    (xpath('/row/n_graphql/text()', x))[1]::text::int as n_graphql,
    (xpath('/row/stats_reset/text()', x))[1]::text as stats_reset,
    (xpath('/row/reset_days/text()', x))[1]::text::int as reset_days,
    (xpath('/row/dealloc/text()', x))[1]::text::bigint as dealloc
  from traffic_xml
),
-- Why the Data API statements are not reads that got nothing. Any reason
-- keeps them a STOP; with none, they are a WARN for the owner to accept.
api_check as (
  select array_remove(array[
    case when coalesce(t.n_api_other, 0) > 0 then t.n_api_other
      || ' by service_role or authenticator, which row level security does not hold back' end,
    case when f.n_api_unheld > 0 then 'anon or authenticated is not held back by row level security' end,
    case when f.rls_off is not null then 'RLS off on ' || f.rls_off end,
    case when coalesce(t.n_api_write, 0) > 0 then t.n_api_write || ' with a write or lock keyword' end,
    case when t.api_wal is null then 'WAL not recorded' when t.api_wal > 0 then t.api_wal || ' WAL record(s)' end,
    case when coalesce(t.api_pages, 0) > 0 then t.api_pages || ' table or index page(s) read'
      || case when current_setting('pg_stat_statements.track_planning', true) = 'on'
           then ', planning''s included (track_planning on)' else '' end end,
    case when coalesce(t.api_rows_extra, 0) > 0 then t.api_rows_extra || ' row(s) returned' end
  ], null) as why
  from facts2 f, traffic t
),
-- Content evidence, as counts only: which sign-in providers the accounts
-- use (UpvoteMe: supabase, google, email), and the shape of the
-- verification tokens (UpvoteMe: "Sign-in code ..." rows, or an address).
evidence as (
  select
    -- Counts per known provider and one count for the rest: an unexpected
    -- value is never printed (the workflow log is public).
    case when exists (select 1 from src where tbl = 'Account') then
      (xpath('/row/c/text()', query_to_xml($q$select 'supabase ' || count(*) filter (where provider = 'supabase')
        || ', google ' || count(*) filter (where provider = 'google') || ', email ' || count(*) filter (where provider = 'email')
        || ', other ' || count(*) filter (where provider not in ('supabase', 'google', 'email')) as c
        from public."Account"$q$, false, true, '')))[1]::text
    end as providers,
    case when exists (select 1 from src where tbl = 'Account') then
      (xpath('/row/c/text()', query_to_xml($q$select count(*) as c from public."Account"
        where provider not in ('supabase', 'google', 'email')$q$, false, true, '')))[1]::text::int
    end as n_other_providers,
    case when exists (select 1 from src where tbl = 'VerificationToken') then
      (xpath('/row/c/text()', query_to_xml($q$select 'sign-in code rows ' || count(*) filter (where identifier like 'Sign-in code%')
        || ', address rows ' || count(*) filter (where identifier not like 'Sign-in code%' and identifier ~ '^[^@\s]+@[^@\s]+$')
        || ', other ' || count(*) filter (where identifier not like 'Sign-in code%' and identifier !~ '^[^@\s]+@[^@\s]+$') as c
        from public."VerificationToken"$q$, false, true, '')))[1]::text
    end as tokens,
    case when exists (select 1 from src where tbl = 'Session') then
      (xpath('/row/c/text()', query_to_xml($q$select count(*) || ' session(s), ' || count(*) filter (where expires > now())
        || ' live' as c from public."Session"$q$, false, true, '')))[1]::text
    end as sessions,
    case when exists (select 1 from src where tbl = 'Topic') then
      (xpath('/row/c/text()', query_to_xml($q$select count(*) || ' topic(s), first created ' || coalesce(min("createdAt")::date::text, '-')
        || ', last activity ' || coalesce(max("lastActivityAt")::date::text, '-') as c from public."Topic"$q$, false, true, '')))[1]::text
    end as topics
),
stop as (
  select array_remove(array[
    case when f.n_src < 8 then 'only ' || f.n_src || ' of the 8 tables are tables in public' end,
    case when f.n_owners > 1 then 'the tables have different owners (' || f.owners || ')' end,
    case when f.other_grantees is not null then 'other roles have grants (' || f.other_grantees
      || '): if the app connects as one of them, it needs usage on app_upvoteme' end,
    case when f.n_bad_cols > 0 then 'columns missing or of another type: ' || f.bad_cols end,
    case when f.n_xfk > 0 then 'foreign keys cross the boundary: ' || f.xfk end,
    case when f.n_outside > 0 then 'objects outside the eight depend on them: ' || f.outside end,
    case when f.n_fnrefs > 0 then 'functions name them: ' || f.fnrefs end,
    case when coalesce(f.n_cron, 0) > 0 then f.n_cron || ' cron job(s) name them' end,
    case when f.has_schema > 0 and f.in_schema > 0 then 'schema app_upvoteme already holds ' || f.in_schema || ' object(s)' end,
    case when f.policy_tables is not null then 'policies on ' || f.policy_tables || ' (UpvoteMe has none)' end,
    case when f.triggers is not null then 'triggers on the eight: ' || f.triggers || ' (UpvoteMe has none)' end,
    case when f.pss is null then 'no pg_stat_statements: Data API traffic cannot be checked' end,
    case when f.pss is not null and not f.can_read_stats then 'cannot read other roles'' statements (' || current_user
      || ' lacks pg_read_all_stats): Data API traffic unknown' end,
    case when coalesce(t.n_hidden, 0) > 0 then t.n_hidden || ' statement(s) hidden as <insufficient privilege>' end,
    case when f.pss is not null and coalesce(t.n_owner, 0) = 0 then 'no statement on the eight by '
      || coalesce(f.owner_name, 'the owner') || ' recorded since ' || coalesce(t.stats_reset, 'the last reset')
      || ': no traffic evidence yet, run again after visits' end,
    case when coalesce(t.n_data_api, 0) > 0 and cardinality(a.why) > 0 then t.n_data_api
      || ' Data API statement(s) used them (' || array_to_string(a.why, '; ') || ')' end,
    case when coalesce(e.n_other_providers, 0) > 0 then e.n_other_providers || ' account(s) with a provider UpvoteMe does not use' end
  ], null) as reasons,
  -- Partial evidence: the owner decides whether it is enough (docs/schema-move.md, step 2).
  array_remove(array[
    case when f.pss is not null and coalesce(t.reset_days, 0) < 7 then 'statistics cover '
      || coalesce(t.reset_days::text || ' day(s)', 'an unknown time') || ' (since ' || coalesce(t.stats_reset, '?') || '); 7 wanted' end,
    case when coalesce(t.dealloc, 0) > 0 then t.dealloc || ' statement entr(ies) evicted since the reset (pg_stat_statements.max '
      || coalesce(current_setting('pg_stat_statements.max', true), '?') || '): older traffic may be missing' end,
    case when coalesce(t.n_graphql, 0) > 0 then t.n_graphql || ' GraphQL statement(s) by Data API roles: GraphQL names no table, so they may read these' end,
    case when coalesce(t.n_data_api, 0) > 0 and cardinality(a.why) = 0 then t.n_data_api
      || ' Data API read(s) by anon or authenticated that read no table or index page, returned no row beyond'
      || ' PostgREST''s one a call and wrote nothing: whoever sent them got no data, and after the move gets an error instead' end
  ], null) as warnings
  from facts2 f, traffic t, evidence e, api_check a
),
out(ord, section, item, detail) as (
  select 10, 'context', 'connection',
    'current_user ' || current_user || ' (superuser ' || (select rolsuper from pg_roles where rolname = current_user)
    || ', bypassrls ' || (select rolbypassrls from pg_roles where rolname = current_user) || '), database ' || current_database()
    || ', ' || split_part(version(), ' on ', 1) || ', at ' || to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  union all
  select 11, 'context', 'role postgres',
    coalesce((select 'exists, superuser ' || rolsuper || ', bypassrls ' || rolbypassrls || ', member of anon '
      || pg_has_role('postgres', 'anon', 'MEMBER') from pg_roles where rolname = 'postgres'), 'no role named postgres')
  union all
  select 12, 'context', 'connections now',
    coalesce((select string_agg(usename || ' ' || coalesce(nullif(application_name, ''), '-') || ' x' || n, '; ' order by n desc)
      from (select usename, application_name, count(*) as n from pg_stat_activity
            where datname = current_database() and pid <> pg_backend_pid() and usename is not null
            group by usename, application_name) a), 'none')
  union all
  select 13, 'context', 'schema app_upvoteme',
    case when f.has_schema = 0 then 'does not exist yet' else 'exists, ' || f.in_schema || ' object(s) in it' end
  from facts f
  union all
  select 14, 'context', 'public._prisma_migrations',
    case when to_regclass('public._prisma_migrations') is null then 'absent (schema was applied with db push)' else 'present: not moved, look at it' end
  union all
  select 16, 'context', 'grantees besides the owner and the Data API roles', coalesce(f.other_grantees, 'none')
  from facts f
  union all
  select 17, 'context', 'lock settings',
    'deadlock_timeout ' || current_setting('deadlock_timeout') || ', lock_timeout ' || current_setting('lock_timeout')
    || ' (migrate.sql waits at most 800 ms, or 4/5 of deadlock_timeout if that is less, for all eight locks)'
  union all
  select 15, 'context', 'other mixed-case tables in public',
    coalesce((select string_agg(c.relname, ', ' order by c.relname) from pg_class c
      where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p', 'v', 'm')
        and c.relname <> lower(c.relname) and c.relname not in (select tbl from expected)), 'none')
  union all
  select 20 + row_number() over (order by e.tbl), 'table', e.tbl,
    case when s.oid is null then 'NOT a table in public'
    else 'public, ' || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from public.%I', s.tbl), false, true, '')))[1]::text
      || ' row(s), owner ' || s.owner || ', RLS ' || case when s.rls then 'on' else 'OFF' end
      || case when s.forced then ' (forced)' else '' end
      || ', ' || (select count(*) from pg_policy p where p.polrelid = s.oid) || ' polic(ies)'
      || ', ' || (select count(*) from pg_trigger g where g.tgrelid = s.oid and not g.tgisinternal) || ' trigger(s)'
      || ', columns ' || case when c.missing is null then 'match' else 'DIFFER: ' || c.missing end
      || case when c.extra is not null then ', extra columns: ' || c.extra else '' end
      || ', publications: ' || coalesce((select string_agg(pb.pubname, ' ') from pg_publication_rel pr
           join pg_publication pb on pb.oid = pr.prpubid where pr.prrelid = s.oid), 'none')
      || ', grants ' || coalesce(s.relacl::text, '(owner only)')
    end
  from expected e left join src s on s.tbl = e.tbl left join cols c on c.tbl = e.tbl
  union all
  select 30, 'types', 'enums, composite or domain column types',
    coalesce((select string_agg(distinct a.atttypid::regtype::text, ', ') from pg_attribute a join pg_type ty on ty.oid = a.atttypid
      where a.attrelid in (select oid from src) and a.attnum > 0 and not a.attisdropped and ty.typtype in ('e', 'c', 'd')), 'none')
  union all
  select 31, 'sequences', 'owned by or used in defaults',
    coalesce((select string_agg(distinct d.objid::regclass::text, ', ') from pg_depend d
      where d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass and d.refobjid in (select oid from src)
        and (select relkind from pg_class where oid = d.objid) = 'S'), 'none')
  union all
  select 32, 'references', 'foreign keys inside the eight', f.n_fk_inside || ' (UpvoteMe has 8)' from facts f
  union all
  select 33, 'references', 'foreign keys crossing the boundary', coalesce(f.xfk, 'none') from facts f
  union all
  select 34, 'references', 'dependent objects outside the eight', coalesce(f.outside, 'none') from facts f
  union all
  select 35, 'references', 'functions naming them', coalesce(f.fnrefs, 'none') from facts f
  union all
  select 36, 'references', 'cron jobs naming them', coalesce(f.n_cron::text, 'no pg_cron') from facts f
  union all
  select 37, 'references', 'same names elsewhere', coalesce(f.elsewhere, 'none') from facts f
  union all
  select 40, 'traffic', 'statement statistics',
    case when f.pss is null then 'pg_stat_statements not installed'
    else f.pss || ', since ' || coalesce(t.stats_reset, '(reset time unknown)')
      || ' (' || coalesce(t.reset_days::text, '?') || ' day(s)), evicted entries (dealloc) ' || coalesce(t.dealloc::text, '?')
      || ', max ' || coalesce(current_setting('pg_stat_statements.max', true), '?')
      || ', track ' || coalesce(current_setting('pg_stat_statements.track', true), '?')
      || ', other roles readable: ' || case when f.can_read_stats then 'yes' else 'NO (no pg_read_all_stats)' end
      || ', hidden statements ' || coalesce(t.n_hidden::text, '-') end
  from facts2 f, traffic t
  union all
  select 41, 'traffic', 'roles that ran statements on them', coalesce(t.roles, case when f.pss is null then '-' else 'none recorded' end)
  from facts2 f, traffic t
  union all
  select 42, 'traffic', 'statements on them by the owner', coalesce(f.owner_name, '-') || ': '
    || coalesce(t.n_owner::text, '-') || case when coalesce(t.n_owner, 0) = 0 then ' (no evidence)' else '' end
  from facts2 f, traffic t
  union all
  select 43, 'traffic', 'Data API statements',
    case when f.pss is null or not f.can_read_stats or coalesce(t.n_hidden, 0) > 0 then 'could not read'
    else coalesce(t.n_data_api::text, '-') end
  from facts2 f, traffic t
  union all
  select 44, 'traffic', 'GraphQL statements by Data API roles',
    case when f.pss is null or not f.can_read_stats or coalesce(t.n_hidden, 0) > 0 then 'could not read'
    else coalesce(t.n_graphql::text, '-') || ' (GraphQL names no table: not counted above)' end
  from facts2 f, traffic t
  union all
  select 45, 'traffic', 'Data API statements, what they did',
    case when f.pss is null or not f.can_read_stats or coalesce(t.n_hidden, 0) > 0 then 'could not read'
    when coalesce(t.n_data_api, 0) = 0 then 'none'
    else 'roles ' || coalesce(t.api_roles, '-') || '; reads ' || (t.n_data_api - t.n_api_write)
      || ', writes or locks ' || t.n_api_write || '; in PostgREST''s form ' || t.n_api_pgrst
      || '; calls ' || t.api_calls || ', rows ' || t.api_rows || ' (beyond PostgREST''s one a call: ' || t.api_rows_extra
      || '); table or index pages read ' || t.api_pages || ' (track_planning '
      || coalesce(current_setting('pg_stat_statements.track_planning', true), '?') || '); WAL records '
      || coalesce(t.api_wal::text, 'not recorded') || '; per table: ' || coalesce(t.api_tables, '-')
      || '; entries first recorded ' || coalesce(t.api_first || ' to ' || t.api_last, 'at times not kept (pg_stat_statements before 1.11)') end
  from facts2 f, traffic t
  union all
  select 46, 'traffic', 'Data API roles and row level security',
    coalesce(f.api_roles_rls, 'no anon or authenticated role') || '; both held back by RLS: '
    || case when f.n_api_unheld = 0 then 'yes' else 'NO' end || '; RLS off on ' || coalesce(f.rls_off, 'none')
  from facts2 f
  union all
  select 50, 'evidence', 'Account providers', coalesce(e.providers, 'none') from evidence e
  union all
  select 51, 'evidence', 'VerificationToken rows', coalesce(e.tokens, '-') from evidence e
  union all
  select 52, 'evidence', 'Session rows', coalesce(e.sessions, '-') from evidence e
  union all
  select 53, 'evidence', 'Topic rows', coalesce(e.topics, '-') from evidence e
  union all
  select 90, 'verdict',
    case when cardinality(s.reasons) > 0 then 'STOP' when cardinality(s.warnings) > 0 then 'WARN' else 'GO' end,
    case when cardinality(s.reasons) > 0 then array_to_string(s.reasons, ' | ')
      when cardinality(s.warnings) > 0 then 'go on only if the owner accepts: ' || array_to_string(s.warnings, ' | ')
      else 'the 8 tables are UpvoteMe''s and nothing outside them refers to them; migrate.sql may run' end
  from stop s
)
select section, item, detail from out order by ord;
-- No commit: the transaction is read only and ends with the connection.
