-- UpvoteMe schema move, rollback: put the eight tables back in public
-- (docs/schema-move.md, "Rollback"). One transaction.
--
-- Works before or after cleanup.sql: it drops the move's views in public if
-- they are there, moves each table back with ALTER TABLE ... SET SCHEMA
-- (rows, indexes, constraints and foreign keys go with it; nothing is
-- copied), and drops schema app_upvoteme once it is empty. Tables already
-- back in public are left alone, so a second run changes nothing.
--
-- Row level security stays on and the tables keep only their owner's
-- grants: the grants anon, authenticated and service_role had before the
-- move are not restored. The app never used them (it connects as the
-- owner), and with deny-all row level security they gave no rows anyway.
--
-- Pair it with the app: the version that names public must be live (the
-- previous Netlify deploy, or main before the move). Run as postgres.

begin;
set local lock_timeout = '5s';
set local statement_timeout = '60s';

do $rollback$
declare
  names constant text[] := array['Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken'];
  t text;
  in_app oid;
  in_public oid;
  public_kind text;
  moved text[] := '{}';
  views_dropped int := 0;
begin
  -- Check everything before changing anything.
  foreach t in array names loop
    select c.oid into in_app from pg_class c join pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'app_upvoteme' and c.relname = t and c.relkind = 'r';
    select c.oid, c.relkind::text into in_public, public_kind from pg_class c
      where c.relnamespace = 'public'::regnamespace and c.relname = t;
    if in_app is null and public_kind is distinct from 'r' then
      raise exception 'UpvoteMe rollback stopped, nothing changed: % is in neither schema', t;
    end if;
    if in_app is not null and in_public is not null
       and (public_kind <> 'v' or coalesce(obj_description(in_public, 'pg_class'), '') not like 'UpvoteMe schema move:%') then
      raise exception 'UpvoteMe rollback stopped, nothing changed: public.% exists and is not the move''s view', t;
    end if;
  end loop;

  foreach t in array names loop
    continue when to_regclass(format('app_upvoteme.%I', t)) is null;
    if to_regclass(format('public.%I', t)) is not null then
      -- The move's view (checked above). RESTRICT: fails if anything depends on it.
      execute format('drop view public.%I', t);
      views_dropped := views_dropped + 1;
    end if;
    execute format('alter table app_upvoteme.%I set schema public', t);
    execute format('alter table public.%I enable row level security', t);
    moved := moved || t;
  end loop;

  if exists (select 1 from pg_namespace where nspname = 'app_upvoteme') then
    if not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'app_upvoteme')
       and not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'app_upvoteme')
       and not exists (select 1 from pg_type ty join pg_namespace n on n.oid = ty.typnamespace where n.nspname = 'app_upvoteme') then
      drop schema app_upvoteme;
    else
      raise notice 'UpvoteMe rollback: app_upvoteme still holds other objects, so it stays';
    end if;
  end if;

  raise notice 'UpvoteMe rollback: moved % table(s) back to public (%), dropped % view(s)',
    cardinality(moved), array_to_string(moved, ', '), views_dropped;
end
$rollback$;

commit;

select c.relname as "table", n.nspname as schema,
  (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', n.nspname, c.relname), false, true, '')))[1]::text::int as "rows",
  c.relrowsecurity as rls,
  coalesce(c.relacl::text, '(owner only)') as grants,
  (select count(*) from pg_namespace where nspname = 'app_upvoteme') = 1 as app_upvoteme_left
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'public' and c.relkind = 'r'
  and c.relname in ('Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken')
order by c.relname;
