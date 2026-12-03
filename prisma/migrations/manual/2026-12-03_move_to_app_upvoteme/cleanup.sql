-- UpvoteMe schema move, step 4: drop the views migrate.sql left in public
-- (docs/schema-move.md). One transaction.
--
-- Run only once the app version that names app_upvoteme is live and checked
-- (and, recommended, a day later: until then, going back to the previous
-- Netlify deploy needs no SQL, because the old version still works through
-- these views). After this, the old version no longer works.
--
-- Drops a view only if it is the move's own (its comment), it reads only
-- app_upvoteme's table of the same name, and nothing depends on it.
-- Touches nothing else. Run as postgres.

begin;
set local lock_timeout = '5s';
set local statement_timeout = '60s';

do $cleanup$
declare
  names constant text[] := array['Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken'];
  t text;
  v oid;
  base oid;
  dropped text[] := '{}';
begin
  foreach t in array names loop
    select c.oid into base from pg_class c join pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'app_upvoteme' and c.relname = t and c.relkind = 'r';
    if base is null then
      raise exception 'UpvoteMe cleanup stopped, nothing dropped: app_upvoteme.% is missing', t;
    end if;
    select c.oid into v from pg_class c where c.relnamespace = 'public'::regnamespace and c.relname = t;
    continue when v is null;
    if (select relkind from pg_class where oid = v) <> 'v'
       or coalesce(obj_description(v, 'pg_class'), '') not like 'UpvoteMe schema move:%' then
      raise exception 'UpvoteMe cleanup stopped, nothing dropped: public.% is not the move''s view', t;
    end if;
    if exists (select 1 from pg_rewrite r join pg_depend d
                 on d.classid = 'pg_rewrite'::regclass and d.objid = r.oid and d.refclassid = 'pg_class'::regclass
               where r.ev_class = v and d.refobjid not in (v, base)) then
      raise exception 'UpvoteMe cleanup stopped, nothing dropped: public.% reads more than app_upvoteme.%', t, t;
    end if;
    -- RESTRICT (the default): fails, and drops nothing, if anything depends on the view.
    execute format('drop view public.%I', t);
    dropped := dropped || t;
  end loop;
  raise notice 'UpvoteMe cleanup: dropped % view(s) in public (%)', cardinality(dropped), array_to_string(dropped, ', ');
end
$cleanup$;

commit;

select e.tbl as "name",
  to_regclass(format('app_upvoteme.%I', e.tbl)) is not null as in_app_upvoteme,
  coalesce((select c.relkind::text from pg_class c where c.relnamespace = 'public'::regnamespace and c.relname = e.tbl), 'nothing') as in_public
from unnest(array['Topic', 'Comment', 'Vote', 'Attachment', 'User', 'Account', 'Session', 'VerificationToken']) as e(tbl)
order by e.tbl;
