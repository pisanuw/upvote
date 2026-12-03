-- UpvoteMe schema move, step 1: read-only pre-check (docs/schema-move.md).
--
-- Proves, before anything moves, that UpvoteMe's eight tables (Topic, Comment,
-- Vote, Attachment, User, Account, Session, VerificationToken) are in public,
-- have exactly the columns of prisma/schema.prisma, and that nothing else in
-- the shared project refers to them: no foreign key, view, policy, trigger or
-- function outside the eight, no cron job, and no Data API traffic. It also
-- records the row counts that the post-check compares with.
--
-- Read-only: one transaction opened read only, never committed. The output
-- holds counts and catalogue facts only, never a row's content (the
-- Supabase admin workflow's log is public).
--
-- Run as postgres (Supabase admin workflow `sql`, or the dashboard's SQL
-- editor). The last row, "verdict", says GO or STOP with the reasons.

begin transaction read only;
set local statement_timeout = '60s';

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
        and pg_get_userbyid(a.grantee) not in ('anon', 'authenticated', 'service_role')) as other_grantees
),
-- Which roles ran statements on the eight since the statistics were last
-- reset (catalogue queries such as this one left out). The Data API runs as
-- anon, authenticated or service_role; UpvoteMe runs as postgres.
traffic as (
  select case when f.pss is null then null else
    (xpath('/row/c/text()', query_to_xml(format($q$
      select string_agg(rolname || ' ' || n || ' statement(s) ' || calls || ' call(s)', '; ' order by calls desc) as c
      from (select r.rolname, count(*) as n, sum(s.calls)::bigint as calls
            from %s s join pg_roles r on r.oid = s.userid
            where s.query ~ '"(Topic|Comment|Vote|Attachment|User|Account|Session|VerificationToken)"'
              and s.query !~* 'pg_stat_statements|pg_class|pg_namespace|pg_attribute'
            group by r.rolname) x$q$, f.pss), false, true, '')))[1]::text
  end as roles,
  case when f.pss is null then null else
    (xpath('/row/c/text()', query_to_xml(format($q$
      select count(*) as c from %s s join pg_roles r on r.oid = s.userid
      where s.query ~ '"(Topic|Comment|Vote|Attachment|User|Account|Session|VerificationToken)"'
        and r.rolname in ('anon', 'authenticated', 'service_role', 'authenticator')$q$, f.pss), false, true, '')))[1]::text::int
  end as n_data_api
  from facts f
),
-- Content evidence, as counts only: which sign-in providers the accounts
-- use (UpvoteMe: supabase, google, email), and the shape of the
-- verification tokens (UpvoteMe: "Sign-in code ..." rows, or an address).
evidence as (
  select
    case when exists (select 1 from src where tbl = 'Account') then
      (xpath('/row/c/text()', query_to_xml($q$select string_agg(provider || ' ' || n, ', ' order by provider) as c
        from (select provider, count(*) as n from public."Account" group by provider) x$q$, false, true, '')))[1]::text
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
    case when coalesce(t.n_data_api, 0) > 0 then t.n_data_api || ' Data API statement(s) used them' end,
    case when coalesce(e.n_other_providers, 0) > 0 then e.n_other_providers || ' account(s) with a provider UpvoteMe does not use' end
  ], null) as reasons
  from facts f, traffic t, evidence e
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
  select 40, 'traffic', 'roles that ran statements on them', coalesce(t.roles, case when f.pss is null then 'pg_stat_statements not installed' else 'none recorded' end)
  from facts f, traffic t
  union all
  select 41, 'traffic', 'Data API statements', coalesce(t.n_data_api::text, '-') from traffic t
  union all
  select 50, 'evidence', 'Account providers', coalesce(e.providers, 'none') from evidence e
  union all
  select 51, 'evidence', 'VerificationToken rows', coalesce(e.tokens, '-') from evidence e
  union all
  select 52, 'evidence', 'Session rows', coalesce(e.sessions, '-') from evidence e
  union all
  select 53, 'evidence', 'Topic rows', coalesce(e.topics, '-') from evidence e
  union all
  select 90, 'verdict', case when cardinality(s.reasons) = 0 then 'GO' else 'STOP' end,
    case when cardinality(s.reasons) = 0 then 'the 8 tables are UpvoteMe''s and nothing outside them refers to them; migrate.sql may run'
    else array_to_string(s.reasons, ' | ') end
  from stop s
)
select section, item, detail from out order by ord;
-- No commit: the transaction is read only and ends with the connection.
