# Moving UpvoteMe's tables to `app_upvoteme`

Status: **done** (planned on 3 December 2026, released 4 to 6 December on the owner's yes). The eight tables are in `app_upvoteme`, and nothing of UpvoteMe's is left in `public`:

- 4 December: `migrate.sql` moved the eight tables and left the views (Supabase admin run 47359189647; locks in 4 ms on the first try; row counts equal to the pre-check's).
- 5 December: the app version that names `app_upvoteme` was merged (#12, 4641268, 19:06Z) and published.
- 6 December: `cleanup.sql` dropped the eight views (run 47615619163), and the post-check after it passed (run 47615753407).

So old deploys (earlier Deploy Previews, earlier production deploys), which name `public."Topic"` and so on, no longer reach the database. Of the rollback cases below, only "After cleanup" still applies. The sections below are the plan as it was released, kept for the record and for a rollback.

On 4 December the first production pre-check (Supabase admin run 47288489526) said STOP: 8 Data API statements by `anon`, 8 calls, since 1 September; every other row read as this plan expects. Nothing changed. The pre-check was then changed to tell Data API reads that got nothing (a WARN the owner may accept) from any other Data API traffic (still a STOP), and to print what the statements did, as counts. The changed `precheck.sql` was reviewed, pinned and copied into claude-built-apps; the second pre-check gave WARN, which the owner accepted before step 3.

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
| `prisma/migrations/manual/2026-12-03_move_to_app_upvoteme/precheck.sql` | Proves the eight are UpvoteMe's and nothing else uses them; row counts; verdict GO, WARN (partial evidence, the owner decides) or STOP | no (read-only transaction, ends itself after 5 s idle) |
| `.../migrate.sql` | Checks again, takes all eight locks, then creates the schema and moves the tables, turns on row level security, revokes the grants and leaves temporary views in `public`, all in one transaction. Run again, it moves nothing and takes no exclusive lock (unless row level security was turned off on a table in between), but puts back any missing view. | yes |
| `.../postcheck.sql` | check-schema's tests in SQL, plus actual reads as `anon` and `authenticated` that must be refused; verdict PASS or FAIL | no (read-only transaction, ends itself after 5 s idle) |
| `.../cleanup.sql` | Drops the temporary views, and only those; it locks the views, never the tables the new version uses | yes |
| `.../rollback.sql` | Moves everything back to `public` | yes |
| `.../local-test/` | The local test: `run.sh`; a Supabase-like database and seed rows; the app's database calls (`app-check.mjs`); steady traffic while a file runs (`live-check.mjs`); each file run the way the admin workflow runs it (`as-runner.mjs`); a read-only file's connection left open (`linger.mjs`) | local only |
| `prisma/schema.prisma` | `schemas` and `@@schema("app_upvoteme")` | |
| `prisma/migrations/manual/enable_rls.sql` | For a fresh database after `db push`: row level security and revokes in `app_upvoteme` | |

Each SQL file:

- is self-contained and safe to run twice;
- prints only counts and catalogue facts, never a row's content, because the Supabase admin workflow's log is public;
- ends with the rows the operator reads: the workflow prints only returned rows, never a NOTICE;
- if it is read-only (`precheck.sql`, `postcheck.sql`), never commits, and ends its own session after 5 s idle. A runner that kept the connection open would otherwise keep shared locks on the eight tables, and `migrate.sql` or `rollback.sql` would give up on every try;
- keeps a refusal's message well under the 300 characters the workflow shows of an error, and names the first problem only. After a refusal, run `precheck.sql` for the full list.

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
- a policy or a user trigger is on one of the eight. UpvoteMe has neither, so one means someone set the table up for another use, a policy for the Data API, say. Find out whose it is before going on;
- `app_upvoteme` already holds other objects;
- `pg_stat_statements` shows any statement in this database that names `"public"."<one of the eight>"`, run as `anon`, `authenticated`, `service_role` or `authenticator`, which would mean Data API traffic (pre-check only). PostgREST and Prisma both name the schema, so a same-named table in another schema does not count. The one exception, a WARN, is reads by `anon` or `authenticated` that got nothing (below).

The Data API check is the plan's main evidence that no other client uses these tables, so the pre-check also says STOP when it cannot see that traffic (pre-check only):

- `pg_stat_statements` is not installed;
- the running role cannot read other roles' statements: no `pg_read_all_stats`, or some statements show as `<insufficient privilege>`;
- no statement on the eight by the tables' owner has been recorded since the statistics were last reset. The row "statement statistics" gives the reset time. Wait for visits and run the pre-check again.

It says WARN, and the owner decides whether the evidence is enough, when what it sees is partial (pre-check only):

- **The window is short.** The statistics were reset less than 7 days ago, or the reset time is unknown. A client that runs weekly may not show.
- **Entries were evicted.** `pg_stat_statements` has evicted entries since the reset (`dealloc` above 0, when more than `pg_stat_statements.max` distinct statements were seen). Older traffic may be gone, and the reset time does not show it.
- **GraphQL calls.** The Data API roles made GraphQL calls. pg_graphql records them as `graphql.resolve(...)`, which names no table, so they are never in the Data API count. The pre-check counts them separately.
- **Data API reads that got nothing.** Every Data API statement on the eight ran as `anon` or `authenticated`, and together they:
  - read no table or index page (`shared_blks_hit` plus `shared_blks_read` is 0);
  - returned no row beyond PostgREST's one row a call;
  - wrote nothing: no write or lock keyword in their text, and no WAL record.

  Also, row level security is on all eight, with no policy, and neither role is a superuser, has `BYPASSRLS` or has the owner's privileges. With no policy, PostgreSQL plans a read by such a role as `One-Time Filter: false` and reads no page, so whoever sent them got no data, and after the move gets an error instead. PostgREST wraps every request in a query that returns one row, the JSON body, so its row count cannot show an empty body; the page count can, since a read that found table rows read at least one page (tested both ways below).

  Anything else is a STOP, with the reasons in brackets:
  - a statement by `service_role` (its `BYPASSRLS` lets it read every row) or `authenticator`;
  - a write or lock keyword, or a WAL record. A write that row level security refused, such as an `insert`, failed, and pg_stat_statements does not record failed statements;
  - a page read: with `pg_stat_statements.track_planning` on, planning's own catalog reads may count, which fails safe;
  - a row returned, other than PostgREST's one a call. A plain `select` under row level security returns none, but `count(*)` returns one;
  - row level security off on one of the eight now.

  The row "Data API statements, what they did" gives the counts: the roles, reads and writes, how many are in PostgREST's form, calls and rows, pages read, WAL records, how many name each table, and, on PostgreSQL 17, when the first and last entries were first recorded. pg_stat_statements keeps no time of an entry's last call. The row "Data API roles and row level security" gives each role's `BYPASSRLS` and the tables with row level security off.

Two blind spots remain whatever the verdict:

- GraphQL calls are counted, but which tables they read is not known;
- `pg_stat_statements` shows nothing from before its window;
- who sent the Data API statements is not known: their text is not printed (the log is public), and pg_stat_statements keeps no client address.

The second source of evidence is a search of the HintWise repositories (the local clones of every app that uses this Supabase project) for reads of the eight through the Data API with the service-role key: `.from('Topic')` and the like, `/rest/v1/Topic`, and `/graphql/v1`. Do it once before step 2. Today none are known. Only a service-role client could read the tables at all, since row level security gives `anon` and `authenticated` no rows.

It also shows evidence that the rows are UpvoteMe's, as counts:

- the `Account` providers, as counts for `supabase`, `google` and `email` and one count for "other". Any other provider is a STOP, and its name is never printed;
- the shape of the `VerificationToken` identifiers (`Sign-in code ...` rows or addresses);
- sessions, live and expired;
- topics, with the dates of the first one and the last activity;
- the roles that ran statements on the tables, and the roles connected now.

## Release, in order

**No window without tables.** `migrate.sql` leaves a view in `public` for each moved table:

- each view has the same name as its table;
- it is `security_invoker`;
- it has no grants for `anon`, `authenticated` or `service_role`.

The version live today names `"public"."Topic"` and keeps working through these views while the new version builds. The new version names `"app_upvoteme"."Topic"` directly. In the local test, both versions ran at once against the moved tables and passed the repository's smoke tests, and each read what the other wrote. That includes the vote upsert and the sign-in code's `ON CONFLICT DO NOTHING` through the views.

**A pause of up to about a second.** Moving a table needs an exclusive lock on it, so requests that touch the eight tables while `migrate.sql` takes its locks wait. `migrate.sql` takes all eight locks before changing anything, children before parents. That is the order of the app's inserts (a row, then its parent through the foreign key check), but cascading deletes go parent first (Topic, then Comment, Vote and Attachment; User, then Account and Session). So the order alone does not prevent a deadlock: the time limit does. A try waits at most 800 ms for all eight together (or 4/5 of `deadlock_timeout`, if that is less), under PostgreSQL's 1 s deadlock check. Do not raise that limit.

If the 800 ms run out, it lets go of everything and waits 0.1 to 0.5 s, so waiting requests go through. Then it tries again, up to 10 times. Once it has the locks, the move itself takes milliseconds. The worst case is a give-up after about 10 s, with up to ten pauses of up to 0.8 s each for the site, and nothing changed.

So a visitor's request can wait up to 0.8 s, possibly more than once in a run, and then goes on. The migration gives up before PostgreSQL's deadlock check would cancel one of the app's statements. In the local test, `migrate.sql` and `rollback.sql` each ran 15 times under steady writes from four workers, in each of two full runs of `run.sh` (3 December 2026). No app call failed in about 23,000 rounds of nine calls each, and the slowest round took 1.7 s. Every run went through in one file run, `migrate.sql` on try 1 to 3. The round 1 version of `migrate.sql` lost an app statement to a deadlock in 1 of 3 runs under the same load.

In theory one rare case remains: a three-way cycle. An app request already waiting on another app request before the try began would reach its own deadlock check first, and PostgreSQL might cancel it rather than the migration. UpvoteMe's writes are single statements, so this is rarer still. It would fail one request once, and the visitor's retry works. If all 10 tries fail ("no lock on ... 10 tries"), nothing has changed: run the file again. If that happens twice in a row, stop (RC2 below). Pick a quiet hour all the same.

| # | Step | Who | Expect |
|---|---|---|---|
| 0 | A Reviewer approves this branch. The owner says yes to the release. | Reviewer, owner | |
| 1 | Make the SQL runnable. Copy the five files unchanged into claude-built-apps `platform/supabase/ops/upvoteme-schema-move/` and commit them to claude-built-apps main: the Supabase admin workflow's `sql` command runs files from that repository. After the push, compare each file's sha256 with this branch's. The fallback is that the owner pastes each file into the Supabase SQL editor, which runs as `postgres`. | PManager | The five sha256 equal. |
| 2 | Before it, the repository search for service-role reads of the eight (above). Then `precheck.sql` (Supabase admin, `sql`; it is read-only, but `sql` always waits for the owner's approval). | PManager | See RC1 below. Keep the row counts. On STOP, stop here: nothing has changed. On WARN, the owner accepts the named limits in writing, or the release waits. |
| 3 | `migrate.sql` (`sql`, owner's approval). | PManager | First row: `result | moved 8 table(s) now (...); 0 already in app_upvoteme; views created 8; ... owner postgres; locks in N ms on try K`. Then 8 rows `app_upvoteme, N row(s), RLS on, 0 polic(ies), grants {postgres=...}, view in public: yes`. The live site keeps working through the views. On "10 tries", see RC2. |
| 4 | `postcheck.sql` (`sql`), then `check-schema app_upvoteme` (read-only, no approval). | PManager | Three rows to read: `verdict | PASS`; `reads as anon and authenticated | passed: 32 read(s) ..., all refused` (anything else, such as "not run", is a FAIL); `views the move left in public | 8 of 8`. Each table's rows equal step 2's, or higher only by new activity. check-schema passes, with 8 warnings "RLS is on but has no policy" (by design: only the owner uses these tables) and the advisor's matching INFO notes. |
| 5 | Open the pull request from `fix/upvoteme-app-schema` (only now, so that the Deploy Preview runs against the moved tables). Check the preview read-only: `/` 200, `/api/auth/providers` 200, `/api/t/doesnotexist` 404 (that runs a query: a database error would be a 500). | PManager | |
| 6 | Squash-merge: Netlify builds and publishes main, about 2 to 4 minutes. The old version serves through the views until the publish. | PManager | |
| 7 | Live check on upvoteme.hintwise.org: the same read-only requests, and no "does not exist" in the Netlify function log. Optionally the owner votes or comments once. | PManager, owner | |
| 8 | `cleanup.sql` (`sql`, owner's approval), recommended a day after step 6 (see Rollback), then `postcheck.sql` again. | PManager | `result | dropped 8 view(s) in public (...); 8 of 8 tables in app_upvoteme`. Then the post-check: `verdict | PASS`, `passed: 16 read(s)`, `0 of 8`. |

**RC1, what to read in step 2.** First `verdict`. GO goes on. WARN goes on only once the owner has accepted each named limit in writing: a window under 7 days, evicted entries, GraphQL calls, Data API reads that got nothing. STOP stops.

In the release request, tell the owner the pre-check's limits: it cannot say which tables GraphQL calls read or who sent the Data API statements, and it sees nothing from before its window.

These rows carry the plan's assumptions and must read as shown:

- `connection`: `current_user postgres`, which shows the role the workflow runs as;
- every `table` row: `owner postgres, RLS on, 0 polic(ies), 0 trigger(s), columns match`;
- `foreign keys inside the eight | 8`;
- `grantees besides the owner and the Data API roles | none`;
- `statement statistics`: `other roles readable: yes, hidden statements 0`; the reset time at least 7 days back and `evicted entries (dealloc) 0`, each unless the owner accepted that limit under WARN;
- `roles that ran statements on them` lists `postgres` with statements, and `statements on them by the owner` is above 0. Under `track top`, this is the evidence that the app connects as the owner;
- `Data API statements | 0`, unless the owner accepted the Data API reads under WARN. Then `Data API statements, what they did` lists only `anon` and `authenticated` under `roles` and reads `writes or locks 0`, `beyond PostgREST's one a call: 0`, `table or index pages read 0` and `WAL records 0`; and `Data API roles and row level security` reads `both held back by RLS: yes; RLS off on none`;
- `GraphQL statements by Data API roles | 0`, unless the owner accepted that limit under WARN;
- `same names elsewhere | none` (a same-named table elsewhere no longer counts as traffic, but the move's checks treat any object with these names outside `public` as a question to answer first);
- `schema app_upvoteme | does not exist yet`;
- `Account providers`: `other 0`;
- `lock settings`: `deadlock_timeout` (1s by default).

**A STOP that waiting cannot clear.** Examples: an "other" provider, a missing statistics role, Data API statements other than reads that got nothing, a same-named object that turns out to matter, or anything the plan did not foresee. Stop the release, and take the output back to Builder and Reviewer. Never edit a check on release day: the five files are pinned by sha256 at step 1, and a changed file is a new review.

**RC2, a give-up twice in a row.** If `migrate.sql` or `rollback.sql` gives up with "10 tries" twice in a row, stop re-running. Each run costs an approval and about 10 s of pauses. Something holds a lock on the eight for seconds: a long query, a backup, or a session left open. The read-only files end their own sessions after 5 s idle, so it is not them. Ask the owner to look at the dashboard's active connections (or run the pre-check, whose "connections now" row lists them) before trying again.

## Rollback

Since 6 December only the case "After cleanup" applies. The one-off files are no longer runnable from claude-built-apps: pisanuw/claude-built-apps#61 removes `precheck.sql`, `migrate.sql`, `cleanup.sql` and `rollback.sql` from `platform/supabase/ops/upvoteme-schema-move/` (only the read-only `postcheck.sql` stays), because `rollback.sql` alone would now take the site down. A rollback starts from a reviewed copy of the files in this folder with new sha256 pins, as the move did. Before relying on "no gap": `migrate.sql` refuses when any function in the database has a quoted `"User"` or `"Session"` in its text (its dependency test matches any schema), and `rollback.sql` can wait about twice its 800 ms budget on a try while the views are present (it locks each view, which also locks its table, then the table); fix both in the copy first.

`rollback.sql` drops the move's views if they are there and moves the eight tables back to `public` (again `SET SCHEMA`, no copy). It drops `app_upvoteme` if it is then empty. Like `migrate.sql`, it takes its locks first, child tables first and each view before its table, within 800 ms a try, up to 10 tries.

Row level security stays on. The tables keep only their owner's grants: the grants `anon`, `authenticated` and `service_role` had before are not restored, because the app never used them and, with deny-all row level security, they returned no rows. A second run changes nothing. Its first row reads `result | moved 8 table(s) back to public (...); dropped N view(s); schema app_upvoteme dropped`.

- **After step 3, before the merge.** Run `rollback.sql` and close the pull request. The live version works throughout: first through the views, then on the tables.
- **After the merge, before cleanup.** First make the previous version live again: in Netlify, publish the previous production deploy (instant), or merge a revert (a build of 2 to 4 minutes). It works through the views. Then run `rollback.sql`. There is no gap. Revert the change on main if Netlify's previous deploy was used, so the next deploy does not bring `app_upvoteme` back.
- **After cleanup.** First run `migrate.sql` again. It moves nothing and takes no exclusive lock (unless row level security was turned off on a table in between), and it recreates the eight views: `result | moved 0 table(s) now; 8 already in app_upvoteme; views created 8`. Then go on as in the case before: publish the previous deploy, then `rollback.sql`. There is no gap. Skipping the `migrate.sql` run leaves a gap between `rollback.sql` and the publish (the new version fails): under a minute with Netlify's "Publish deploy", 2 to 4 minutes with a revert build.

## Afterwards

- `npm run prisma:push` now touches `app_upvoteme` only. Prisma creates new tables with row level security off, so a change that adds a table also adds it to `prisma/migrations/manual/enable_rls.sql` and runs that file in the same release. `src/__tests__/enable-rls.test.ts` fails when a model in `prisma/schema.prisma` has no row level security statement or no revoke in `enable_rls.sql`. Run `postcheck.sql` after any schema change too: it reports a table without row level security.
- Never run `expose-schema app_upvoteme`. The app does not use the Data API.
- The platform's account deletion (`platform.delete_hintwise_data`) acts on columns in `app_%` schemas that have a foreign key to `auth.users`. UpvoteMe has none (its users are NextAuth users), so the move changes nothing there.

## What the owner approves

1. The release itself (T3): this migration on production data, and UpvoteMe's deploy.
2. The commit of the five SQL files to claude-built-apps main (step 1), made by PManager and checked by sha256 after the push.
3. Each Supabase admin `sql` run: the pre-check, the migration, the post-check and the cleanup. In a rollback, `migrate.sql` again (after cleanup only) and `rollback.sql`.
4. Opening the pull request (a paid Deploy Preview) and the merge (a paid production deploy).
5. In a rollback, the production deploy that brings the previous version back: publishing the previous Netlify deploy, or merging a revert.
6. When to run `cleanup.sql`: a day after the deploy is recommended.

## Tested locally, and not

Tested on a throwaway local PostgreSQL 16 shaped like the Supabase project:

- the roles: `postgres` without superuser but with `BYPASSRLS`, `anon`, `authenticated` and `service_role`;
- the default grants in `public`, `pg_stat_statements` and the realtime publication;
- other apps' tables in `public` and in another schema;
- UpvoteMe's tables created by `prisma db push` from the schema before the move, with made-up rows.

`local-test/run.sh` runs the files as the Supabase admin workflow does (`as-runner.mjs`: the whole file as one query, only the returned rows shown, errors cut at 300 characters). Each expected row is its own check, and any unexpected result stops it.

- `precheck.sql` gives WARN with one limit only: "statistics cover 0 day(s) ...; 7 wanted", since local statistics are minutes old. GO itself (a week of statistics) cannot be shown locally. `same names elsewhere | none` and `schema app_upvoteme | does not exist yet` are as expected.
- `precheck.sql` says STOP:
  - right after a statistics reset ("no statement on the eight by postgres recorded since ...");
  - after `anon` ran `count(*)` on `public."Topic"`: "1 Data API statement(s) used them (1 row(s) returned)", since `count(*)` returns a row even when it sees none;
  - without `pg_read_all_stats` ("could not read"; "cannot read other roles' statements").

  It goes back to the window-only WARN once the app has run and the role is back.
- `precheck.sql` does not count an `anon` read of another schema's `wcv."Session"` (Data API statements 0, the table listed under "same names elsewhere").
- `precheck.sql` says WARN for one `anon` GraphQL call ("1 GraphQL statement(s) by Data API roles").
- Data API statements on the eight, each set after a statistics reset and the app's traffic (4 December 2026):
  - WARN, "2 Data API read(s) by anon or authenticated that read no table or index page ...", for a plain `select *` as `anon` (0 rows) and a read in PostgREST's form as `authenticated` (1 row, the JSON body), with 0 pages read and 0 WAL records;
  - STOP, "1 table or index page(s) read; 2 row(s) returned", when `anon` then read `Topic`'s rows while its row level security was off (on again before the check);
  - STOP, "4 table or index page(s) read", for the same in PostgREST's form, whose row count is still one;
  - STOP, "1 with a write or lock keyword", for an `anon` `update` that changed no row and wrote no WAL;
  - STOP, "1 by service_role or authenticator ...", for a `service_role` read that returned no row and read no page;
  - STOP, "RLS off on Session", for an `anon` read that got nothing while `Session`'s row level security was off at the time of the check.
- By hand, on the same cluster restarted with `pg_stat_statements.max = 100`, 300 distinct statements evicted 24 entries. The pre-check then said WARN, "24 statement entr(ies) evicted since the reset", and the owner's statements on the eight had dropped from 27 to 3. That is the case the WARN exists for.
- By hand, on a copy of the test database (4 December 2026):
  - PostgreSQL 17's `stats_since`, simulated by a view that adds the column: the row "Data API statements, what they did" ends "entries first recorded <time> to <time>", and the verdict is the same WARN;
  - with `pg_stat_statements.track_planning = on`, the same two reads that got nothing counted 165 pages, which are planning's catalog reads. The pre-check said STOP, "(165 table or index page(s) read, planning's included (track_planning on))". If production has `track_planning` on, Data API reads can never be this WARN; the row shows the setting.
- `migrate.sql` refuses, changes nothing, and names the problem in 93 to 136 characters, when:
  - a function elsewhere names a table;
  - another app's table has a foreign key to `User`;
  - a column type differs;
  - another role has a grant;
  - a policy is on `Topic`;
  - a trigger is on `Vote`;
  - a lock is held through all 10 tries.

  The pre-check says STOP for the grant, the policy and the trigger too.
- **Under steady traffic** (`live-check.mjs`: four workers through the old client, one pool kept open), 15 runs each of `migrate.sql` and `rollback.sql`, and one of `cleanup.sql` under the new client. No app call failed (17,449 rounds in the last run, slowest 848 ms), and every run went through, `migrate.sql` on try 1 or 2.
- `migrate.sql` moves the 8 tables while a connection that ran `precheck.sql` stays open (`linger.mjs`). That session ends itself after 5 s idle and lets go of its shared locks, and `migrate.sql` gets its locks on a later try. Its first row reads `result | moved 8 table(s) now ...`. Without the timeout, the round 2 review saw every try fail.
- A second run, while the app holds a write transaction open, moves 0, says "no lock needed" and returns at once.
- `postcheck.sql`:
  - gives PASS, with 32 reads refused;
  - gives FAIL on a deliberate table grant to `anon`;
  - stops with "postcheck.sql FAIL: anon can read ..." when `anon` also has usage on the schema;
  - gives FAIL with "not run: postgres may not SET ROLE anon" when `postgres` may not switch to `anon`.
- Between the migration and the deploy, the clients before and after the change both work.
- `cleanup.sql` drops the views under traffic from the new version, and again (in the final pass) while the new version holds write locks on two tables: it returns at once, because it locks only the views. After it, only the new client works.
- **Rollback after cleanup without a gap:** `migrate.sql` again recreates the 8 views, and the old client works again. Then `rollback.sql` moves the tables back and `precheck.sql` gives GO with the same counts.
- `rollback.sql` also works with the views present, while a connection that ran `postcheck.sql` stays open (that session ends itself), and a second run is a no-op.
- After the final migration, `prisma migrate diff` from the moved database to the new `schema.prisma` is empty.
- The row counts end as they started (Account 2, Attachment 2, Comment 5, Session 2, Topic 2, User 3, VerificationToken 2, Vote 6). The other apps' tables and rows are unchanged throughout.

Separately, the production build of this branch ran against the moved tables and passed the 9 smoke tests, a comment and votes. The build of main ran at the same time through the views and passed them too.

Not tested:

- production, which nobody in this workflow can read;
- PostgreSQL 17, which production runs (local is 16), including MAINTAIN, which the checks cover by reading `relacl` rather than a list of privileges, and `stats_since`, only simulated;
- PostgREST itself. The pre-check knows its form (`WITH pgrst_source AS (...) ... _postgrest_t`) from its known behaviour, and the test sends that form by hand. A request in another form counts as a plain statement, whose one row is a STOP (fail safe);
- the Supabase Management API itself. `as-runner.mjs` sends each file the way `runFile` does, but which role the API runs as, and that it returns the last statement's rows, only the first real run (the read-only pre-check) shows;
- real traffic: the local load is far heavier than UpvoteMe's, but it is not production's mix;
- Supavisor;
- Netlify's real build and publish timing;
- Supabase's security advisor;
- the `pg_cron` branch of the checks (no `pg_cron` locally);
- what the pre-check will find in production.
