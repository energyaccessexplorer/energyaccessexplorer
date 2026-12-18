# Feature suite: standalone runner + pre-merge gate

The pinned Gherkin scenarios in this directory (`*.feature`, vocabulary in
`steps/`, versioned fixtures in `fixtures/`) have two execution paths:

1. **Agent-driven** — the gherkin-web-qa harness (`qa_run`/`qa_judge`), an LLM
   judge at every `Then` stop-point.  Authoring and bug-repro work.
2. **Headless/standalone** — **`features/run.py`**, a deterministic runner that
   executes the very same `.feature`/`.steps` files through `agent-browser`
   over CDP and judges the observe stop-points mechanically (see below).  This
   is what the gate uses.  No agent, no LLM in the loop.

The standalone runner currently runs 19 scenarios in 7 feature files.
`features/bug-519-filtered-areas-points-lines.feature` carries an
`Actual:`/`Expected:` bug-repro tail, so the runner excludes it loudly (that
format belongs to the agent harness).  Its step vocabulary is still linted.

## THE pre-merge gate

```sh
./scripts/ci-features.sh
```

Run that before merging; **exit 0 = safe to merge**.  It is the whole gate:
seed fixtures → unit tests (`bmake -C tool test`) → step-vocabulary lint → the
full feature suite → summary that says exactly which parts ran.  The repo's
GitHub workflows (`.github/workflows/`) handle deploy/schema/email tasks and
do not run this suite, because it needs the local stack (Postgres, local
Supabase Auth/Storage/PostgREST, Paver, dev-server).  If a workflow ever does
run it, call `./scripts/ci-features.sh` and treat exit 2 as failed/pending —
never as green.

```sh
./scripts/ci-features.sh --base-url http://my-checkout.eae.localhost  # other URL
./scripts/ci-features.sh --scenario 'share cards return'              # scoped (LOUD partial)
./scripts/ci-features.sh --feature features/admin-paver.feature       # scoped (LOUD partial)
EAE_UNIT_TEST_CMD='bmake -C tool test' ./scripts/ci-features.sh       # override stage 3
```

Any scoping (`--scenario`, `--feature`, `--skip-feature`) produces a loud
`PARTIAL RUN — NOT a full pre-merge gate result` banner.  Nothing is ever
skipped quietly: a stage that cannot run is reported in the summary and makes
the exit code non-zero unless `--allow-missing-features` explicitly accepts a
LOUD skip.

### Exit codes (honest, by contract)

| code | meaning |
|---|---|
| 0 | the **full** gate ran and everything was green (a scoped run says LOUDLY that it is partial) |
| 1 | a stage ran and went red: unit failure, lint violation, or any red scenario |
| 2 | a stage **could not run** (missing prerequisite/tool, seed failure) — the summary lists what ran and what was skipped |

## Prerequisites

**Standing stack — NOT started by the entrypoint** (shared services belong to
the main checkout; see the repo's `AGENTS.md`):

| prerequisite | used by | checked as |
|---|---|---|
| Postgres (`/tmp/eae-postgres`) | fixture seeding, admin-paver leaf | `/tmp/eae-postgres/.s.PGSQL.5432` |
| Supabase Auth (`127.0.0.1:54331`) | login in every scenario, fixture Auth user seeding | TCP connect |
| Supabase Storage (`127.0.0.1:54332`) | fixture payload seeding, app payload fetches | TCP connect |
| Supabase PostgREST (`127.0.0.1:54333`, also via dev-server `/rest/v1`) | every scenario's API traffic | TCP connect |
| dev-server serving this checkout | every scenario | `GET /tool/s/` answers 200 |
| Paver (`/tmp/paver-server*.sock`) | admin-paver scenario only | socket exists |

Fixture seeding also needs the local stack's service-role key, read from
`data/supabase/keys.env` in the main checkout (or `EAE_SUPABASE_KEYS_FILE`,
or `SUPABASE_SERVICE_ROLE_KEY` in the environment).

**Brought up by the entrypoint itself:** the versioned fixtures
(`features/fixtures/seed.py` — rows into `eae_supabase`, the fixture Auth user
with the local test password, and payload bytes into local Supabase Storage)
and headless Chrome via `chrome-ctl` (stopped again on exit if this run
started it).

**Tools on PATH:** `python3`, `bmake`, `node`, `tsc`, `psql`, `gdalinfo`,
`agent-browser`, `chrome-ctl`.  The flake devShell carries `bmake`, `node`,
`tsc`, `psql` and `gdalinfo`; `agent-browser` and `chrome-ctl` come from
outside the flake and must be on PATH.

**Network — the suite's ONE residual dependency:** in the admin-paver
scenario Paver reads its raster inputs (the source raster and the outline base
raster) from the S3 URLs stored in the dataset rows server-side, via GDAL/HTTP;
its result upload goes to local Supabase Storage.  All other dataset payloads
are served from local Storage once seeded, and login goes through local Auth.
The entrypoint prints this note on every run; an environment without S3 egress
will go red on `admin-paver.feature` (or you may scope it out LOUDLY with
`--skip-feature features/admin-paver.feature`).

**The served bundle must match the branch.**  The pins read whatever
`dist/` serves; a stale build shows up as red scenarios with missing copy
(this happened once — see `analysis-aggregation.feature`'s header).  Rebuild
(`bmake` in `tool/`) before blaming the pins.

## `features/run.py` — the standalone runner

```sh
python3 features/run.py                     # all runnable features/*.feature
python3 features/run.py --lint              # validate_steps-equivalent lint only
python3 features/run.py --list              # inventory without running
python3 features/run.py features/admin-paver.feature
python3 features/run.py --base-url URL --scenario SUBSTR --verbose
```

It reproduces the gherkin-web-qa harness's execution model outside an agent
session (full detail in the module docstring): `Composite:` expansion with
`{placeholder}` substitution, `step:` leaves run as ```js (in-page via
`agent-browser eval --base64`) or ```bash (verbatim, dedented, from the repo
root), project definitions shadow core verbs, browser state reset between
scenarios.  `--lint` covers what the harness's `validate_steps` covers
(purity of the Composite/step split, duplicate patterns, dangling references)
plus plan-time resolution of every runnable feature step — currently 95
definitions across 9 `.steps` files.

**Observe stop-points are judged deterministically.**  The harness hands each
`Then` to an LLM judge with evidence; `run.py` needs no judge because the
vocabulary was written so text presence IS the verdict: every compare step
publishes a one-line `label: OK` / `label: MISMATCH` into the fixed
`#qa-verdict` banner and the `Then I should see "label: OK"` that follows
reads it as ordinary visible text.  `run.py` waits up to 25s (the harness's
own wait budget) for the quoted text to appear in the page's visible text —
pass if it does, red with captured evidence if it doesn't.  A failing
stop-point ends its scenario (`onFail: stop` semantics) and the run continues
with the next scenario.

Loudly **unsupported** (exit 2, never silently skipped): `Actual:`/`Expected:`
bug-repro tails asked for explicitly and `Scenario Outline:` — those stay
agent-harness territory.

## Layout

```
features/
  *.feature              # 7 runnable features / 19 scenarios + 1 agent-harness repro
  steps/*.steps          # 95 definitions: Composite groups + js/bash leaves
  run.py                 # standalone runner + lint (this document's subject)
  fixtures/              # versioned rows + payload bytes, seed.py (see its README)
../scripts/ci-features.sh  # THE pre-merge gate entrypoint
```
