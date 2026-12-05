-- UpvoteMe schema move, step 2: move the eight tables from public to
-- app_upvoteme (docs/schema-move.md). One transaction: all of it or nothing.
--
-- What it does:
--   1. Stops unless each of the eight is UpvoteMe's: the pre-check's
--      structural tests again (columns, one owner, no other role's grants,
--      no policy or trigger on them, no foreign key, view, policy, trigger,
--      function or cron job outside the eight refers to them). The
--      pre-check's evidence (Data API traffic, account providers) is its
--      own. A refusal names the first problem; precheck.sql lists them all.
--   2. Takes all the locks it needs before changing anything, children
--      before parents (Vote, Attachment, Comment, Topic, Account, Session,
--      User, VerificationToken): the order of the app's inserts (a row, then
--      its parent through the foreign key check). Cascading deletes go
--      parent first, so the order alone does not prevent a deadlock; the
--      time limit does. A try waits at most 800 ms in all (or 4/5 of
--      deadlock_timeout, if that is less), so it gives up before
--      PostgreSQL's deadlock check could cancel one of the app's
--      statements instead. Do not raise that limit. A try that runs out of
--      time lets go of every lock, waits 0.1 to 0.5 s and tries again, up
--      to 10 times; a give-up thus takes about 10 s, with up to ten pauses
--      of up to 0.8 s for the site, and changes nothing: run it again.
--   3. Creates schema app_upvoteme, owned by the tables' owner, and moves
--      each table with ALTER TABLE ... SET SCHEMA: the rows, indexes,
--      constraints and foreign keys go with it; nothing is copied. (The
--      eight have no enum types and no sequences: ids are cuids.)
--   4. Row level security on for every table (it already is), no policy,
--      and every grant to anon, authenticated, service_role and PUBLIC
--      revoked. The schema is not exposed to the Data API. Only the owner,
--      postgres, which the app connects as, reaches the tables: as owner,
--      and with BYPASSRLS, it is not subject to row level security.
--   5. Leaves in public, for each table, a view with the same name
--      (security_invoker, no grants to anon, authenticated or service_role),
--      so the app version that names public."Topic" and so on keeps working
--      until the version that names app_upvoteme is live. cleanup.sql drops
--      these views; running this file again brings them back (for a
--      rollback after cleanup, docs/schema-move.md).
--
-- A second run moves nothing and takes no exclusive lock: it only puts back
-- a missing view or a revoked grant. (If row level security was turned off
-- on a table in between, it turns it on again, and that takes the table's
-- lock, within the same limits.)
--
-- The last statement returns the result: a row "result" ("moved 8 table(s)
-- now ...") and one row per table. Run as postgres (Supabase admin workflow
-- `sql`, or the SQL editor) after precheck.sql said GO (or WARN, accepted
-- by the owner).

begin;
set local statement_timeout = '60s';

