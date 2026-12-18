#!/usr/bin/env python3
"""Export the E2E fixture snapshot from a live database + payload store.

One-shot provenance tool for features/fixtures/ (the seeder is seed.py).  It
re-reads every row and byte the 15 pinned scenarios consume and rewrites:

    rows/{categories,datasets,geographies,users}.json   row snapshots (JSON)
    files/<flat-key>.gz                                 payload bytes (gzip)
    manifest.json                                       urls + hashes + roles

DO NOT run this to "fix" a failing suite: the exported snapshot IS the pin.
Re-export only when the fixture is deliberately re-based (a reviewed change of
what the scenarios consume), and always review `git diff` of the resulting
snapshot afterwards.

Consumption inventory (how this list was derived — keep it up to date when
the suite grows):

  boot            every scenario: the geography's Outline + all six division
                  datasets load source csv + processed vectors + processed
                  raster at /tool/a startup (tool/src/a.js init_2), and the
                  admin-tiers dataset loads its source csv (admin-tiers.js)
  preload         clicking the country prefetches every outline/boundaries
                  dataset's processed vectors (tool/src/s.js preload_boundaries)
                  — which, for the director-role fixture user, includes the
                  deployment-hidden *-old rows
  presets         EnergyAccess/presets.csv decides the default layers
                  (tool/src/s.js presets_init); preset 0 ("Strategic and
                  Integrated Energy Planning") turns on health,
                  distribution-substations (Transformers),
                  transmission-substations, minigrids, hydro,
                  population-density, ghi and the crops mutant (whose
                  mutant_init loadall()s both hosts: crops-irrigated +
                  crops-rainfed), and each ON layer loads its processed
                  vectors/raster — these bytes are consumed before every
                  scenario's "remove the default data layers"
  scenario-layers the three tomato rasters (processed raster per dataset)
  admin-paver     the Paver server fetches the eae500 source raster plus the
                  Outline vectors ("referenceurl") and Outline raster
                  ("baseurl") DIRECTLY from S3 (admin/src/paver.js
                  payload_fill -> paver/routines.go crop-raster), so those
                  URLs cannot ride the dev-server cache; their bytes are
                  versioned here as verify-only payloads

The tool-side payloads load through dev-server.js's /s3-proxy URL-keyed
cache, so seed.py re-asserts the versioned bytes into that cache before every
suite run: that is what makes the pinned numbers functions of the versioned
bytes rather than of live S3.
"""

import gzip
import hashlib
import json
import os
import subprocess
import sys
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))

S3_BASE = "https://wri-public-data.s3.amazonaws.com/EnergyAccess/"
PRESETS_URL = S3_BASE + "presets.csv"

# Fixture identity: written into free-form jsonb slots so cleanup is one
# `DELETE ... WHERE <slot> ? 'e2e_fixture'` per table (seed.py --clean).
TAG_KEY = "e2e_fixture"
TAG_VALUE = "features/fixtures"

# Audit columns are trigger-managed (before_any_create / before_any_update
# forbid touching them on update) and are deliberately not part of the
# snapshot's content.
TABLES = {
    "categories": {
        "columns": [
            "id", "name", "name_long", "unit", "domain", "domain_init",
            "colorstops", "raster", "vectors", "csv", "analysis", "timeline",
            "mutant", "controls", "description", "name_long_translations",
            "description_translations",
        ],
        "json_columns": [
            "domain", "domain_init", "colorstops", "raster", "vectors", "csv",
            "analysis", "timeline", "controls", "name_long_translations",
            "description_translations",
        ],
        "array_columns": {},  # name is epiphet (scalar): plain literal
        "tag_column": "analysis",
    },
    "geographies": {
        "columns": [
            "id", "name", "adm", "envelope", "resolution", "parent_id",
            "configuration", "deployment", "flagged", "area", "circles",
        ],
        "json_columns": ["configuration"],
        "array_columns": {
            "envelope": "double precision",
            "deployment": "environments",
            "circles": "epiphet",
        },
        "tag_column": "configuration",
    },
    "datasets": {
        "columns": [
            "id", "category_id", "geography_id", "name", "name_long",
            "deployment", "flagged", "vectors_configuration",
            "category_overrides", "source_files", "processed_files",
            "metadata", "notification_interval", "notification_latest",
            "mutant_configuration", "private", "name_long_translations",
            "description_translations", "cautions_translations",
            "license_translations", "sources_translations",
            "suggested_citation_translations",
        ],
        "json_columns": [
            "vectors_configuration", "category_overrides", "source_files",
            "processed_files", "metadata", "mutant_configuration",
            "name_long_translations", "description_translations",
            "cautions_translations", "license_translations",
            "sources_translations", "suggested_citation_translations",
        ],
        "array_columns": {"deployment": "environments"},
        "tag_column": "metadata",
    },
    "users": {
        "columns": ["id", "email", "about", "rwid", "disabled", "role"],
        "json_columns": ["about"],
        "array_columns": {},
        "tag_column": "about",
    },
}

