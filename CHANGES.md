# Changes

Format: `YYYY-MM-DD [type] description` (max 200 chars). Types: decision, plan, doc, scope, code, note.

2026-06-10 [note] Initialized.

2026-06-10 [decision] Secret-hygiene audit: gitleaks history clean, no plaintext secrets. Untracked .env.local, tightened .gitignore. Kept .env.asc (RSA4096 ciphertext, key secure) per owner; no rotation/purge.

2026-06-10 [code] Added .githooks/pre-commit (gitleaks protect --staged) and set core.hooksPath=.githooks.

2026-06-10 [code] Fail-closed audit F2: constant-time secret compare via new src/lib/safe-equal.ts for CRON_SECRET (cron cleanup) and SUPERADMIN_SECRET (superadmin route + page). Tests added.

2026-06-10 [code] Fail-closed audit F5: rate-limit.ts comment corrected (NOT effective on serverless) and added expired-entry eviction + MAX_ENTRIES cap to bound memory. Eviction test added.

2026-06-10 [note] Fail-closed audit: no SSRF, no crypto fallbacks, auth.ts fail-closed. Email-notify catch now logs. Pre-existing: react-markdown not installed (1 test suite + tsc errors).

2026-06-10 [decision] Security upgrade: next 16.2.4->16.2.9 (+eslint-config-next), fast-uri override ^3.1.2. Clears both high advisories. Verified: tsc, 93 tests, next build, lint all pass.

2026-06-10 [note] Remaining audit items all moderate/low with fixAvailable=false (no safe fix): postcss/next moderate, next-auth (needs v5 major), nodemailer (no patch; vectors not user-controlled), dev-only Prisma tooling. Deferred.

2026-06-10 [code] CI gates (was NO CI): added .github/workflows/ci.yml (push+PR) running npm ci/lint/typecheck/test/build, added typecheck script, README badge. Build uses dummy env (data routes dynamic).

2026-06-10 [note] CI gate verified fail-closed locally: an injected failing test made npm test exit 1; removed -> exit 0. GitHub red-X-on-PR demo pending first push.

2026-06-10 [note] CI verified on GitHub: main run green; demo PR #2 with a failing test showed red X, then closed/branch deleted.

2026-06-10 [decision] Presentation audit: added MIT LICENSE (+package.json license), README what/status/run block + license/contributing sections, GitHub description/topics/homepage set. README claims verified true.

2026-06-10 [code] Adopted Conventional Commits: documented in AGENTS.md, added .githooks/commit-msg enforcement. Single squashed Initial commit noted (not rewritten); future work incremental.

2026-06-10 [code] Fresh-clone test found npm install failing: postinstall prisma generate threw on unset DATABASE_URL. Fixed prisma.config.ts to read env tolerantly (url: process.env.DATABASE_URL ?? "").

2026-06-10 [note] react-markdown/remark/rehype were declared in package.json but node_modules was out of sync; npm install synced them, fixing the markdown test suite (now 93 tests). No tracked change.

2026-06-10 [note] Session pushed 4 commits to origin/main; 2 commits (docs license/README, fix prisma config) committed locally and left for owner to push.

2026-06-23 [note] Supabase RLS advisory (rls_disabled_in_public) triage: UpvoteMe's 8 tables ALREADY have RLS enabled (deny-all; Prisma owner + service-role bypass). No _prisma_migrations table. Not the source.

2026-06-23 [scope] Found Supabase DB is SHARED: public schema also holds a 2nd app's ~19 tables (learning/tutoring platform). DB-wide ops affect that app; scope DB changes to UpvoteMe's 8 tables.

2026-06-23 [note] Advisory targets other app's 8 RLS-off tables: graded_events,judge_samples,mastery_attempts,path_events,session_summaries,student_paths,tracks,turn_events. Full anon CRUD grants = live exposure.

2026-06-23 [note] Read-only probe: all public tables grant anon/authenticated full CRUD, 0 policies anywhere, other app has 11 deny-all RLS tables -> backend-only; deny-all RLS on the 8 is the correct fix.

2026-06-23 [decision] Made NO DB changes (read-only only). Recommended owner apply deny-all RLS to the 8 other-app tables in THAT app's project (not UpvoteMe repo). Awaiting go-ahead.

2026-11-10 [code] netlify.toml 301s upvoteme.netlify.app to upvoteme.hintwise.org, the primary address since 9 Nov (NEXTAUTH_URL), so sign-in stays on one host.

2026-11-10 [code] Google sign-in via shared Supabase: NextAuth provider `supabase` (PKCE, auth.hintwise.org), users linked by verified email, no tokens stored; direct Google kept as rollback.

