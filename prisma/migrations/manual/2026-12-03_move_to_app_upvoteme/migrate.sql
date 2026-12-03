-- UpvoteMe schema move, step 2: move the eight tables from public to
-- app_upvoteme (docs/schema-move.md). One transaction: all of it or nothing.
--
-- What it does:
--   1. Stops unless each of the eight is UpvoteMe's: the pre-check's
--      structural tests again (columns, one owner, no other role's grants,
--      no foreign key, view, policy, trigger, function or cron job outside
--      the eight refers to them). The pre-check's evidence (Data API
--      traffic, account providers) is its own. A table already in
--      app_upvoteme counts as moved, so a second run changes nothing.
--   2. Creates schema app_upvoteme, owned by the tables' owner.
--   3. Moves each table with ALTER TABLE ... SET SCHEMA: the rows, indexes,
--      constraints and foreign keys go with it; nothing is copied. (The
--      eight have no enum types and no sequences: ids are cuids.)
--   4. Row level security on for every table (it already is), no policy,
--      and every grant to anon, authenticated, service_role and PUBLIC
--      revoked. The schema is not exposed to the Data API. Only the owner,
--      postgres, which the app connects as, reaches the tables: as owner,
--      and with BYPASSRLS, it is not subject to row level security.
--   5. Leaves in public, for each moved table, a view with the same name
--      (security_invoker, no grants to anon, authenticated or service_role),
--      so the app version still live, which names public."Topic" and so on,
--      keeps working until the version that names app_upvoteme is live.
--      cleanup.sql drops these views.
--
-- Run as postgres (Supabase admin workflow `sql`, or the SQL editor) after
-- precheck.sql said GO. It waits at most 5 seconds for each table's lock
-- (the live app holds short locks); if it gives up, nothing has changed and
-- it can run again.

begin;
set local lock_timeout = '5s';
set local statement_timeout = '60s';

do $migrate$
declare
  names constant text[] := array['Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken'];
  expected constant text[] := array[
    'id:text:nn; title:text:nn; description:text:null; shortCode:text:nn; adminCode:text:nn; requiresAuthForVoting:boolean:nn; adminOwnerUserId:text:null; isLocked:boolean:nn; lastActivityAt:timestamp without time zone:nn; createdAt:timestamp without time zone:nn; updatedAt:timestamp without time zone:nn',
    'id:text:nn; topicId:text:nn; parentId:text:null; authorName:text:nn; body:text:nn; createdAt:timestamp without time zone:nn; updatedAt:timestamp without time zone:nn',
    'id:text:nn; commentId:text:nn; voterKey:text:nn; voterUserId:text:null; value:integer:nn; createdAt:timestamp without time zone:nn; updatedAt:timestamp without time zone:nn',
    'id:text:nn; commentId:text:nn; fileName:text:nn; mimeType:text:nn; sizeBytes:integer:nn; storageBucket:text:nn; storagePath:text:nn; createdAt:timestamp without time zone:nn',
    'id:text:nn; name:text:null; email:text:null; emailVerified:timestamp without time zone:null; image:text:null',
    'userId:text:nn; type:text:nn; provider:text:nn; providerAccountId:text:nn; refresh_token:text:null; access_token:text:null; expires_at:integer:null; token_type:text:null; scope:text:null; id_token:text:null; session_state:text:null',
    'sessionToken:text:nn; userId:text:nn; expires:timestamp without time zone:nn',
    'identifier:text:nn; token:text:nn; expires:timestamp without time zone:nn'
  ];
  name_re constant text := '"(Topic|Comment|Vote|Attachment|User|Account|Session|VerificationToken)"';
  problems text[] := '{}';
  oids oid[] := '{}';
  to_move text[] := '{}';
  t text;
  i int;
  rel oid;
  in_public oid;
  in_app oid;
  missing text;
  owner_name text;
  owners text[];
  bad text;
  n int;