GEOGRAPHY_IDS = [
    "5d137d39-e46d-4abc-bfc9-76254501fa09",  # Uganda
    "d755ca3e-9c77-41d4-9a09-8ff3997c77db",  # EAE-500 Paver Test
]
USER_EMAILS = ["eae@macario.fastmail.com"]

# A hand-seeded maize dataset that may sit in a local catalog; it is never
# loaded by a scenario and stays out of the fixture.
EXCLUDE_DATASET_IDS = ["74b07234-e4e7-413a-b046-21930509675b"]  # all-prod-maize

# dataset id -> which of its file entries the suite consumes, and how:
#   "cache" = fetched by the browser through dev-server's /s3-proxy cache
#   "direct" = fetched server-side by the paver straight from S3
CONSUMED = {
    # ---- boot: outline + divisions (csv from source_files, vectors+raster
    #      from processed_files) + admin-tiers csv
    "33918aef-e90e-4279-a6a7-7e21a455e5a1": [("processed", "vectors", "cache"), ("processed", "raster", "cache")],
    "2c6f2c4b-a832-4592-9548-0f06d2432615": [("source", "csv", "cache"), ("processed", "vectors", "cache"), ("processed", "raster", "cache")],
    "a4708d5e-5e4c-43a9-988b-0679b6add5b3": [("source", "csv", "cache"), ("processed", "vectors", "cache"), ("processed", "raster", "cache")],
    "ca3263eb-0e66-4b5b-95c7-2a29d1ab6e7e": [("source", "csv", "cache"), ("processed", "vectors", "cache"), ("processed", "raster", "cache")],
    "2cbba2e1-2232-40eb-b382-18b82673843a": [("source", "csv", "cache"), ("processed", "vectors", "cache"), ("processed", "raster", "cache")],
    "0ed5324a-c2d2-4ca6-ba96-047d0e1766bc": [("source", "csv", "cache"), ("processed", "vectors", "cache"), ("processed", "raster", "cache")],
    "7bb05236-ae0c-4889-bdd9-d9348a59ae05": [("source", "csv", "cache"), ("processed", "vectors", "cache"), ("processed", "raster", "cache")],
    "cedbfde9-5d72-435a-87bf-6a240bfc16dc": [("source", "csv", "cache")],
    # ---- preload_boundaries: *-old rows (vectors prefetch only)
    "c7858cf6-3611-41cc-93a7-1b6ef9f5e59b": [("processed", "vectors", "cache")],
    "b3281b24-663a-4ad2-8683-f359e2412c36": [("processed", "vectors", "cache")],
    "c93e3fb8-b47a-492c-9eac-60646039d5fb": [("processed", "vectors", "cache")],
    # ---- preset-0 default layers (turned on at use-case select, off again
    #      before the analysis — their bytes are still consumed)
    "6adb67b1-b116-4be6-aad5-c6cc6708a7cf": [("processed", "vectors", "cache"), ("processed", "raster", "cache")],   # health
    "b17c73c2-5786-4e75-a3a6-bdbd3507c39a": [("processed", "vectors", "cache"), ("processed", "raster", "cache")],   # Transformers
    "b973d681-bf68-4412-aaba-ffeda878d7f7": [("processed", "vectors", "cache"), ("processed", "raster", "cache")],   # transmission-substations
    "c84393d0-d246-4c66-a53b-32f3b190e647": [("processed", "vectors", "cache"), ("processed", "raster", "cache")],   # minigrids
    "88005854-c36f-4396-8ab8-c34e88ec579a": [("processed", "vectors", "cache"), ("processed", "raster", "cache")],   # hydro
    "2d03d527-6679-4f80-9f31-ca241e3b0dc5": [("processed", "raster", "cache")],                                       # population-density
    "bab58981-6a6f-4f6f-855d-4c4ae42bddf8": [("processed", "raster", "cache")],                                       # ghi
    "03cad78f-ffce-4c10-9d15-6ca6a3597c96": [("processed", "raster", "cache")],                                       # crops-irrigated (mutant host)
    "a286e244-aafb-4d5d-8e33-72f4ab734c59": [("processed", "raster", "cache")],                                       # crops-rainfed (mutant host)
    # ---- the three pinned analysis layers
    "a3d906b7-b129-44c7-ac3e-5861ce664ae9": [("processed", "raster", "cache")],  # all-prod-tomato
    "0932e88f-94ef-451d-b24d-2e04720b82a8": [("processed", "raster", "cache")],  # rainfed-prod-tomato
    "40ab8180-eff6-45e7-a330-59ccc1e03e67": [("processed", "raster", "cache")],  # irr-prod-tomatoes
    # ---- admin-paver: the paver fetches these directly from S3
    "4882948e-2bad-4a48-a870-06382f1b55b7": [("source", "raster", "direct"), ("processed", "raster", "direct")],
}