2026-11-10 [code] Google buttons follow Google's branding guidelines: Google's G (sha256-checked), light theme, Google's text; icon-only in the header on phones; email button equally prominent.
2026-11-10 [code] Shared HintWise footer in the root layout: footerHtml('upvoteme') from claude-built-apps scripts/site-footer.mjs, sha256-checked; owner's yes.
2026-11-11 [code] Footer copy updated to the HintWise icon version (claude-built-apps 2e17481).
2026-11-14 [code] Node 24 for the Netlify build and CI (was 20, end of life); actions/checkout and setup-node v4 to v7. Lint, typecheck, tests and build pass on Node 24; owner yes.
2026-11-17 [code] HintWise first-party analytics (hw-events.js, sha256-checked, data-app upvoteme) in the root layout's <head>; not on /t/ and /a/ pages, whose codes the script's id masking often misses; events topic_created, sign_in_started. Branch analytics, not deployed.
2026-11-17 [code] Analytics also on /t/ and /a/ pages: hw-events.js updated (data-mask support), tag carries data-mask="/t/ /a/" so codes are sent as :id; exclusion removed.
2026-11-19 [code] Security updates from the weekly audit: next and eslint-config-next 16.4.6, next-auth 4.24.15, in-range npm audit fix (prisma 7.10.1 and others), nodemailer 7 to 10.6.0 with an override for next-auth's ^7 peer (D-1: a magic-link address reaches nodemailer's quadratic address parser); npm audit --omit=dev 20 to 0.
2026-11-20 [code] Magic link without the popup: a /signin page (Google, an email form, ?error= in words); same-site callbackUrl only; the top bar and topic box link there and return to the page.
2026-11-20 [code] Sign-in by email sends a 6-digit code, not a link (mail scanners use links up): 10 min, 5 tries, only in the asking browser; per-address, per-IP and known-browser limits.
2026-11-20 [code] UpvoteMe uses the footer's system font stack for all text instead of Space Grotesk; no web font loads for text. IBM Plex Mono stays for codes.
2026-11-20 [code] The new-comment email goes to ADMIN_EMAIL (falls back to AUTH_SMTP_FROM), so the sender can become a no-reply @hintwise.org address; notifyTopicOwner renamed notifySiteOwner.
2026-11-20 [code] netlify.toml skips AUTH_SMTP_USER in the secret scan: the SMTP user name is an ordinary word the sign-in code uses, and it stopped the deploy preview of #8.
2026-11-23 [code] Analytics brought onto main (sign-in page and code): sign_in_started from every Google button and the email code form; README lists everything the script sends.
2026-11-26 [code] Analytics mask also lists the percent-encoded prefixes /%74/ /%61/ /%54/ /%41/; hw-events.js unchanged.
2026-11-26 [code] effect 3.20.0 to 3.22.5 by an npm override (GHSA-7589-6fvf-x4pw, via prisma 7.10.1 > @prisma/config, which pins 3.20.0); npm audit --omit=dev 3 high to 0.
2026-11-26 [doc] README: a visitor-id salt is deleted once the first visit of a later UTC day is counted, not when its day is over.
2026-11-26 [code] Analytics: load the tag only on canonical paths and never on the not-found page (public/hw-loader.js); the encoded mask entries are dropped again.
2026-11-26 [code] Analytics: in-app targets are canonical too (safeCallbackUrl collapses //, else /; one rule in src/lib/canonical-path.ts, checked against the loader).
2026-12-03 [code] hw-events.js is the platform copy sha256 60a5d0f1: canonical path before data-mask, any-case masks, so /T/ /A/ go out as /t/:id /a/:id; hw-loader.js unchanged, still needed.
2026-12-03 [code] cross-spawn 7.0.6 to 7.1.2 by an npm override (GHSA-ghv9-86vm-4v8m, via prisma > @prisma/dev > foreground-child); npm audit --omit=dev 1 to 0.
2026-12-03 [plan] Schema move to app_upvoteme planned: SQL to check, move, recheck, clean up and roll back; Prisma @@schema; docs/schema-move.md. Released only on the owner's yes.
2026-12-03 [plan] Schema move after review: locks first (child first, 800 ms a try, 10 tries), lock-free re-run, pre-check STOP/WARN on missing evidence, 5 s idle timeout, result rows.
2026-12-04 [plan] Schema move pre-check: Data API reads by anon or authenticated that read no page, no row beyond PostgREST's one, no write, no WAL are a WARN; the rest stays STOP.
2026-12-05 [code] Schema move local-test seed.sql: bucket 'test-bucket', not the production name Netlify's secret scan flags (#12's deploy preview); the five pinned SQL files unchanged.
2026-12-10 [code] src/__tests__/enable-rls.test.ts: fails when a model in prisma/schema.prisma (its @@map name, else the model's) has no 'enable row level security' line in prisma/migrations/manual/enable_rls.sql, when a line names no model's table, or when the schema-wide revokes from public, anon, authenticated and service_role go; it also checks that its reading of the schema equals the generated client's (TR-UV-5).
2026-12-10 [doc] Schema move marked done in docs/schema-move.md and BRIEFING.md (migrate.sql 4 Dec, run 47359189647; #12 merged 5 Dec 19:06Z; cleanup.sql 6 Dec, run 47615619163; post-check run 47615753407): only the 'After cleanup' rollback case still applies, old deploys no longer reach the database, and the one-off files leave claude-built-apps ops (pisanuw/claude-built-apps#61) (TR-UV-4).
2026-12-10 [code] Google's G: each sign-in button's copy gets its own ids (googleGMarkup(idPrefix), the button's useId, and a 'fallback' scope for the top bar's Suspense fallback, which React gives the same useId as the content that replaces it), so / and /signin carry no duplicate id (HTML validation of 6 Dec, group 3: 27); the drawing is pixel for pixel the same in Chromium, and a G after a hidden copy now draws with its own mask and filters.
2026-12-12 [code] The footer's "More apps" link points to https://hintwise.org/ (was studio.hintwise.org): SITE_FOOTER_HTML in src/components/site-footer.tsx is footerHtml("upvoteme") again and its sha256 is updated in the constant and the test.
