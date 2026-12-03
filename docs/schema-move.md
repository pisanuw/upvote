# Moving UpvoteMe's tables to `app_upvoteme`

Status: planned on 3 December 2026, not released. Releasing it is a migration on production data and a deploy (T3): it needs the owner's yes, and PManager runs it.

## Why

UpvoteMe's eight tables (`Topic`, `Comment`, `Vote`, `Attachment`, `User`, `Account`, `Session`, `VerificationToken`) live in the `public` schema of the shared HintWise Supabase project, next to other apps' tables. The platform rule (claude-built-apps `docs/platform.md`, section 1) is one schema per app, `app_<slug>`, with row level security on every table, and no app in `public`. Generic names such as `User` and `Session` in `public` also invite a clash with the next app that wants them.

## What changes

**Database.** The eight tables move from `public` to a new schema `app_upvoteme` with `ALTER TABLE ... SET SCHEMA`. The rows, indexes, constraints, foreign keys and row types go with each table: nothing is copied. The tables have no enum types and no sequences (ids are cuids), so there is nothing else to move. Row level security stays on, with no policy. All grants to `anon`, `authenticated`, `service_role` and `PUBLIC` are revoked, none of them gets usage on the schema, and the schema is never added to the Data API's list. Only the tables' owner, `postgres`, reaches them.

**App.** `prisma/schema.prisma` lists `schemas = ["app_upvoteme"]` and puts `@@schema("app_upvoteme")` on each model. Nothing in `src/` changes, and `DATABASE_URL` in Netlify stays as it is. Prisma 7.10.1 supports this without a preview flag, and its generated SQL then names `"app_upvoteme"."Topic"` and so on (it named `"public"."Topic"` before).

I chose this over the two alternatives:

- `new PrismaPg(pool, { schema: "app_upvoteme" })` changes only the app's queries;
- `?schema=` on the URL has no effect at all with the pg driver adapter.

With the schema in `schema.prisma`, `prisma db push` and `prisma migrate diff` look only at `app_upvoteme`. Before this change, a `db push` against the shared project would have offered to drop every other app's table in `public`. Tested: with the new schema, `db push` on a database whose `public` already holds another app's `User` table created `app_upvoteme.*` and left that table alone.

## How the app reaches the database

I verified this from the code:

- **One client.** `src/lib/prisma.ts` opens a `pg` Pool on `DATABASE_URL` (with `sslmode` stripped) and passes it to `PrismaPg` and `PrismaClient`. NextAuth's Prisma adapter uses the same client.
- **No raw SQL.** There is no `$queryRaw` or `$executeRaw` anywhere, so no SQL names a table without its schema.
- **No Data API.** No code reads a table through the Data API (PostgREST). `@supabase/supabase-js` is used only for Storage (attachments, with the service-role key). `src/lib/supabase-auth.ts` is an OAuth provider for sign-in and touches no table.
- **The role.** The database role is the user in `DATABASE_URL`. `.env.example` shows `postgres.<project ref>` on the Supavisor pooler, port 5432 (session mode), which is the role `postgres`. BRIEFING.md (23 June 2026) records the same: the backend uses the Prisma `postgres` owner role. `prisma db push` created the tables as `postgres`, so `postgres` owns them.
- **No RLS for that role.** `postgres` is not held back by row level security, for two reasons:
  - it owns the tables, and their row level security is not forced;
  - on Supabase it also has `BYPASSRLS`.

  The pre-check prints the owner of each table, the forced flag and the role's attributes. It stops if any role other than the owner and the Data API roles has a grant on a table, because that would mean the app might connect as another role.

If the pre-check ever shows that the app connects as a role R that neither owns the tables nor has `BYPASSRLS`, `migrate.sql` needs three more statements before `commit`, and owner `postgres` alone is not enough:

1. `grant usage on schema app_upvoteme to R`;
2. `grant select, insert, update, delete on all tables in schema app_upvoteme to R`;
3. per table, `create policy upvoteme_server on app_upvoteme."Topic" for all to R using (true) with check (true)`, or `alter role R bypassrls`.

Today's evidence says this is not needed.

## Files

