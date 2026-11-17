# EAE → Supabase Migration: Feasibility & CI Proposal

## Context

The goal is to move the EAE stack onto Supabase: S3 → Supabase Storage,
`paver`/`departer`/`offroad` → Supabase Edge Functions, and `admin`/`tool`/`website`
(production, staging, and PR previews) → Supabase Storage-backed static hosting.
This document is the result of four parallel research passes over the current
codebase (CI/CD setup, paver/departer/offroad internals, S3/infra topology, and
auth integration) plus direct verification against current Supabase product
docs and the live local database, and a series of decisions made along the way.

**Decisions already made (not up for re-litigation here):**
1. Target **Supabase Cloud** (hosted), not self-hosted OSS.
2. **paver/departer/offroad will NOT run as Edge Functions.** Confirmed
   infeasible (see below). They **stay on the current EC2 host** (`eae-paver`)
   for now. A future, separate exploration: rewriting paver's geoprocessing
   core in Zig (or another WASM-targeting systems language) to eventually fit
   inside edge-function memory/CPU limits — explicitly out of scope here.
3. **noop.nu will be replaced by Supabase Auth.** This is a first-class part
   of the migration, not just an infra swap.
4. **CI runs in parallel, not as a replacement.** Every Supabase-targeting
   workflow lives in its own new file (`supabase-*.yml`) alongside the
   existing legacy workflow, untouched. Cutover later means deleting the
   legacy files, not editing the new ones. This applies to website/tool/admin;
   paver/departer/offroad/database had no CI at all, so their new workflows
   are additive by definition.

## Why paver/departer/offroad can't be Edge Functions

Confirmed against Supabase's current docs and the services' actual code:

- **Edge Function limits**: 256MB memory ceiling per isolate, 2 seconds of
  *actual CPU time* per invocation (independent of the 150s/400s wall-clock
  budget), no arbitrary process exec, no persistent filesystem across
  invocations.
- **paver** (`paver/`): Go + cgo bindings to native GDAL, unix-socket
  HTTP/WebSocket server, 15-minute per-job timeout, does real raster/vector
  processing (`crop-raster`, `clip-proximity`, `admin-boundaries`, etc.) on
  country/regional-scale datasets. Native cgo code cannot run in the Deno
  isolate at all. The one theoretical bridge — compiling GDAL to WASM
  (`gdal3.js`) — was checked and fails independently on the 256MB memory
  ceiling (real datasets need far more) and the 2s CPU budget (WASM is
  1.5–3x slower than native for compute-bound work); it would also require
  rewriting paver's custom orchestration logic against gdal3.js's CLI-style
  bindings, i.e. a rewrite, not a redeploy.
- **departer** (`departer/`): shells out to `departer.local.sh`, which
  triggers `bmake gobuild website tool fetch zip` — requires git, npm,
  bmake, patch, curl over 30–140+ seconds. Edge Functions cannot spawn
  processes at all.
- **offroad** (`offroad/`): the Makefile-driven build system departer
  invokes — clones GitHub repos, runs npm builds for website/tool, fetches
  data over the network, produces a 30–50MB zip. Same blockers as departer,
  worse.

None of these have a WASM or edge-function-compatible path today. They need
a real writable scratch filesystem (ephemeral is fine — it doesn't need to
survive a restart) and native/process exec for minutes at a time, which only
a persistent host or a serverless *container* (Cloud Run/Fargate-style, not
in scope now) can provide.

## Target architecture

- **Supabase Cloud project**: Postgres (already schema-compatible — it's
  vanilla PostgreSQL + PostgREST today), Auth, Storage, and a small Edge
  Function used only as a static-site router (see below) — not for
  geoprocessing.
- **EC2 host (`eae-paver`, unchanged)**: paver + departer + offroad keep
  running exactly where they do today. Only their *configuration* changes:
  S3 client config points at Supabase Storage's S3-compatible endpoint, and
  JWT verification points at Supabase's public key/JWKS instead of
  noop.nu's `ea-public.pem`.
- **Static sites (website/tool/admin)**: same `bmake` build pipelines as
  today, but the deploy step pushes build output to a Supabase Storage
  bucket instead of rsync-over-SSH. A thin Edge Function acts as the "front
  door" — this is the one legitimate edge-function use case here, since it's
  short-lived, stateless, and exactly what they're built for (contrast with
  the geoprocessing ask).

## S3 → Supabase Storage