begin
  -- 1. Where each table is, and whether it is UpvoteMe's.
  for i in 1 .. array_length(names, 1) loop
    t := names[i];
    select c.oid into in_public from pg_class c where c.relnamespace = 'public'::regnamespace and c.relname = t and c.relkind = 'r';
    select c.oid into in_app from pg_class c join pg_namespace s on s.oid = c.relnamespace
      where s.nspname = 'app_upvoteme' and c.relname = t and c.relkind = 'r';
    if in_public is not null and in_app is not null then
      problems := problems || format('%s is a table in both public and app_upvoteme', t);
      continue;
    elsif in_public is null and in_app is null then
      problems := problems || format('%s is a table in neither public nor app_upvoteme', t);
      continue;
    end if;
    rel := coalesce(in_public, in_app);
    oids := oids || rel;
    if in_public is not null then
      to_move := to_move || t;
    end if;
    select string_agg(split_part(x, ':', 1), ' ') into missing
      from regexp_split_to_table(expected[i], ';\s*') as x
      where not exists (select 1 from pg_attribute a where a.attrelid = rel and a.attnum > 0 and not a.attisdropped
        and a.attname = split_part(x, ':', 1) and a.atttypid::regtype::text = split_part(x, ':', 2)
        and a.attnotnull = (split_part(x, ':', 3) = 'nn'));
    if missing is not null then
      problems := problems || format('%s: columns missing or of another type: %s', t, missing);
    end if;
  end loop;

  select array_agg(distinct pg_get_userbyid(c.relowner)) into owners from pg_class c where c.oid = any(oids);
  if cardinality(owners) > 1 then
    problems := problems || format('the tables have different owners: %s', array_to_string(owners, ', '));
  end if;
  owner_name := owners[1];

  select string_agg(distinct pg_get_userbyid(a.grantee), ', ') into bad
    from pg_class c, aclexplode(c.relacl) a
    where c.oid = any(oids) and a.grantee <> 0 and a.grantee <> c.relowner
      and pg_get_userbyid(a.grantee) not in ('anon', 'authenticated', 'service_role');
  if bad is not null then
    problems := problems || format('other roles have grants (%s): if the app connects as one of them, it needs usage on app_upvoteme', bad);
  end if;

  select string_agg(con.conrelid::regclass::text || '.' || con.conname, ', ') into bad from pg_constraint con
    where con.contype = 'f' and (con.conrelid = any(oids)) <> (con.confrelid = any(oids));
  if bad is not null then problems := problems || ('foreign keys cross the boundary: ' || bad); end if;

  select string_agg(distinct d.classid::regclass::text || ' ' || d.objid, ', ') into bad
    from pg_depend d
    where d.refclassid = 'pg_class'::regclass and d.refobjid = any(oids) and d.deptype = 'n'
      and d.classid <> 'pg_publication_rel'::regclass
      and coalesce(case d.classid
            when 'pg_constraint'::regclass then (select conrelid from pg_constraint where oid = d.objid)
            when 'pg_rewrite'::regclass then (select ev_class from pg_rewrite where oid = d.objid)
            when 'pg_policy'::regclass then (select polrelid from pg_policy where oid = d.objid)
            when 'pg_trigger'::regclass then (select tgrelid from pg_trigger where oid = d.objid)
            when 'pg_attrdef'::regclass then (select adrelid from pg_attrdef where oid = d.objid)
            when 'pg_class'::regclass then d.objid
          end, 0) <> all(oids)
      -- On a second run, this file's own views in public depend on the tables.
      and not (d.classid = 'pg_rewrite'::regclass and exists (
            select 1 from pg_rewrite r join pg_class v on v.oid = r.ev_class
            where r.oid = d.objid and v.relnamespace = 'public'::regnamespace and v.relkind = 'v'
              and v.relname = any(names) and obj_description(v.oid, 'pg_class') like 'UpvoteMe schema move:%'));
  if bad is not null then problems := problems || ('objects outside the eight depend on them: ' || bad); end if;

  select string_agg(p.oid::regprocedure::text, ', ') into bad
    from pg_proc p join pg_namespace s on s.oid = p.pronamespace
    where s.nspname not in ('pg_catalog', 'information_schema') and p.prosrc ~ name_re;
  if bad is not null then problems := problems || ('functions name them: ' || bad); end if;

  if to_regclass('cron.job') is not null then
    execute 'select count(*) from cron.job where command ~ $1' into n using name_re;
    if n > 0 then problems := problems || format('%s cron job(s) name them', n); end if;
  end if;

  select string_agg(c.relname || ' (' || c.relkind::text || ')', ', ') into bad
    from pg_class c join pg_namespace s on s.oid = c.relnamespace
    where s.nspname = 'app_upvoteme' and c.relkind in ('r', 'p', 'v', 'm', 'f', 'S')
      and not (c.relkind = 'r' and c.relname = any(names));
  if bad is not null then problems := problems || ('app_upvoteme already holds other objects: ' || bad); end if;

  select string_agg(c.relname || ' (' || c.relkind::text || ')', ', ') into bad
    from pg_class c
    where c.relnamespace = 'public'::regnamespace and c.relname = any(names) and c.relkind <> 'r'
      and not (c.relkind = 'v' and obj_description(c.oid, 'pg_class') like 'UpvoteMe schema move:%');
  if bad is not null then problems := problems || ('public holds other objects with these names: ' || bad); end if;

  if cardinality(problems) > 0 then
    raise exception 'UpvoteMe schema move stopped, nothing changed: %', array_to_string(problems, ' | ');
  end if;

  -- 2. The schema, owned by the tables' owner.
  if not exists (select 1 from pg_namespace where nspname = 'app_upvoteme') then
    execute format('create schema app_upvoteme authorization %I', owner_name);
  end if;
  comment on schema app_upvoteme is 'UpvoteMe (upvoteme.hintwise.org, pisanuw/upvote): topics, comments, votes, attachments and its NextAuth tables. Only the app''s server reaches it, through Prisma as the tables'' owner; not exposed to the Data API, no grants to anon, authenticated or service_role.';
  revoke all on schema app_upvoteme from public;

  -- 3. Move, and 5. leave a view behind for the version still live.
  foreach t in array to_move loop
    execute format('alter table public.%I set schema app_upvoteme', t);
    execute format('create view public.%I with (security_invoker = true) as select * from app_upvoteme.%I', t, t);
    execute format('alter view public.%I owner to %I', t, owner_name);
    execute format('revoke all on public.%I from public, anon, authenticated, service_role', t);
    execute format('comment on view public.%I is %L', t,
      'UpvoteMe schema move: temporary, for the app version that names public; cleanup.sql drops it.');
  end loop;

  -- 4. Row level security on, no grants outside the owner.
  foreach t in array names loop
    execute format('alter table app_upvoteme.%I enable row level security', t);
    execute format('revoke all on app_upvoteme.%I from public, anon, authenticated, service_role', t);
  end loop;

  -- The end state, checked before commit.
  for i in 1 .. array_length(names, 1) loop
    t := names[i];
    select c.oid into rel from pg_class c join pg_namespace s on s.oid = c.relnamespace
      where s.nspname = 'app_upvoteme' and c.relname = t and c.relkind = 'r' and c.relrowsecurity;
    if rel is null then
      raise exception 'UpvoteMe schema move: app_upvoteme.% missing or without row level security', t;
    end if;
    if has_table_privilege('anon', rel, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
       or has_table_privilege('authenticated', rel, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
       or has_table_privilege('service_role', rel, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER') then
      raise exception 'UpvoteMe schema move: a Data API role still has a privilege on app_upvoteme.%', t;
    end if;
  end loop;
  if has_schema_privilege('anon', 'app_upvoteme', 'USAGE') or has_schema_privilege('authenticated', 'app_upvoteme', 'USAGE')
     or has_schema_privilege('service_role', 'app_upvoteme', 'USAGE') then
    raise exception 'UpvoteMe schema move: a Data API role has usage on app_upvoteme';
  end if;

  raise notice 'UpvoteMe schema move: moved % table(s) (%), owner %', cardinality(to_move), array_to_string(to_move, ', '), owner_name;
end
$migrate$;

commit;

select c.relname as "table", n.nspname as schema,
  (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', n.nspname, c.relname), false, true, '')))[1]::text::int as "rows",
  c.relrowsecurity as rls,
  (select count(*) from pg_policy p where p.polrelid = c.oid)::int as policies,
  coalesce(c.relacl::text, '(owner only)') as grants,
  to_regclass(format('public.%I', c.relname)) is not null as view_in_public
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'app_upvoteme' and c.relkind = 'r'
order by c.relname;
