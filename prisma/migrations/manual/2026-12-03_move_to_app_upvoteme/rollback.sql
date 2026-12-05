-- UpvoteMe schema move, rollback: put the eight tables back in public
-- (docs/schema-move.md, "Rollback"). One transaction.
--
-- Works before or after cleanup.sql: it drops the move's views in public if
-- they are there, moves each table back with ALTER TABLE ... SET SCHEMA
-- (rows, indexes, constraints and foreign keys go with it; nothing is
-- copied), and drops schema app_upvoteme once it is empty. Tables already
-- back in public are left alone, so a second run changes nothing.
--
-- Like migrate.sql, it takes every lock first, children before parents
-- (each view before its table), and waits at most 800 ms in all (or 4/5 of
-- deadlock_timeout) a try, up to 10 tries; if it gives up, nothing has
-- changed: run it again.
--
-- Row level security stays on and the tables keep only their owner's
-- grants: the grants anon, authenticated and service_role had before the
-- move are not restored. The app never used them (it connects as the
-- owner), and with deny-all row level security they gave no rows anyway.
--
-- Pair it with the app: the version that names public must be live (the
-- previous Netlify deploy, or main before the move). The last statement
-- returns the result: a row "result" ("moved 8 table(s) back ...") and one
-- row per table. Run as postgres.

begin;
set local statement_timeout = '60s';

do $rollback$
declare
  names constant text[] := array['Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken'];
  lock_order constant text[] := array['Vote', 'Attachment', 'Comment', 'Topic', 'Account', 'Session', 'User', 'VerificationToken'];
  t text;
  in_app oid;
  in_public oid;
  public_kind text;
  to_move text[] := '{}';
  views text[] := '{}';
  budget_ms int;
  left_ms int;
  started timestamptz;
  target text;
  schema_dropped boolean := false;
begin
  -- Check everything before changing anything.
  foreach t in array names loop
    select c.oid into in_app from pg_class c join pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'app_upvoteme' and c.relname = t and c.relkind = 'r';
    select c.oid, c.relkind::text into in_public, public_kind from pg_class c
      where c.relnamespace = 'public'::regnamespace and c.relname = t;
    if in_app is null and public_kind is distinct from 'r' then
      raise exception 'rollback.sql STOP, nothing changed: % is in neither schema', t;
    end if;
    if in_app is not null and in_public is not null
       and (public_kind <> 'v' or coalesce(obj_description(in_public, 'pg_class'), '') not like 'UpvoteMe schema move:%') then
      raise exception 'rollback.sql STOP, nothing changed: public.% exists and is not the move''s view', t;
    end if;
    if in_app is not null then
      to_move := to_move || t;
      if in_public is not null then
        views := views || t;
      end if;
    end if;
  end loop;

  -- Every lock first: for each table, children before parents, its view
  -- (which the old version uses) and then the table.
  budget_ms := least(800, (select setting::int from pg_settings where name = 'deadlock_timeout') * 4 / 5);
  for try_no in 1 .. 10 loop
    begin
      started := clock_timestamp();
      foreach t in array lock_order loop
        continue when not t = any(to_move);
        foreach target in array array[case when t = any(views) then format('public.%I', t) end, format('app_upvoteme.%I', t)] loop
          continue when target is null;
          left_ms := greatest(1, budget_ms - (extract(epoch from clock_timestamp() - started) * 1000)::int);
          perform set_config('lock_timeout', left_ms || 'ms', true);
          execute format('lock table %s in access exclusive mode', target);
        end loop;
      end loop;
      exit;
    exception when lock_not_available then
      if try_no = 10 then
        raise exception 'rollback.sql: no lock on % within % ms, 10 tries (the site was busy); nothing changed, run it again', target, budget_ms;
      end if;
      perform pg_sleep(0.1 + random() * 0.4);
    end;
  end loop;
  perform set_config('lock_timeout', '200ms', true);

  foreach t in array views loop
    -- The move's view (checked above). RESTRICT: fails if anything depends on it.
    execute format('drop view public.%I', t);
  end loop;
  foreach t in array to_move loop
    execute format('alter table app_upvoteme.%I set schema public', t);
  end loop;

  if exists (select 1 from pg_namespace where nspname = 'app_upvoteme')
     and not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'app_upvoteme')
     and not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'app_upvoteme')
     and not exists (select 1 from pg_type ty join pg_namespace n on n.oid = ty.typnamespace where n.nspname = 'app_upvoteme') then
    drop schema app_upvoteme;
    schema_dropped := true;
  end if;

  perform set_config('upvoteme.rollback', format(
    'moved %s table(s) back to public%s; dropped %s view(s); schema app_upvoteme %s',
    cardinality(to_move), case when cardinality(to_move) > 0 then ' (' || array_to_string(to_move, ', ') || ')' else '' end,
    cardinality(views),
    case when schema_dropped then 'dropped'
         when exists (select 1 from pg_namespace where nspname = 'app_upvoteme') then 'kept (it still holds other objects)'
         else 'absent' end), false);
end
$rollback$;

commit;

select item, detail from (
  select 0 as ord, 'result' as item, coalesce(current_setting('upvoteme.rollback', true), '-') as detail
  union all
  select 1, c.relname, n.nspname || ', '
    || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', n.nspname, c.relname), false, true, '')))[1]::text
    || ' row(s), RLS ' || case when c.relrowsecurity then 'on' else 'OFF' end || ', grants ' || coalesce(c.relacl::text, '(owner only)')
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind = 'r'
    and c.relname in ('Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken')
) r
order by ord, item;