Current footprint is small and well-contained: single bucket
`wri-public-data.s3.amazonaws.com`, three prefixes (`/EnergyAccess/` source
datasets, `/EnergyAccess/paver-outputs/`, `/EnergyAccess/uploads/`).
Departer's build-zip output does **not** go through S3 today — it's served
from local disk (`data/departer-builds/` / `/var/www/departer/`); leave that
as-is since departer isn't moving hosts.

Supabase Storage exposes an S3-compatible API at `/storage/v1/s3` (AWS
SigV4, works with `aws s3 sync`/`rclone`) — mechanically this is a
config-only change in paver's S3 client (`paver/s3.go`, `paver-buckets.json`)
and in the CI deploy steps below.

**Risk**: Supabase's S3-compatible protocol is **public alpha**. Paver's
production geoprocessing pipeline is business-critical — do not cut it over
without a validation window. Recommended order: migrate the read-only asset
CDN and admin uploads path first (lower stakes), prove it out, then migrate
paver's read/write path last.

**Storage serving gap**: object URLs are path-based
(`/storage/v1/object/public/<bucket>/<path>`) with no default-document or
SPA-fallback behavior, and Supabase's custom-domain add-on is billed hourly.
Two options, worth a quick decision before implementation but not blocking:
(a) pay for Supabase custom domains, or (b) put your own CDN (e.g.
Cloudflare) in front of Storage + the router Edge Function. Recommend (b)
for cost/control, but either works with the design below.

## Database & PostgREST: Supabase-compatibility assessment

Verified directly against the live local Postgres (`psql --host=/tmp/eae-postgres -d eae`)
and the actual `database/sql/` source (not a stale dump — no schema dump
exists anywhere in this repo; `admin/sql` does not exist on any branch).
**Conclusion: fully compatible, no redesign needed.** This is vanilla
PostgreSQL 17 + PostgREST with an unusually clean, self-contained
authorization layer:

- **Extensions**: `plpgsql`, `pgcrypto`, `pgjwt` (installed but not
  currently called anywhere in `database/sql/` — looks unused today),
  `unaccent`. All four ship standard on Supabase's Postgres image. No
  extension blockers.
- **Functions**: all application logic is `sql`/`plpgsql` (the 40
  "C-language" functions that show up in `pg_proc` are pgcrypto/pgjwt's own
  internals, not custom code). Nothing exotic, nothing that depends on a
  filesystem, background worker, or non-standard Postgres build.
- **Authorization is entirely RLS-based, not Postgres-role-based.** This is
  the key finding: `pgrest-conf` sets `jwt-role-claim-key = ".norole"` — a
  claim that doesn't exist in any issued JWT — which means PostgREST
  *always* connects as the single `db-anon-role = "guest"`, for every
  request, authenticated or not. `GRANT ALL ON SCHEMA public TO PUBLIC`
  confirms this: there's no per-role GRANT scheme to replicate. All real
  access control happens in RLS policies (confirmed enabled —
  `relrowsecurity = t` — on every app table: `users`, `datasets`,
  `geographies`, `access`, `categories`, `follows`, `snapshots`,
  `datasets_permissions`) via `current_user_role()`/`current_user_id()`/
  `current_user_data()` — thin `SECURITY DEFINER` SQL functions that just
  read Postgres session GUCs (`user.role`, `user.id`, `user.email`,
  `user.data`).
- **Those GUCs are set once per request** by `private.user_credentials()`
  (database/sql/private/user_credentials.function.sql), wired in via
  PostgREST's `db-pre-request = "private.user_credentials"` config. It
  reads `request.jwt.claims->>'id'`, resolves the user (by legacy 24-char
  `rwid` or by UUID), and `set_config`s the three session vars. **This
  exact mechanism is supported on hosted Supabase** — `db-pre-request` is
  configurable via `ALTER ROLE authenticator SET pgrst.db_pre_request =
  'private.user_credentials'; NOTIFY pgrst, 'reload config';`, a
  well-established pattern for hosted projects needing custom pre-request
  logic.
- **The `authenticator` schema is a separate concern**, not part of the JWT
  chain: `authenticator.user_upsert()` and `authenticator.check_check()`
  are PSK-header-gated (`x-authenticator-psk`), used by noop.nu to sync
  `{email, rwid, about}` into `public.users` on login/signup — served by
  what's almost certainly a second, separately-configured PostgREST
  instance in production (local dev's single `pgrest-conf` only wires up
  `db-schema = "public"`, so this path isn't exercised locally; dev-server.js
  mocks login differently, by querying `users` directly). Two things called
  "world" and "notifications" also show up in prior infra notes as
  production-only pieces with no visibility in this repo — flagged as open,
  not resolved here.