| File | What | Writes? |
|---|---|---|
| `prisma/migrations/manual/2026-12-03_move_to_app_upvoteme/precheck.sql` | Proves the eight are UpvoteMe's and nothing else uses them; row counts; verdict GO or STOP | no (read-only transaction) |
| `.../migrate.sql` | Checks again, then creates the schema and moves the tables, turns on row level security, revokes the grants and leaves temporary views in `public`, all in one transaction | yes |
| `.../postcheck.sql` | check-schema's tests in SQL, plus actual reads as `anon` and `authenticated` that must be refused; verdict PASS or FAIL | no (read-only transaction) |
| `.../cleanup.sql` | Drops the temporary views, and only those | yes |
| `.../rollback.sql` | Moves everything back to `public` | yes |
| `.../local-test/` | The local test: `run.sh`, a Supabase-like database, seed rows, the app's database calls | local only |
| `prisma/schema.prisma` | `schemas` and `@@schema("app_upvoteme")` | |
| `prisma/migrations/manual/enable_rls.sql` | For a fresh database after `db push`: row level security and revokes in `app_upvoteme` | |

Each SQL file is self-contained, is safe to run twice, and prints only counts and catalogue facts, never a row's content. The Supabase admin workflow's log is public.

### What the pre-check proves

It stops (verdict STOP, and `migrate.sql` refuses with the same reasons) if any of these holds:

- fewer than eight of the names are ordinary tables in `public`;
- an expected column is missing or of another type (names, types and nullability from `prisma/schema.prisma`; extra columns are listed, not refused);
- the tables have more than one owner;
- a role other than the owner and the Data API roles has a grant;
- a foreign key crosses between the eight and anything else;
- any view, rule, policy, trigger, default or other object outside the eight depends on them;
- any function anywhere names them (`"Topic"` and the others are mixed case, so only quoted names can refer to them);
- any `pg_cron` job names them;
- `app_upvoteme` already holds other objects;
- `pg_stat_statements` shows any statement on them run as `anon`, `authenticated`, `service_role` or `authenticator`, which would mean Data API traffic.

It also shows evidence that the rows are UpvoteMe's, as counts:

- the `Account` providers, which should be `supabase`, `google` or `email`; any other provider is a STOP;
- the shape of the `VerificationToken` identifiers (`Sign-in code ...` rows or addresses);
- sessions, live and expired;
- topics, with the dates of the first one and the last activity;
- the roles that ran statements on the tables, and the roles connected now.

## Release, in order

There is no outage. `migrate.sql` leaves a view in `public` for each moved table:

- each view has the same name as its table;
- it is `security_invoker`;
- it has no grants for `anon`, `authenticated` or `service_role`.

The version live today names `"public"."Topic"` and keeps working through these views while the new version builds. The new version names `"app_upvoteme"."Topic"` directly. In the local test, both versions ran at once against the moved tables and passed the repository's smoke tests, and each read what the other wrote. That includes the vote upsert and the sign-in code's `ON CONFLICT DO NOTHING` through the views.

The only pause is inside `migrate.sql`: `ALTER TABLE ... SET SCHEMA` takes a short exclusive lock on each table, for milliseconds. A request that arrives in that instant waits. The migration waits at most 5 seconds for a lock (`lock_timeout`). If it gives up, nothing has changed, and it can run again.

