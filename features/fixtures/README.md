# E2E fixtures: versioned rows + versioned payload bytes

This directory makes the pinned E2E scenarios one level up reproducible on any
database: the rows AND the raster/vector/csv bytes the scenarios consume are
versioned here, and `seed.py` re-asserts both before every suite run. The
pinned numbers are functions of these bytes, so re-asserting them per run is
the point — neither catalog churn in the shared database nor drift in the live
S3 payloads can move a pin.

    python3 features/fixtures/seed.py            # pre-suite: re-assert rows + auth + bytes
    python3 features/fixtures/seed.py --verify   # report drift, write nothing
    python3 features/fixtures/seed.py --verify --remote  # also hash live S3 bytes
    python3 features/fixtures/seed.py --clean    # remove fixture rows + Auth user + Storage objects

**Runner/gate hook: run `python3 features/fixtures/seed.py` before the
suite.**  There is also a Gherkin step with the same name for features that
prefer it in-scenario (`features/steps/fixtures.steps`: "the fixture data is
seeded"); the pre-command is the blessed path because it must run once per
suite, not once per scenario.

Seeding targets the local stack by default: Postgres socket
`/tmp/eae-postgres`, database `eae_supabase`, local Supabase Auth
(`127.0.0.1:54331`) and Storage (`127.0.0.1:54332`), with the service-role key
from the main checkout's `data/supabase/keys.env` (override with
`--keys-file`, `EAE_SUPABASE_KEYS_FILE` or `SUPABASE_SERVICE_ROLE_KEY`).
`--host`, `--db`, `--auth-url` and `--storage-url` override the endpoints.

## Why versioned fixtures

The suite consumes **versioned fixtures** — a fixed, reviewed snapshot of
exactly the rows and bytes the scenarios read, re-asserted on every run —
rather than whatever the local catalog happens to hold. Hermeticity costs
some seed bookkeeping, and buys pins that catalog churn cannot move.

## What is versioned, and why

`rows/*.json` (content columns only — `created*`/`updated*` audit columns are
trigger-managed and deliberately not pinned):

| table | rows | what the suite consumes it for |
|---|---|---|
| `geographies` | Uganda, EAE-500 Paver Test | country picker, division configuration (incl. `divisions` dataset wiring and `sort_*` orders), admin-paver's throwaway geography |
| `datasets` | 122 rows: the Uganda catalog minus the hand-seeded maize dataset, + `eae500-test-tomato` | the three pinned tomato layers, the Outline + six division datasets (csv+vectors+raster), admin-tiers csv, the preset-0 default layers' bytes, the `preload_boundaries` `*-old` vectors, the admin-paver source/pre-image |
| `categories` | 55 rows (every category the datasets reference) | the index feeds/weights (`analysis`: demand/eai/ani scales, `invert`, `weight`, `intervals`, SUM `aggregation`), paver config (nodata/resample/numbertype), controls paths, units, translations |
| `users` | `eae@macario.fastmail.com` (role `director`) | the login every scenario starts with (`features/steps/auth.steps`) — director so the admin Paver flow and `preload_boundaries` behave exactly as pinned |

`public.users` is the source of truth for the EAE role (the `role_sync`
trigger copies it to `auth.users.raw_app_meta_data`).  `seed.py` also ensures
the matching Supabase Auth user exists in local GoTrue via its admin API with
the fixture password — `$EAE_QA_PASSWORD` if set, otherwise the fixed
local-only default `eae-local-only-qa-password` (the same default
`features/steps/auth.steps` types).  Auth seeding is for the local stack only.

The full Uganda catalog (not just the directly-asserted layers) is versioned
on purpose: `init_2` fetches every row of the geography, the controls tree
renders from them (a step waits for `> 50` `ds-controls`), and the preset-0
default layers are resolved BY NAME against that catalog (`presets.csv`) —
so the catalog row set is consumed state even where bytes are not.

`files/*.gz` — the payload bytes, one per URL the scenarios fetch:

* **served (42)** — requested by the browser as S3 URLs; `dev-server.js`
  rewrites the S3 origins to `/storage/v1/object/public/<bucket>/<key>`, and
  the local Supabase Storage bucket of the same name serves them.  `seed.py`
  uploads all of them (service-role key) at the bucket/key the URL maps to
  and verifies each by SHA-256 before every run, so the app consumes exactly
  these bytes and dev-server's S3 read-through never fires for them.  Covered:
  the Outline + six division csv/vectors/raster payloads, the `*-old` boundary
  vectors (`preload_boundaries`), `presets.csv`, the preset-0 default layers
  (health, Transformers, transmission-substations, minigrids, hydro,
  population-density, ghi, crops-irrigated, crops-rainfed), and the three
  tomato rasters.
* **direct-fetch (4)** — `admin-paver`'s inputs/pre-images: the
  `eae500-test-tomato` source raster (= Tomato All's source) and its processed
  pre-image, plus the tomato rows' other source rasters.  Their bytes are also
  seeded into the same local Storage buckets/keys (so no browser fetch needs
  S3), but Paver's crop job is handed the database endpoint URLs and downloads
  its source/base rasters server-side itself (GDAL/HTTP), so those reads still
  need S3 reachability; Paver's result upload goes to local Supabase Storage
  via the local `paver-buckets.json` ("world" → bucket `wri-public-data`).
  That residual input read is the suite's one documented network dependency.

`manifest.json` maps every URL to its file, sha256, size, content type and
consumer. `export.py` is the one-shot provenance tool that produced this
snapshot (rows from the live database, bytes from the old dev-server cache
that served the pinned runs, cross-checked against the dev-server fetch log);
do NOT re-run it to chase a red suite — the snapshot IS the pin.

## How the bytes are served

The tool fetches dataset payload URLs from the database rows; dev-server's
`OBJECT_FETCH_SCRIPT` rewrites S3 origins to the matching Storage public
prefix, and `serveMirroredObject` (`dev-server.js`) serves the object from
local Storage or, only when it is missing, fetches it from S3 once and stores
it.  `seed.py` asserting every manifest object in local Storage is what makes
the pinned numbers functions of the versioned bytes rather than of live S3.

## Tagging and cleanup

Every fixture row carries `"e2e_fixture": "features/fixtures"` in its
free-form jsonb slot — `datasets.metadata`, `geographies.configuration`,
`users.about`, `categories.analysis` (extra keys there are inert: the app
reads only named keys).  `seed.py --clean` removes the tagged fixture rows
(keeping any row that non-fixture rows still reference, e.g. a category
shared with the hand-seeded maize dataset, or the Uganda geography while untagged
datasets still hang off it and reporting what it kept), removes the fixture
Auth user when its `public.users` row is gone, and deletes the versioned
payload objects from local Storage.  Paver output objects created by
admin-paver runs are new keys outside the manifest and are not touched by
`--clean`.

## Acceptance rehearsal (what the gate reproduces)

1. `python3 features/fixtures/seed.py --clean` (plus deleting the two
   geographies once no untagged rows reference them) — fixture rows, Auth user
   and versioned Storage objects gone.
2. `python3 features/fixtures/seed.py && python3 features/fixtures/seed.py --verify`
   — rows, Auth user and Storage payload hashes re-asserted from this
   directory, no drift.
3. Run the scenarios — green with zero expectation changes
   (`git diff features/` shows only header/infra edits).
4. `bmake -C tool test` — green (176 tests on this branch).

## Known out-of-scope state (kept out on purpose)

* the hand-seeded maize dataset (`all-prod-maize` + its snapshot rows): it is
  explicitly excluded from the fixture (its row is catalog-visible but never
  loaded, so it cannot move a pin).
* Mapbox basemap tiles and `world.energyaccessexplorer.org` flag fetches:
  cosmetic network calls with soft-fail behaviour.
* schema itself (`database/sql`): versioned separately by the repo.