**Net effect: the migration to Supabase Auth is a small, surgical change**,
not a large redesign:

1. `private.user_credentials()` needs its claim key changed from `id` to
   `sub` (Supabase Auth's standard JWT subject claim) — a one-line change.
   Consider accepting both during a transition window.
2. Every `public.users` row already has a real UUID `id`
   (`gen_random_uuid()` default) — `rwid` is only a secondary legacy
   lookup, not the primary key. Supabase's Admin API
   (`auth.admin.createUser`) accepts an explicit `id`, so migration can
   create matching `auth.users` rows with the **same UUIDs already in
   `public.users.id`** — no mapping table needed.
3. RLS policies (`current_user_role()` etc.) don't change at all — they're
   independent of which Postgres role PostgREST happens to connect as, and
   independent of Supabase Auth specifically. They just need `user.id` to
   keep resolving to the right row, which step 1+2 guarantees.
4. The `authenticator.user_upsert()` PSK-webhook pattern can be **replaced
   outright** by a standard Supabase pattern: a trigger on `auth.users`
   (`after insert ... execute function public.handle_new_user()`) that
   creates/updates the matching `public.users` row. This removes a whole
   moving part (the separate authenticator-schema PostgREST instance)
   instead of porting it.
5. **No passwords are stored in EAE's database today** (noop.nu verified
   them externally) — this is the one piece that's a real user-facing
   event regardless of how clean the rest of the migration is: existing
   users need a forced password-reset/invite-email flow via Supabase
   Auth's `admin.inviteUserByEmail`/`resetPasswordForEmail`, unless noop.nu
   can export password hashes in a format GoTrue accepts on user creation
   (bcrypt) — worth a five-minute check with whoever owns noop.nu before
   assuming the harder path.
6. Client-side touchpoints needing updates: `admin` (`config.auth_server`,
   `duck-tape.js` login flow, `lib/pgrest.js` Authorization header +
   refresh-on-401) and `website` (`templates/login.mustache`,
   `lib/login.js`, `nav.js`). `tool` has no login UI of its own — it only
   reads whatever token is already in `localStorage`, so it needs no
   changes beyond the token shape already being compatible (both are JWTs
   in an `Authorization: Bearer` header).
7. Run both auth paths in parallel during a burn-in window if possible;
   retire noop.nu last (scope check: noop.nu's login payload includes a
   `world` parameter, suggesting it may serve products beyond EAE — confirm
   before assuming full decommission is in scope here).

## CI/CD workflows per project

Current state: `website`/`tool`/`admin` all deploy via `bmake build` +
`rsync`-over-SSH to a single AWS EC2 host; `paver`/`departer`/`offroad`/
`database` have **zero CI today**. No Dockerfiles anywhere. All new
Supabase-targeting workflows below live in their own `supabase-*.yml`
files, run in parallel with (not instead of) whatever already exists.

### website & tool — implemented
Added `supabase-pr-deploy.yml`, `supabase-staging-deploy.yml`,
`supabase-deploy.yml` in both `website/.github/workflows/` and
`tool/.github/workflows/`. Same `bmake` build steps as the legacy
workflows, output synced to Storage instead of rsync'd over SSH:

```yaml
- name: Deploy to Supabase Storage
  run: |
    aws s3 sync dist/ "s3://${{ vars.SUPABASE_BUCKET }}/<env>/<project>/" \
      --endpoint-url "https://${{ vars.SUPABASE_PROJECT_REF }}.supabase.co/storage/v1/s3" \
      --delete
  env:
    AWS_ACCESS_KEY_ID:     ${{ secrets.SUPABASE_STORAGE_KEY_ID }}
    AWS_SECRET_ACCESS_KEY: ${{ secrets.SUPABASE_STORAGE_SECRET }}
```

Environments (mirrors the "production, staging, or PR tests" ask):
- **PR** → `preview/<branch>/<project>/` prefix, PR comment with the
  preview URL (once the router Edge Function exists).
- **`staging` branch push** → `staging/<project>/` prefix — new; no
  persistent pre-prod environment exists today, only PR-previews and prod.
- **`trunk`/`production` branch push** → `production/<project>/` prefix.