# Row-referenced source payloads of the pinned layers that no scenario
# fetches (the tool only reads processed_files except for csv); versioned so
# the pinned rows never point outside the fixture (verify-only).
EXTRA_ROW_SOURCES = [
    "a3d906b7-b129-44c7-ac3e-5861ce664ae9",
    "0932e88f-94ef-451d-b24d-2e04720b82a8",
    "40ab8180-eff6-45e7-a330-59ccc1e03e67",
]

# Extra URLs that are not file entries of any dataset row.
EXTRA_URLS = [
    (PRESETS_URL, "cache", "presets.csv: preset-0 default-layer selection"),
]

# URLs the cross-check log may legitimately show that this fixture does not
# version: the hand-seeded maize dataset.
EXPECTED_UNVERSIONED = {
    S3_BASE + "paver-outputs/429d06f0-d37a-4d60-93dc-7b064a7af161",  # all-prod-maize raster
}


def psql(argv, sql):
    cmd = argv + ["-t", "-A", "-v", "ON_ERROR_STOP=1", "-c", sql]
    out = subprocess.run(cmd, capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(f"psql failed: {out.stderr}")
    return out.stdout


def fetch_bytes(url, cache_dir):
    """Versioned payload bytes: prefer the dev-server cache copy (the bytes
    the suite actually consumed), fall back to downloading."""
    key = hashlib.md5(url.encode()).hexdigest()
    cached = os.path.join(cache_dir, key)
    meta = None
    if os.path.exists(cached):
        try:
            with open(cached + ".meta") as f:
                meta = json.load(f)
        except Exception:
            meta = None
        # NB: meta.contentLength may be a string (older cache writer); the
        # dev-server itself coerces with Number() — mirror that exactly.
        try:
            expected = int(meta.get("contentLength")) if meta else None
        except (TypeError, ValueError):
            expected = None
        if expected is not None and expected == os.path.getsize(cached):
            with open(cached, "rb") as f:
                return f.read(), (meta.get("contentType") or "application/octet-stream"), "cache"

    req = urllib.request.Request(url)
    with urllib.request.urlopen(req, timeout=300) as r:
        return r.read(), r.headers.get("Content-Type") or "application/octet-stream", "download"


def flat_key(url):
    path = url.split("EnergyAccess/")[1] if "EnergyAccess/" in url else url.rsplit("/", 1)[1]
    return path.replace("/", "__")


def main():
    import argparse

    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--host", default="/tmp/eae-postgres")
    ap.add_argument("--user", default="maca")
    ap.add_argument("--db", default="eae")
    ap.add_argument("--cache-dir", default=os.path.join(REPO, "cache", "s3-proxy"))
    ap.add_argument("--cross-check-log", default="/tmp/eae-dev-eae-521-adminarea-index-calc.log",
                    help="dev-server log to cross-check the consumed URL set against (optional)")
    args = ap.parse_args()

    argv = ["psql", "-h", args.host, "-U", args.user, "-d", args.db]

    os.makedirs(os.path.join(HERE, "rows"), exist_ok=True)
    os.makedirs(os.path.join(HERE, "files"), exist_ok=True)

    # ---------------------------------------------------------------- rows --
    where = {
        "categories": None,  # filled below: referenced categories
        "geographies": "id IN ('%s')" % "','".join(GEOGRAPHY_IDS),
        "datasets": "geography_id IN ('%s') AND id NOT IN ('%s')" % (
            "','".join(GEOGRAPHY_IDS), "','".join(EXCLUDE_DATASET_IDS)),
        "users": "email IN ('%s')" % "','".join(USER_EMAILS),
    }

    rows = {}
    rows["datasets"] = json_rows(argv, "datasets", where["datasets"])
    cat_ids = sorted({r["category_id"] for r in rows["datasets"]})
    where["categories"] = "id IN ('%s')" % "','".join(cat_ids)
    for table in ("categories", "geographies", "users"):
        rows[table] = json_rows(argv, table, where[table])

    for table, rs in rows.items():
        spec = TABLES[table]
        for r in rs:
            tag_col = spec["tag_column"]
            if r[tag_col] is None:
                r[tag_col] = {}
            r[tag_col][TAG_KEY] = TAG_VALUE
        rs.sort(key=lambda r: r["id"])
        with open(os.path.join(HERE, "rows", table + ".json"), "w") as f:
            json.dump(rs, f, indent=1, sort_keys=True, ensure_ascii=False)
            f.write("\n")
        print(f"rows/{table}.json: {len(rs)} rows")

    by_id = {r["id"]: r for r in rows["datasets"]}

    # --------------------------------------------------------------- bytes --
    files = []

    def add(url, mode, consumer):
        data, content_type, origin = fetch_bytes(url, args.cache_dir)
        name = flat_key(url) + ".gz"
        with open(os.path.join(HERE, "files", name), "wb") as f:
            f.write(gzip.compress(data, 9))
        files.append({
            "url": url,
            "file": "files/" + name,
            "sha256": hashlib.sha256(data).hexdigest(),
            "bytes": len(data),
            "contentType": content_type,
            "served": mode == "cache",
            "origin": origin,
            "consumer": consumer,
        })
        print(f"files/{name}: {len(data)} bytes ({origin}) {consumer}")

    seen = set()

    def add_row_files(did, entries):
        if did in seen:
            return
        seen.add(did)
        r = by_id[did]
        label = r.get("name") or did
        for where_, func, mode in entries:
            files_list = r["source_files"] if where_ == "source" else r["processed_files"]
            f = next((x for x in files_list if x["func"] == func), None)
            if not f:
                sys.exit(f"{label}: no {where_} {func} entry to version")
            add(f["endpoint"], mode, f"{label}: {where_} {func}")

    for did, entries in CONSUMED.items():
        add_row_files(did, entries)

    versioned = {x["url"] for x in files}
    for did in EXTRA_ROW_SOURCES + ["4882948e-2bad-4a48-a870-06382f1b55b7"]:
        r = by_id[did]
        label = r.get("name") or did
        for f in r["source_files"]:
            if f["func"] == "raster" and f["endpoint"] not in versioned:
                versioned.add(f["endpoint"])
                add(f["endpoint"], "direct", f"{label}: source raster (row-referenced, verify-only)")
        for f in r["processed_files"]:
            if f["func"] == "raster" and f["endpoint"] not in versioned:
                versioned.add(f["endpoint"])
                add(f["endpoint"], "direct", f"{label}: processed raster pre-image (row-referenced, verify-only)")

    for url, mode, consumer in EXTRA_URLS:
        add(url, mode, consumer)

    # ---------------------------------------------- log cross-check (proof) --
    if args.cross_check_log and os.path.exists(args.cross_check_log):
        with open(args.cross_check_log) as f:
            log = f.read()
        import re
        logged = {"https://wri-public-data.s3.amazonaws.com/" + u for u in re.findall(r"EnergyAccess/\S+", log)}
        versioned = {x["url"] for x in files}
        unversioned = sorted(u for u in logged if u not in versioned and u not in EXPECTED_UNVERSIONED)
        expected = sorted(u for u in logged if u in EXPECTED_UNVERSIONED)
        for u in expected:
            print("log cross-check: expected-unversioned " + u)
        if unversioned:
            print("WARNING: URLs fetched in the cross-check log but not versioned:")
            for u in unversioned:
                print("  " + u)
        else:
            print("log cross-check: every fetched URL is versioned")

    manifest = {
        "fixture": TAG_VALUE,
        "version": 1,
        "description": (
            "Versioned E2E fixture for the 15 pinned scenarios. Rows are "
            "re-asserted into the database and served payloads into the "
            "dev-server's /s3-proxy cache by seed.py before every suite run."
        ),
        "tables": {t: "rows/" + t + ".json" for t in ("categories", "geographies", "datasets", "users")},
        "excluded_dataset_ids": EXCLUDE_DATASET_IDS,
        "files": sorted(files, key=lambda x: x["url"]),
    }
    with open(os.path.join(HERE, "manifest.json"), "w") as f:
        json.dump(manifest, f, indent=1, sort_keys=True)
        f.write("\n")
    print(f"manifest.json: {len(files)} payload files")


def json_rows(argv, table, where):
    spec = TABLES[table]
    cols = ", ".join(spec["columns"])
    sql = f"SELECT to_jsonb(t)::text FROM (SELECT {cols} FROM {table} WHERE {where}) t"
    # NB: split on "\n" only — splitlines() would also split on U+2028 etc.,
    # which jsonb::text may legally contain inside strings.
    return [json.loads(line) for line in psql(argv, sql).split("\n") if line.strip()]


if __name__ == "__main__":
    main()
