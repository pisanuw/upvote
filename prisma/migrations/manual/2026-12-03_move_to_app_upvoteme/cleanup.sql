-- UpvoteMe schema move, step 4: drop the views migrate.sql left in public
-- (docs/schema-move.md). One transaction.
--
-- Run only once the app version that names app_upvoteme is live and checked
-- (and, recommended, a day later: until then, going back to the previous
-- Netlify deploy needs no SQL, because the old version still works through
-- these views). After this, the old version no longer works; running
-- migrate.sql again brings the views back.
--
-- Drops a view only if it is the move's own (its comment), it reads only
-- app_upvoteme's table of the same name, and nothing depends on it. It
-- locks only the views, never the tables the new version uses: DROP VIEW
-- locks the view alone (LOCK TABLE on a view would lock its table too). The
-- drops of one try get 800 ms (or 4/5 of deadlock_timeout) in all; a try
-- that runs out undoes its drops, waits 0.1 to 0.5 s and starts again, up
-- to 10 tries; if it gives up, nothing has changed: run it again. Touches
-- nothing else.
--
-- The last statement returns the result: a row "result" ("dropped 8
-- view(s) ...") and one row per name. Run as postgres.

begin;
set local statement_timeout = '60s';

do $cleanup$
declare
  names constant text[] := array['Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken'];
  lock_order constant text[] := array['Vote', 'Attachment', 'Comment', 'Topic', 'Account', 'Session', 'User', 'VerificationToken'];
  t text;
  v oid;
  base oid;
  to_drop text[] := '{}';
  budget_ms int;
  left_ms int;
  started timestamptz;
begin
  foreach t in array names loop
    select c.oid into base from pg_class c join pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'app_upvoteme' and c.relname = t and c.relkind = 'r';
    if base is null then
      raise exception 'cleanup.sql STOP, nothing dropped: app_upvoteme.% is missing', t;
    end if;
    select c.oid into v from pg_class c where c.relnamespace = 'public'::regnamespace and c.relname = t;
    continue when v is null;
    if (select relkind from pg_class where oid = v) <> 'v'
       or coalesce(obj_description(v, 'pg_class'), '') not like 'UpvoteMe schema move:%' then
      raise exception 'cleanup.sql STOP, nothing dropped: public.% is not the move''s view', t;
    end if;
    if exists (select 1 from pg_rewrite r join pg_depend d
                 on d.classid = 'pg_rewrite'::regclass and d.objid = r.oid and d.refclassid = 'pg_class'::regclass
               where r.ev_class = v and d.refobjid not in (v, base)) then
      raise exception 'cleanup.sql STOP, nothing dropped: public.% reads more than app_upvoteme.%', t, t;
    end if;
  end loop;

  foreach t in array lock_order loop
    if to_regclass(format('public.%I', t)) is not null then
      to_drop := to_drop || t;
    end if;
  end loop;
  budget_ms := least(800, (select setting::int from pg_settings where name = 'deadlock_timeout') * 4 / 5);
  for try_no in 1 .. 10 loop
    begin
      started := clock_timestamp();
      foreach t in array to_drop loop
        left_ms := greatest(1, budget_ms - (extract(epoch from clock_timestamp() - started) * 1000)::int);
        perform set_config('lock_timeout', left_ms || 'ms', true);
        -- RESTRICT (the default): fails, and drops nothing, if anything depends on the view.
        execute format('drop view public.%I', t);
      end loop;
      exit;
    exception when lock_not_available then
      -- Leaving the block undid this try's drops.
      if try_no = 10 then
        raise exception 'cleanup.sql: no lock on public.% within % ms, 10 tries (the old version still has traffic); nothing changed, run it again', t, budget_ms;
      end if;
      perform pg_sleep(0.1 + random() * 0.4);
    end;
  end loop;

  perform set_config('upvoteme.cleanup', format('dropped %s view(s) in public%s; 8 of 8 tables in app_upvoteme',
    cardinality(to_drop), case when cardinality(to_drop) > 0 then ' (' || array_to_string(to_drop, ', ') || ')' else '' end), false);
end
$cleanup$;

commit;

select item, detail from (
  select 0 as ord, 'result' as item, coalesce(current_setting('upvoteme.cleanup', true), '-') as detail
  union all
  select 1, e.tbl,
    case when to_regclass(format('app_upvoteme.%I', e.tbl)) is not null then 'in app_upvoteme' else 'NOT in app_upvoteme' end
    || ', in public: ' || coalesce((select 'relkind ' || c.relkind::text from pg_class c
                                    where c.relnamespace = 'public'::regnamespace and c.relname = e.tbl), 'nothing')
  from unnest(array['Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken']) as e(tbl)
) r
order by ord, item;