The legacy `pr-deploy.yml`/`deploy.yml`/`production-deploy.yml` files are
untouched — verified via `git status` after implementation.

### admin — implemented
Same three-file pattern (`supabase-pr-deploy.yml`/`-staging-`/`-deploy.yml`),
all net-new since admin had no PR-preview or staging workflow at all before
this. `default.mk`/`preview.mk`/`staging.mk`/`production.mk` generation
mirrors the existing `duck-tape.mk` build convention; `AUTH_SERVER`/
`AUTH_WORLD`/`BUCKET_ENDPOINT` swap-in happens as part of the later auth/S3
cutover, not in these files yet. `PAVER_ENDPOINT`/`DEPARTER_ENDPOINT` stay
pointed at the EC2 host unchanged.

### paver & departer — implemented
Paver has its own `production-deploy.yml`/`test-deploy.yml`. Departer had
no CI; added `build.yml` (compile + `go vet`) and `deploy.yml` (SSH,
driving its `makefile` `deploy` target — the git-pull/rebuild/restart
sequence done by hand today). Deploy targets the current EC2 host
unchanged. Repointing paver's S3 client
(`paver-buckets.json`) and JWT verification (`-pubkey` flag) at Supabase is
a deliberate later cutover step, not something these CI files do.

### offroad — implemented
No independent deploy target — it's invoked by departer. Added
`build-sanity.yml`: runs the Makefile's `gobuild`/`website`/`tool` targets
on push/PR (the network-heavy `fetch` target is skipped) so breakage in
offroad's Makefile/patches is caught in CI instead of when departer's
`/build` endpoint fails in production.

### database — implemented
`database/.github/workflows/supabase-migrate.yml`, built on the `db` tool
described in "Source of truth & schema diffing" below. On pull requests it
rejects edits to merged migrations, lints `sql/` and fails unless the
migrations produce exactly `sql/` (`db schema check`, against a plain
Postgres service container). On push to `trunk` it fails if the Supabase
project was changed outside the migrations (`db schema drift`), then applies
the pending ones (`db migration up`); `SUPABASE_DB_URL` is the only secret.

### static-site router Edge Function — location not yet decided
Drafted at root `supabase/functions/site-router/index.ts`:
- Resolves environment (prod/staging/`pr-<branch>`) from subdomain or path.
- Maps `/` → `<bucket>/<env>/<project>/index.html`, with SPA fallback
  (unknown paths → `index.html`) for `tool`/`admin`.
- Fetches the object from Storage and streams it back with the correct
  content-type.

**Open problem, found while wiring the database CI**: `website`, `tool`,
`admin`, `paver`, `departer`, `offroad`, and `database` are each their own
separate GitHub repo (this root checkout is a submodule superproject, not
itself a CI target). A workflow living in any one of those repos can only
see files inside that repo. The router doesn't belong to website, tool, or
admin specifically — it fronts all three. Until this has a real repo home
(a new small dedicated repo/submodule is the most likely answer, but that's
a structural decision, not made here), it has no CI to deploy it and stays
a reference implementation only. The `SUPABASE_SITE_ROUTER_URL` references
in the website/tool/admin PR-preview workflows won't resolve to anything
real until this is settled.

## Source of truth & schema diffing

