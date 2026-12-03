-- UpvoteMe schema move, step 3 (and again after cleanup.sql): read-only
-- post-check (docs/schema-move.md).
--
-- Checks what the Deploy workflow's check-schema checks for an app schema,
-- in SQL: row level security on every table, no table access for anon (nor
-- for authenticated or service_role, which UpvoteMe never uses), no security
-- definer function without a fixed search_path, and a stranger, signed in or
-- not, reads no row. It tries the reads as anon and as authenticated, inside
-- this read-only transaction. Supabase's security advisor is not reachable
-- from SQL: run the Supabase admin workflow's `check-schema app_upvoteme`
-- as well.
--
-- Compare the "rows" in each table line with the pre-check's: equal, or
-- higher only by what people added on the live site in between.
--
-- Read-only (one read-only transaction, never committed), counts and
-- catalogue facts only. Run as postgres.

begin transaction read only;
set local statement_timeout = '60s';
-- If the connection stays open, it ends itself after 5 s idle, so it never
-- keeps the tables' shared locks (which would make rollback.sql give up).
set local idle_in_transaction_session_timeout = '5s';

-- Try to read every table (and every view the move left in public) as anon
-- and as authenticated. Each try must fail for lack of privilege; a read
-- that works stops the check with an error. If this role may not switch to
-- anon or authenticated at all, the test is "not run" and the verdict FAIL.
do $access$
declare
  names constant text[] := array['Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken'];
  r text;
  t text;
  target text;
  readable boolean;
  tried int := 0;
begin
  foreach r in array array['anon', 'authenticated'] loop
    if not exists (select 1 from pg_roles where rolname = r) then
      perform set_config('upvoteme.access_test', 'not run: no role ' || r, true);
      return;
    end if;
    foreach t in array names loop
      foreach target in array array[format('app_upvoteme.%I', t), format('public.%I', t)] loop
        continue when to_regclass(target) is null;
        -- In public, only the move's own views (a table there is reported below).
        continue when target like 'public.%'
          and coalesce(obj_description(to_regclass(target), 'pg_class'), '') not like 'UpvoteMe schema move:%';
        -- Switching role is its own step: a refusal here is not a refused read.
        begin
          execute format('set local role %I', r);
        exception when insufficient_privilege then
          perform set_config('upvoteme.access_test', 'not run: ' || current_user || ' may not SET ROLE ' || r, true);
          return;
        end;
        begin
          execute format('select count(*) from %s', target);
          readable := true;
        exception when insufficient_privilege then
          readable := false;
        end;
        reset role;
        if readable then
          raise exception 'postcheck.sql FAIL: % can read %', r, target;
        end if;
        tried := tried + 1;
      end loop;
    end loop;
  end loop;
  perform set_config('upvoteme.access_test', 'passed: ' || tried || ' read(s) as anon and authenticated, all refused', true);