do $migrate$
declare
  names constant text[] := array['Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken'];
  lock_order constant text[] := array['Vote', 'Attachment', 'Comment', 'Topic', 'Account', 'Session', 'User', 'VerificationToken'];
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
  data_api constant oid[] := array(select oid from pg_roles where rolname in ('anon', 'authenticated', 'service_role'));
  problems text[] := '{}';
  oids oid[] := '{}';
  to_move text[] := '{}';
  need_rls text[] := '{}';
  to_lock text[] := '{}';
  views_made text[] := '{}';
  revoked text[] := '{}';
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
  budget_ms int;
  left_ms int;
  started timestamptz;
  lock_ms int := 0;
  attempt int := 0;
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
    elsif not (select relrowsecurity from pg_class where oid = in_app) then
      need_rls := need_rls || t;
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
    where c.oid = any(oids) and a.grantee <> 0 and a.grantee <> c.relowner and a.grantee <> all(data_api);
  if bad is not null then
    problems := problems || format('other roles have grants (%s)', bad);
  end if;

  select string_agg(distinct c.relname, ', ') into bad from pg_policy p join pg_class c on c.oid = p.polrelid where p.polrelid = any(oids);
  if bad is not null then problems := problems || ('policies on ' || bad || ' (UpvoteMe has none)'); end if;

  select string_agg(c.relname || '.' || g.tgname, ', ') into bad from pg_trigger g join pg_class c on c.oid = g.tgrelid
    where g.tgrelid = any(oids) and not g.tgisinternal;
  if bad is not null then problems := problems || ('triggers on ' || bad || ' (UpvoteMe has none)'); end if;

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
    -- Short: the admin workflow shows the first 300 characters of an error.
    raise exception using
      message = format('migrate.sql STOP, nothing changed (%s problem(s); precheck.sql lists them): %s',
                       cardinality(problems), left(problems[1], 150)),
      detail = array_to_string(problems, ' | ');
  end if;

  -- 2. Every lock first, children before parents, within the budget.
  foreach t in array lock_order loop
    if t = any(to_move) or t = any(need_rls) then
      to_lock := to_lock || t;
    end if;
  end loop;
  -- A try that runs out of time lets go of every lock it took, waits a
  -- moment and starts again; after 10 tries it gives up.
  budget_ms := least(800, (select setting::int from pg_settings where name = 'deadlock_timeout') * 4 / 5);
  for try_no in 1 .. 10 loop
    attempt := try_no;
    begin
      started := clock_timestamp();
      foreach t in array to_lock loop
        left_ms := greatest(1, budget_ms - (extract(epoch from clock_timestamp() - started) * 1000)::int);
        perform set_config('lock_timeout', left_ms || 'ms', true);
        execute format('lock table %I.%I in access exclusive mode', case when t = any(to_move) then 'public' else 'app_upvoteme' end, t);
      end loop;
      lock_ms := (extract(epoch from clock_timestamp() - started) * 1000)::int;
      exit;
    exception when lock_not_available then
      if try_no = 10 then
        raise exception 'migrate.sql: no lock on % within % ms, 10 tries (the site was busy); nothing changed, run it again', t, budget_ms;
      end if;
      perform pg_sleep(0.1 + random() * 0.4);
    end;
  end loop;
  -- Everything needed is locked: nothing below should wait.
  perform set_config('lock_timeout', '200ms', true);

  -- 3. The schema, owned by the tables' owner, and the move.
  if not exists (select 1 from pg_namespace where nspname = 'app_upvoteme') then
    execute format('create schema app_upvoteme authorization %I', owner_name);
  end if;
  comment on schema app_upvoteme is 'UpvoteMe (upvoteme.hintwise.org, pisanuw/upvote): topics, comments, votes, attachments and its NextAuth tables. Only the app''s server reaches it, through Prisma as the tables'' owner; not exposed to the Data API, no grants to anon, authenticated or service_role.';
  revoke all on schema app_upvoteme from public;
  foreach t in array to_move loop
    execute format('alter table public.%I set schema app_upvoteme', t);
  end loop;

  -- 4. Row level security on, no grants outside the owner (REVOKE takes no
  -- table lock; ALTER TABLE does, so it runs only where needed).
  foreach t in array to_move || need_rls loop
    execute format('alter table app_upvoteme.%I enable row level security', t);
  end loop;
  foreach t in array names loop
    if exists (select 1 from pg_class c join pg_namespace s on s.oid = c.relnamespace, aclexplode(c.relacl) a
               where s.nspname = 'app_upvoteme' and c.relname = t and (a.grantee = 0 or a.grantee = any(data_api))) then
      execute format('revoke all on app_upvoteme.%I from public, anon, authenticated, service_role', t);
      revoked := revoked || t;
    end if;
  end loop;

  -- 5. A view in public for every table that has none (all of them on the
  -- first run; again after cleanup.sql on a later run).
  foreach t in array names loop
    continue when exists (select 1 from pg_class c where c.relnamespace = 'public'::regnamespace and c.relname = t);
    execute format('create view public.%I with (security_invoker = true) as select * from app_upvoteme.%I', t, t);
    execute format('alter view public.%I owner to %I', t, owner_name);
    execute format('revoke all on public.%I from public, anon, authenticated, service_role', t);
    execute format('comment on view public.%I is %L', t,
      'UpvoteMe schema move: temporary, for the app version that names public; cleanup.sql drops it.');
    views_made := views_made || t;
  end loop;

  -- The end state, checked before commit: on relacl, so that every
  -- privilege counts (MAINTAIN on PostgreSQL 17 too).
  foreach t in array names loop
    select c.oid into rel from pg_class c join pg_namespace s on s.oid = c.relnamespace
      where s.nspname = 'app_upvoteme' and c.relname = t and c.relkind = 'r' and c.relrowsecurity;
    if rel is null then
      raise exception 'migrate.sql: app_upvoteme.% missing or without row level security', t;
    end if;
    if exists (select 1 from pg_class c, aclexplode(c.relacl) a
               where c.oid in (rel, to_regclass(format('public.%I', t))) and (a.grantee = 0 or a.grantee = any(data_api))) then
      raise exception 'migrate.sql: a Data API role or PUBLIC still has a grant on %', t;
    end if;
  end loop;
  if exists (select 1 from pg_namespace s, aclexplode(s.nspacl) a
             where s.nspname = 'app_upvoteme' and (a.grantee = 0 or a.grantee = any(data_api))) then
    raise exception 'migrate.sql: a Data API role or PUBLIC has a grant on schema app_upvoteme';
  end if;

  -- For the result rows after commit (a session setting; nothing is stored).
  perform set_config('upvoteme.migrate', format(
    'moved %s table(s) now%s; %s already in app_upvoteme; views created %s; grants revoked on %s; owner %s; %s',
    cardinality(to_move), case when cardinality(to_move) > 0 then ' (' || array_to_string(to_move, ', ') || ')' else '' end,
    8 - cardinality(to_move), cardinality(views_made), cardinality(revoked), owner_name,
    case when cardinality(to_lock) = 0 then 'no lock needed'
         else format('locks in %s ms on try %s (limit %s ms a try)', lock_ms, attempt, budget_ms) end), false);
end
$migrate$;

commit;

select item, detail from (
  select 0 as ord, 'result' as item, coalesce(current_setting('upvoteme.migrate', true), '-') as detail
  union all
  select 1, c.relname, n.nspname || ', '
    || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', n.nspname, c.relname), false, true, '')))[1]::text
    || ' row(s), RLS ' || case when c.relrowsecurity then 'on' else 'OFF' end
    || ', ' || (select count(*) from pg_policy p where p.polrelid = c.oid) || ' polic(ies), grants ' || coalesce(c.relacl::text, '(owner only)')
    || ', view in public: ' || case when to_regclass(format('public.%I', c.relname)) is not null then 'yes' else 'no' end
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'app_upvoteme' and c.relkind = 'r'
) r
order by ord, item;
