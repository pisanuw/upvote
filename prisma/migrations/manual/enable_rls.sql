-- Row level security, and no Data API access, for UpvoteMe's tables in its
-- schema app_upvoteme. Run it on a fresh Supabase database right after
-- `npm run prisma:push` has created the tables (README, Quick Start): Prisma
-- creates them with row level security off.
--
-- The app connects as the tables' owner, which row level security does not
-- restrict (no FORCE). With no policy, every other role sees no row; the
-- revokes take away the grants anon, authenticated and service_role would
-- otherwise have. The schema is never exposed to the Data API.
--
-- On the shared HintWise project the tables came from public by
-- 2026-12-03_move_to_app_upvoteme/migrate.sql, which does the same. Before
-- that move this file enabled row level security on the tables in public.

alter table app_upvoteme."Topic"             enable row level security;
alter table app_upvoteme."Comment"           enable row level security;
alter table app_upvoteme."Vote"              enable row level security;
alter table app_upvoteme."Attachment"        enable row level security;
alter table app_upvoteme."User"              enable row level security;
alter table app_upvoteme."Account"           enable row level security;
alter table app_upvoteme."Session"           enable row level security;
alter table app_upvoteme."VerificationToken" enable row level security;

revoke all on all tables in schema app_upvoteme from public, anon, authenticated, service_role;
revoke all on schema app_upvoteme from public, anon, authenticated, service_role;