| # | Step | Who | Expect |
|---|---|---|---|
| 0 | A Reviewer approves this branch. The owner says yes to the release. | Reviewer, owner | |
| 1 | Make the SQL runnable: copy the five files unchanged (same sha256 as this branch) into claude-built-apps `platform/supabase/ops/upvoteme-schema-move/`, because the Supabase admin workflow's `sql` command runs files from that repository. Or the owner pastes each file into the Supabase SQL editor, which runs as `postgres`. | PManager | |
| 2 | `precheck.sql` (Supabase admin, `sql`; it is read-only, but `sql` always waits for the owner's approval). | PManager | Verdict GO. Keep the row counts. On STOP, stop here: nothing has changed. |
| 3 | `migrate.sql` (`sql`, owner's approval). | PManager | "moved 8 table(s) ... owner postgres", and the 8 tables in `app_upvoteme` with `view_in_public` true. The live site keeps working through the views. |
| 4 | `postcheck.sql` (`sql`), then `check-schema app_upvoteme` (read-only, no approval). | PManager | Verdict PASS, with the rows equal to step 2's or higher only by new activity. check-schema passes, with 8 warnings "RLS is on but has no policy" (by design: only the owner uses these tables) and the advisor's matching INFO notes. |
| 5 | Open the pull request from `fix/upvoteme-app-schema` (only now, so that the Deploy Preview runs against the moved tables). Check the preview read-only: `/` 200, `/api/auth/providers` 200, `/api/t/doesnotexist` 404 (that runs a query: a database error would be a 500). | PManager | |
| 6 | Squash-merge: Netlify builds and publishes main, about 2 to 4 minutes. The old version serves through the views until the publish. | PManager | |
| 7 | Live check on upvoteme.hintwise.org: the same read-only requests, and no "does not exist" in the Netlify function log. Optionally the owner votes or comments once. | PManager, owner | |
| 8 | `cleanup.sql` (`sql`, owner's approval), recommended a day after step 6 (see Rollback), then `postcheck.sql` again. | PManager | "dropped 8 view(s)", verdict PASS, "0 of 8" views. |

## Rollback

`rollback.sql` drops the move's views if they are there and moves the eight tables back to `public` (again `SET SCHEMA`, no copy). It drops `app_upvoteme` if it is then empty. Row level security stays on. The tables keep only their owner's grants: the grants `anon`, `authenticated` and `service_role` had before are not restored, because the app never used them and, with deny-all row level security, they returned no rows. A second run changes nothing.

- **After step 3, before the merge.** Run `rollback.sql` and close the pull request. The live version works throughout: first through the views, then on the tables.
- **After the merge, before cleanup.** First make the previous version live again: in Netlify, publish the previous production deploy (instant), or merge a revert (a build of 2 to 4 minutes). It works through the views. Then run `rollback.sql`. There is no outage. Revert the change on main if Netlify's previous deploy was used, so the next deploy does not bring `app_upvoteme` back.
- **After cleanup.** Run `rollback.sql`, then publish the previous production deploy, back to back. The new version fails between the two: under a minute with Netlify's "Publish deploy", 2 to 4 minutes with a revert build. This is why cleanup waits a day. If the owner wants a notice for that minute, a banner could say: "UpvoteMe is being updated and will be back in a minute."

## Afterwards

- `npm run prisma:push` now touches `app_upvoteme` only. Prisma creates new tables with row level security off, so a change that adds a table also adds it to `prisma/migrations/manual/enable_rls.sql` and runs that file in the same release.
- Never run `expose-schema app_upvoteme`. The app does not use the Data API.
- The platform's account deletion (`platform.delete_hintwise_data`) acts on columns in `app_%` schemas that have a foreign key to `auth.users`. UpvoteMe has none (its users are NextAuth users), so the move changes nothing there.

## What the owner approves

1. The release itself (T3): this migration on production data, and UpvoteMe's deploy.
2. Each Supabase admin `sql` run: the pre-check, the migration, the post-check and the cleanup, plus `rollback.sql` if it comes to that.
3. Opening the pull request (a paid Deploy Preview) and the merge (a paid production deploy).
4. When to run `cleanup.sql`: a day after the deploy is recommended.

## Tested locally, and not

Tested on a throwaway local PostgreSQL 16 shaped like the Supabase project:

- the roles: `postgres` without superuser but with `BYPASSRLS`, `anon`, `authenticated` and `service_role`;
- the default grants in `public`, `pg_stat_statements` and the realtime publication;
- other apps' tables in `public` and in another schema;
- UpvoteMe's tables created by `prisma db push` from the schema before the move, with made-up rows.

`local-test/run.sh` runs the whole sequence:

- `precheck.sql` gives GO.
- `migrate.sql` refuses, and changes nothing, when:
  - a function elsewhere names a table;
  - another app's table has a foreign key to `User`;
  - a column type differs;
  - another role has a grant;
  - the live app holds a lock for more than 5 seconds.
- `migrate.sql` moves the 8 tables, and a second run moves 0.
- `postcheck.sql` gives PASS. Its reads as `anon` and `authenticated` are refused, and a deliberate grant to `anon` makes it fail.
- Between the migration and the deploy, the clients before and after the change both work.
- `cleanup.sql` drops the views. After it, only the new client works.
- `rollback.sql` works after cleanup, and before cleanup with the views present. After it, `precheck.sql` gives GO again with the same counts.
- After the final migration, `prisma migrate diff` from the moved database to the new `schema.prisma` is empty.
- The other apps' tables and rows are unchanged throughout.

Separately, the production build of this branch ran against the moved tables and passed the 9 smoke tests, a comment and votes. The build of main ran at the same time through the views and passed them too.

Not tested:

- production, which nobody in this workflow can read;
- PostgreSQL 17, which production runs (local is 16);
- the Supabase Management API's handling of these files: multi-statement text with `begin`/`commit` and `DO` blocks, which role it runs as, and that it returns the last statement's rows;
- Supavisor;
- Netlify's real build and publish timing;
- Supabase's security advisor;
- the `pg_cron` branch of the checks (no `pg_cron` locally);
- what the pre-check will find in production.