end
$access$;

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
-- Data API access is read from relacl, so every privilege counts (MAINTAIN
-- on PostgreSQL 17 too): an entry for the role, or for PUBLIC, which every
-- role has; has_table_privilege adds what a role gets through membership.
app as (
  select c.oid, c.relname as tbl, c.relrowsecurity as rls, c.relforcerowsecurity as forced, c.relacl,
    (select count(*) from pg_policy p where p.polrelid = c.oid) as policies,
    exists (select 1 from aclexplode(c.relacl) a where a.grantee = 0 or a.grantee = (select oid from pg_roles where rolname = 'anon'))
      or has_table_privilege('anon', c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER') as anon,
    exists (select 1 from aclexplode(c.relacl) a where a.grantee = 0 or a.grantee = (select oid from pg_roles where rolname = 'authenticated'))
      or has_table_privilege('authenticated', c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER') as authenticated,
    exists (select 1 from aclexplode(c.relacl) a where a.grantee = 0 or a.grantee = (select oid from pg_roles where rolname = 'service_role'))
      or has_table_privilege('service_role', c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER') as service_role
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'app_upvoteme' and c.relkind in ('r', 'p')
),
cols as (
  select a.tbl,
    (select string_agg(x.col, ' ' order by x.col) from expected_cols x where x.tbl = a.tbl and not exists (
       select 1 from pg_attribute at where at.attrelid = a.oid and at.attnum > 0 and not at.attisdropped
         and at.attname = x.col and at.atttypid::regtype::text = x.typ and at.attnotnull = x.notnull)) as missing
  from app a
),
pub as (
  select c.relname as tbl, c.relkind::text as relkind, c.relacl,
    coalesce(obj_description(c.oid, 'pg_class'), '') like 'UpvoteMe schema move:%' as ours,
    coalesce('security_invoker=true' = any(c.reloptions) or 'security_invoker=on' = any(c.reloptions), false) as invoker
  from pg_class c
  where c.relnamespace = 'public'::regnamespace and c.relname in (select tbl from expected)
    and c.relkind in ('r', 'p', 'v', 'm', 'f')
),
facts as (
  select
    (select count(*) from pg_namespace where nspname = 'app_upvoteme') as has_schema,
    (select pg_get_userbyid(nspowner) from pg_namespace where nspname = 'app_upvoteme') as schema_owner,
    (select count(*) from app) as n_app,
    (select count(*) from app where tbl in (select tbl from expected)) as n_ours,
    (select string_agg(tbl, ', ') from app where tbl not in (select tbl from expected)) as other_tables,
    (select count(*) from app where not rls) as n_rls_off,
    (select count(*) from app where anon) as n_anon,
    (select count(*) from app where authenticated or service_role) as n_other_roles,
    (select count(*) from cols where missing is not null) as n_bad_cols,
    (select count(*) from pub where relkind <> 'v' or not ours) as n_public_other,
    (select string_agg(tbl || ' (' || relkind || ')', ', ') from pub where relkind <> 'v' or not ours) as public_other,
    (select count(*) from pub where relkind = 'v' and ours) as n_views,
    (select count(*) from pub where relkind = 'v' and ours and (not invoker
       or exists (select 1 from aclexplode(pub.relacl) a, pg_roles r
                  where a.grantee = 0 or (a.grantee = r.oid and r.rolname in ('anon', 'authenticated', 'service_role'))))) as n_bad_views,
    (select string_agg(p.oid::regprocedure::text, ', ') from pg_proc p
       where p.pronamespace = (select oid from pg_namespace where nspname = 'app_upvoteme') and p.prosecdef
         and not exists (select 1 from unnest(coalesce(p.proconfig, '{}'::text[])) cfg where cfg like 'search_path=%')) as definers,
    (select string_agg(c.relname || ' (' || c.relkind::text || ')', ', ') from pg_class c
       where c.relnamespace = (select oid from pg_namespace where nspname = 'app_upvoteme')
         and c.relkind not in ('r', 'p', 'i', 't')) as other_objects,
    (select string_agg(cfg, ' ') from pg_roles r, unnest(coalesce(r.rolconfig, '{}'::text[])) cfg
       where r.rolname = 'authenticator' and cfg like 'pgrst.db_schemas=%') as pgrst_schemas,
    coalesce(current_setting('upvoteme.access_test', true), 'not run') as access_test
),
fail as (
  select array_remove(array[
    case when f.has_schema = 0 then 'schema app_upvoteme does not exist' end,
    case when f.n_ours < 8 then 'only ' || f.n_ours || ' of the 8 tables are in app_upvoteme' end,
    case when f.n_rls_off > 0 then f.n_rls_off || ' table(s) without row level security' end,
    case when f.n_anon > 0 then f.n_anon || ' table(s) with anon access' end,
    case when f.n_other_roles > 0 then f.n_other_roles || ' table(s) with authenticated or service_role access' end,
    case when f.n_bad_cols > 0 then f.n_bad_cols || ' table(s) with columns missing or of another type' end,
    case when f.n_public_other > 0 then 'public still holds: ' || f.public_other end,
    case when f.n_bad_views > 0 then f.n_bad_views || ' view(s) in public without security_invoker or with Data API grants' end,
    case when f.definers is not null then 'security definer without a fixed search_path: ' || f.definers end,
    case when f.has_schema = 0 then null
      when has_schema_privilege('anon', 'app_upvoteme', 'USAGE') or has_schema_privilege('authenticated', 'app_upvoteme', 'USAGE')
      or has_schema_privilege('service_role', 'app_upvoteme', 'USAGE')
      or exists (select 1 from pg_namespace s, aclexplode(s.nspacl) a, pg_roles r where s.nspname = 'app_upvoteme'
                 and (a.grantee = 0 or (a.grantee = r.oid and r.rolname in ('anon', 'authenticated', 'service_role'))))
      then 'a Data API role or PUBLIC has a grant on schema app_upvoteme' end,
    case when f.pgrst_schemas like '%app_upvoteme%' then 'app_upvoteme is in PostgREST''s db_schemas' end,
    case when f.access_test not like 'passed%' then 'access test ' || f.access_test end
  ], null) as reasons
  from facts f
),
out(ord, section, item, detail) as (
  select 10, 'context', 'connection',
    'current_user ' || current_user || ', database ' || current_database() || ', at '
    || to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
  union all
  select 11, 'schema', 'app_upvoteme',
    case when f.has_schema = 0 then 'MISSING' else 'owner ' || f.schema_owner || ', usage: anon '
      || has_schema_privilege('anon', 'app_upvoteme', 'USAGE') || ', authenticated '
      || has_schema_privilege('authenticated', 'app_upvoteme', 'USAGE') || ', service_role '
      || has_schema_privilege('service_role', 'app_upvoteme', 'USAGE')
      || ', PostgREST db_schemas role setting: ' || coalesce(f.pgrst_schemas, 'not set (the Management API''s list applies; never expose app_upvoteme)') end
  from facts f
  union all
  select 12, 'schema', 'other objects in app_upvoteme',
    coalesce(f.other_tables, '') || case when f.other_tables is not null and f.other_objects is not null then ', ' else '' end
    || coalesce(f.other_objects, case when f.other_tables is null then 'none' else '' end)
  from facts f
  union all
  select 20 + row_number() over (order by e.tbl), 'table', e.tbl,
    case when a.oid is null then 'NOT in app_upvoteme'
    else 'app_upvoteme, ' || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from app_upvoteme.%I', a.tbl), false, true, '')))[1]::text
      || ' row(s), RLS ' || case when a.rls then 'on' else 'OFF' end || case when a.forced then ' (forced)' else '' end
      || ', ' || a.policies || ' polic(ies), Data API access: '
      || case when a.anon or a.authenticated or a.service_role then
           concat_ws(' ', case when a.anon then 'anon' end, case when a.authenticated then 'authenticated' end,
             case when a.service_role then 'service_role' end) else 'none' end
      || ', columns ' || case when c.missing is null then 'match' else 'DIFFER: ' || c.missing end
      || ', grants ' || coalesce(a.relacl::text, '(owner only)')
    end
    || ', in public: ' || coalesce((select case when p.relkind = 'v' and p.ours then 'the move''s view' || case when p.invoker then ' (security_invoker)' else ' (NOT security_invoker)' end
         else 'an object that is not the move''s view (relkind ' || p.relkind || ')' end from pub p where p.tbl = e.tbl), 'nothing')
  from expected e left join app a on a.tbl = e.tbl left join cols c on c.tbl = e.tbl
  union all
  select 30, 'check', 'security definer functions without search_path', coalesce(f.definers, 'none') from facts f
  union all
  select 31, 'check', 'stranger (check-schema): tables authenticated may select',
    coalesce((select string_agg(tbl, ', ') from app where authenticated), 'none') from facts f
  union all
  select 32, 'check', 'reads as anon and authenticated', f.access_test from facts f
  union all
  select 33, 'check', 'views the move left in public', f.n_views || ' of 8 (cleanup.sql drops them once the new app version is live)' from facts f
  union all
  select 90, 'verdict', case when cardinality(x.reasons) = 0 then 'PASS' else 'FAIL' end,
    case when cardinality(x.reasons) = 0 then 'the 8 tables are in app_upvoteme with row level security and no Data API access; run check-schema app_upvoteme for the advisor'
    else array_to_string(x.reasons, ' | ') end
  from fail x
)
select section, item, detail from out order by ord;
-- No commit: the transaction is read only and ends with the connection.