`database/sql/` declares the Supabase target schema — Supabase Auth,
the `rls`/`private` function schemas, grants to `anon`/`authenticated`/
`service_role`, ownership (default owner `postgres`) — in
[pg-delta](https://github.com/supabase/pg-toolbelt/tree/main/packages/pg-delta)'s
export layout. pg-delta is the diff engine behind the Supabase CLI; it
models functions, policies, grants, default privileges and owners, and
orders files itself, so `include.txt` and the split/join scripts are gone.
Self-hosted production is frozen at database revision `23e0714`; the root
flake's `prod-pull` and `run-postgres` still build that schema for the
local `eae` database.

- `database/supabase/migrations/` — the committed, never-edited changes that
  take any database to `sql/`, starting from one baseline. Applied with
  `supabase db push` and recorded in `supabase_migrations.schema_migrations`
  everywhere, local and Cloud alike.
- `database/supabase/platform.sql` — a local stand-in for what Supabase
  provides before any migration (API roles, `auth` schema, default
  privileges), so local databases need no Docker.

`db` (database flake; `db` in the root devShell) wraps it:

	db migration new <name> [--empty] | up | down [n] | status
	db schema check | drift | export | lint
	db reset | console

`db migration new` builds a scratch database from the migrations on the dev
cluster, asks pg-delta for the difference to `sql/` and writes it as the
next migration, to be read before committing (renames and data changes need
hand edits). Local work happens in `eae_supabase`, leaving the self-hosted
`eae` database alone.

The pgcrypto, pgjwt and unaccent extensions are left out of the target:
nothing uses them, and in `public` Supabase's default grants would expose
their functions to `anon` through `/rpc`.

**Before the first deploy**: the test project holds the eleven exploratory
migrations this baseline replaces. Reset its schema and migration history
(`supabase db reset --db-url …`, or drop and recreate the affected schemas
and truncate `supabase_migrations.schema_migrations`), run `db migration
up` against it, then reload data with `supabase-pull`.

**Not done here**: per-PR database branching (Supabase Cloud's ephemeral
DB-per-branch feature) — worth revisiting once the repo-ownership question
above is settled, since branching pairs naturally with this migration-file
model and would give PRs a real preview database, not just a preview
static site.

## Rollout order

1. Stand up the Supabase Cloud project (Postgres + Auth + Storage). Run the
   `supabase-migrate.yml` schema-apply against it — no traffic cutover yet.
2. Migrate the read-only asset CDN + admin uploads path to Supabase
   Storage first (lowest risk); validate the S3-compatible alpha API.
3. `paver`/`departer`/`offroad` CI (build+deploy / build-sanity) already
   implemented, targeting the existing EC2 host and existing AWS S3 —
   independent of the Supabase timeline, already overdue regardless.
4. Migrate paver's S3 client to Supabase Storage once step 2's validation
   holds up.
5. Deploy the router Edge Function; the `supabase-pr-deploy.yml`/
   `-staging-`/`-deploy.yml` workflows for website/tool/admin are already
   implemented and will start producing usable preview URLs once it exists.
6. Auth migration, in order: (a) change `private.user_credentials()`'s
   claim key from `id` to `sub` (accept both during transition), (b) backfill
   `auth.users` via the Admin API using the existing `public.users.id` UUIDs,
   (c) replace `authenticator.user_upsert()` with an `auth.users` insert
   trigger, (d) run the password-reset/invite flow for existing users
   (confirm with noop.nu's owner first whether bcrypt hashes can be
   exported instead), (e) cut over admin/website login flows, (f) confirm
   noop.nu's `world` parameter doesn't mean other products depend on it
   before retiring it.

## Verification

- Each new CI workflow: open a test PR/push against the relevant submodule
  and confirm the build succeeds and the deploy step lands in the correct
  Storage prefix or EC2 path. For website/tool/admin, confirm the preview
  URL renders correctly once the router Edge Function exists.
- `git status` in each submodule after any future edits to these files
  should show only the intended file(s) changed — the legacy workflows
  must stay untouched per decision #4 above.
- Auth: exercise all 7 roles against Supabase Auth-issued JWTs (`sub` claim)
  and confirm RLS policies return the same row sets as today, before
  removing the `id`-claim fallback from `private.user_credentials()`.
- Paver: run a full geoprocessing job end-to-end against Supabase Storage
  (upload → paver read/write → download) before removing AWS S3
  credentials from its config.

## Implementation status

Done: `website`, `tool`, `admin` each have `supabase-pr-deploy.yml`,
`supabase-staging-deploy.yml`, `supabase-deploy.yml`; `departer` has
`build.yml` + `deploy.yml` (paver already has its own deploy workflows);
`offroad` has `build-sanity.yml`; `database` has `supabase-migrate.yml`,
the declarative `sql/`, the baseline migration and the `db` tool. The
static-site router Edge Function is drafted at root
`supabase/functions/site-router/`, but has no repo to be deployed from yet
(see "Open problem" above) — it isn't wired to any CI. All additions
verified additive — no existing tracked file was modified.

Not yet done: the actual Supabase project/secrets/vars referenced by these
workflows (`SUPABASE_PROJECT_REF`, `SUPABASE_BUCKET`,
`SUPABASE_STORAGE_KEY_ID`/`_SECRET`, `SUPABASE_ACCESS_TOKEN`,
`SUPABASE_DB_PASSWORD`, `SUPABASE_SITE_ROUTER_URL`,
`PAVER_SERVER_HOST`/`_USER`, `DEPARTER_WORKSPACE`) don't exist yet and need
to be created in each repo's GitHub Environment settings before these
workflows can run successfully; the `private.user_credentials()` code
change and `auth.users` backfill.
