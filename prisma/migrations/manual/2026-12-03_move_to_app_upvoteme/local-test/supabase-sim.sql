-- Local test only: a throwaway database shaped like the shared Supabase project
-- where it matters for the move. Run as a superuser (run.sh connects as
-- supabase_admin) on a scratch database. Never run against a real project.
--
-- Supabase's roles, as on a hosted project: postgres is not a superuser but
-- has BYPASSRLS and is a member of anon, authenticated and service_role;
-- anon and authenticated are the Data API's roles; tables created in public
-- get grants for all three through default privileges.

create schema if not exists auth;
create table if not exists auth.users (id uuid primary key, email text);
create or replace function auth.uid() returns uuid language sql stable
  as $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
grant usage on schema auth to postgres, anon, authenticated, service_role;
grant all on auth.users to postgres;

create schema if not exists extensions;
create extension if not exists pg_stat_statements with schema extensions;
grant usage on schema extensions to postgres, anon, authenticated, service_role;
grant pg_read_all_stats to postgres;

grant usage, create on schema public to postgres;
grant usage on schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables to postgres, anon, authenticated, service_role;
alter default privileges for role postgres in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges for role postgres in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges for role postgres in schema public grant all on functions to anon, authenticated, service_role;

do $$ begin
  if not exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    create publication supabase_realtime;
  end if;
end $$;
