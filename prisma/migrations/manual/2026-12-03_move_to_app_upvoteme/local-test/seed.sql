-- Local test only: the state before the move. Run as postgres after
-- `prisma db push` created UpvoteMe's eight tables in public (run.sh). Adds
-- the deny-all row level security the live tables have
-- (prisma/migrations/manual/enable_rls.sql, applied unqualified in 2026),
-- other apps' objects in the same database, and made-up rows.

alter table public."Topic"             enable row level security;
alter table public."Comment"           enable row level security;
alter table public."Vote"              enable row level security;
alter table public."Attachment"        enable row level security;
alter table public."User"              enable row level security;
alter table public."Account"           enable row level security;
alter table public."Session"           enable row level security;
alter table public."VerificationToken" enable row level security;

-- Other apps in the same project: a quiz app in public, a key-value table,
-- and a community app in its own schema. The move must leave them alone.
create table public.profiles (id uuid primary key references auth.users on delete cascade, display_name text);
create table public.quizzes (id bigint generated always as identity primary key, title text not null);
create table public.chess_kv (k text primary key, v jsonb);
create or replace function public.handle_new_user() returns trigger language plpgsql security definer
  set search_path = '' as $$
begin
  insert into public.profiles (id) values (new.id);
  return new;
end $$;
create schema wcv;
create table wcv.posts (id bigint generated always as identity primary key, body text);

insert into auth.users (id, email) values ('00000000-0000-4000-8000-000000000001', 'quiz@example.com');
insert into public.profiles (id, display_name) values ('00000000-0000-4000-8000-000000000001', 'Quiz person');
insert into public.quizzes (title) values ('Capitals'), ('Rivers');
insert into public.chess_kv (k, v) values ('game:1', '{"moves": 12}');
insert into wcv.posts (body) values ('Hello neighbours');

-- UpvoteMe's rows (made up).
insert into public."User" (id, name, email, "emailVerified") values
  ('u1', 'Alice', 'alice@example.com', now()),
  ('u2', 'Bob', 'bob@example.com', null),
  ('u3', null, 'carol@example.com', now());
insert into public."Account" ("userId", type, provider, "providerAccountId") values
  ('u1', 'oauth', 'supabase', 'sb-1'),
  ('u2', 'oauth', 'google', 'g-2');
insert into public."Session" ("sessionToken", "userId", expires) values
  ('sess-1', 'u1', now() + interval '20 days'),
  ('sess-2', 'u2', now() - interval '1 day');
insert into public."VerificationToken" (identifier, token, expires) values
  ('Sign-in code alice@example.com b1', 'tok-1', now() + interval '10 minutes'),
  ('carol@example.com', repeat('ab', 32), now() + interval '1 day');
insert into public."Topic" (id, title, "shortCode", "adminCode", "adminOwnerUserId", "updatedAt") values
  ('t1', 'Lunch options', 'short1', 'admin1', 'u1', now()),
  ('t2', 'Retro topics', 'short2', 'admin2', null, now());
insert into public."Comment" (id, "topicId", "parentId", "authorName", body, "updatedAt") values
  ('c1', 't1', null, 'Alice', 'Tacos', now()),
  ('c2', 't1', null, 'Bob', 'Pho', now()),
  ('c3', 't1', 'c1', 'Carol', 'Yes, tacos', now()),
  ('c4', 't2', null, 'Dan', 'Deploys', now()),
  ('c5', 't2', null, 'Eve', 'Tests', now());
insert into public."Vote" (id, "commentId", "voterKey", "voterUserId", value, "updatedAt") values
  ('v1', 'c1', 'k1', 'u1', 1, now()),
  ('v2', 'c1', 'k2', 'u2', 1, now()),
  ('v3', 'c2', 'k1', 'u1', -1, now()),
  ('v4', 'c3', 'k3', null, 1, now()),
  ('v5', 'c4', 'k1', 'u1', 1, now()),
  ('v6', 'c5', 'k4', null, 1, now());
insert into public."Attachment" (id, "commentId", "fileName", "mimeType", "sizeBytes", "storageBucket", "storagePath") values
  ('a1', 'c1', 'menu.pdf', 'application/pdf', 1200, 'upvoteme-files', 't1/c1/menu.pdf'),
  ('a2', 'c4', 'notes.txt', 'text/plain', 300, 'upvoteme-files', 't2/c4/notes.txt');
