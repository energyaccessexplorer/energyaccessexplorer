#!/usr/bin/env python3
"""Idempotent seeder for the versioned E2E fixture (features/fixtures/).

Run this BEFORE every suite run (the runner/CI pre-command — see README.md):

    python3 features/fixtures/seed.py            # re-assert rows, auth user, payload bytes
    python3 features/fixtures/seed.py --verify   # report drift, write nothing
    python3 features/fixtures/seed.py --clean    # remove the fixture rows/user/payloads

What seeding does, in one pass:

  1. UPSERTS every row in rows/*.json by its fixed id — the categories, the
     two geographies, the datasets and the login user — re-asserting the
     versioned content (translations and index config included) against
     catalog churn in whatever database is targeted.  Only columns that exist
     in the target schema are written; anything the schema lacks is reported.
     Rows that occupy a fixture row's unique key (categories.name,
     datasets.(geography,name), users.email) under a DIFFERENT id are churn:
     they are deleted first so the upsert cannot fail, and reported.
  2. ENSURES the fixture login exists in the local Supabase Auth service
     (GoTrue) with the configured password, via its admin API with the
     service-role key.  public.users is the source of truth for the EAE role;
     the role_sync trigger propagates it to auth.users.raw_app_meta_data.
  3. UPLOADS every versioned payload into the local Supabase Storage bucket
     the URL maps to (wri-public-data / energyaccess-storage), at the key the
     URL names, and verifies it by SHA-256.  dev-server.js serves S3 URLs
     from these buckets; its read-through fetches from S3 only when an object
     is absent locally.

Audit columns (created, created_by, updated, updated_by) are trigger-managed
(before_any_create / before_any_update) and deliberately untouched.

Fixture rows are tagged `"e2e_fixture": "features/fixtures"` inside the
free-form jsonb slots datasets.metadata / geographies.configuration /
users.about / categories.analysis, so manual cleanup is one DELETE per table
(`--clean` does exactly that; categories shared with non-fixture datasets are
kept and reported).
"""

import gzip
import hashlib
import json
import os
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from export import TABLES, TAG_KEY  # noqa: E402  (shared schema map)

REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
MANIFEST = json.load(open(os.path.join(HERE, "manifest.json")))
TAG_VALUE = MANIFEST["fixture"]

DEFAULT_PSQL_HOST = "/tmp/eae-postgres"
DEFAULT_PSQL_USER = "maca"
DEFAULT_PSQL_DB = "eae_supabase"
DEFAULT_STORAGE_URL = "http://127.0.0.1:54332"
DEFAULT_AUTH_URL = "http://127.0.0.1:54331"
DEFAULT_QA_PASSWORD = "eae-local-only-qa-password"

# Scalar column kinds not covered by TABLES' json/array classification.
SCALAR_KINDS = {
    "id": "text", "category_id": "text", "geography_id": "text",
    "parent_id": "text", "email": "text", "rwid": "text", "role": "text",
    "name": "text", "name_long": "text", "unit": "text", "description": "text",
    "notification_interval": "text", "notification_latest": "date",
    "adm": "int", "resolution": "int", "area": "bigint",
    "flagged": "bool", "mutant": "bool", "disabled": "bool", "private": "bool",
}
ARRAY_TYPES = {
    "double precision": "double precision",
    "environments": "environments",
    "epiphet": "epiphet",
}


def die(message, code=1):
    print(f"seed failed: {message}", file=sys.stderr)
    sys.exit(code)


def q(value):
    """SQL string literal (standard_conforming_strings: only ' needs care)."""
    return "'" + str(value).replace("'", "''") + "'"


def lit(column, value, spec):
    if value is None:
        return "NULL"
    if column in spec["json_columns"]:
        return q(json.dumps(value, ensure_ascii=False)) + "::jsonb"
    if column in spec["array_columns"]:
        if not value:
            return "ARRAY[]::" + ARRAY_TYPES[spec["array_columns"][column]] + "[]"
        inner = ", ".join(q(v) if spec["array_columns"][column] != "double precision" else repr(v) for v in value)
        return "ARRAY[" + inner + "]::" + ARRAY_TYPES[spec["array_columns"][column]] + "[]"
    kind = SCALAR_KINDS.get(column, "text")
    if kind == "bool":
        return "TRUE" if value else "FALSE"
    if kind in ("int", "bigint"):
        return str(value)
    return q(value)


def load_rows(table):
    with open(os.path.join(HERE, MANIFEST["tables"][table])) as f:
        return json.load(f)


def displacement_sql(table, row):
    """Delete churn rows squatting on a fixture row's unique key (different
    id) so the upsert cannot fail.  No-op when there is no squatter."""
    if table == "categories":
        return (f"DELETE FROM categories WHERE id <> {q(row['id'])} AND name = {q(row['name'])};",
                f"categories.name={row['name']}")
    return None, None


def dataset_displacement_sql(row):
    clauses = []
    if row.get("name") is not None:
        clauses.append(f"name = {q(row['name'])}")
    if row.get("name_long") is not None:
        clauses.append(f"name_long = {q(row['name_long'])}")
    if not clauses:
        return None, None
    return (f"DELETE FROM datasets WHERE id <> {q(row['id'])} AND geography_id = {q(row['geography_id'])} "
            f"AND ({' OR '.join(clauses)});",
            f"datasets({row.get('name') or row.get('name_long')})")


def upsert_sql(table, row, columns):
    spec = TABLES[table]
    values = ", ".join(lit(c, row.get(c), spec) for c in columns)
    sets = ", ".join(f"{c} = EXCLUDED.{c}" for c in columns if c != "id")
    return (f"INSERT INTO {table} ({', '.join(columns)}) VALUES ({values}) "
            f"ON CONFLICT (id) DO UPDATE SET {sets};")


def run_psql(argv, statements):
    # -t -A: raw tuples only, so verify queries can parse stdout
    cmd = argv + ["-t", "-A", "-q", "-v", "ON_ERROR_STOP=1", "-f", "-"]
    out = subprocess.run(cmd, input="\n".join(statements) + "\n", capture_output=True, text=True)
    if out.returncode != 0:
        die(f"psql:\n{out.stderr}")
    return out


_DB_COLUMNS = {}


def db_columns(argv, table):
    if table not in _DB_COLUMNS:
        out = run_psql(argv, [
            "SELECT column_name FROM information_schema.columns "
            f"WHERE table_schema = 'public' AND table_name = {q(table)} "
            "ORDER BY ordinal_position;"
        ])
        cols = [line.strip() for line in out.stdout.splitlines() if line.strip()]
        if not cols:
            die(f"table public.{table} not found in target database")
        _DB_COLUMNS[table] = cols
    return _DB_COLUMNS[table]


def fixture_columns(argv, table):
    actual = set(db_columns(argv, table))
    wanted = TABLES[table]["columns"]
    present = [c for c in wanted if c in actual]
    missing = [c for c in wanted if c not in actual]
    return present, missing


def report_column_drift(argv):
    notes = []
    for table in ("categories", "geographies", "datasets", "users"):
        _, missing = fixture_columns(argv, table)
        if missing:
            notes.append(f"{table}: columns absent from the local schema, not seeded/verified: {', '.join(missing)}")
    for line in notes:
        print("fixtures: note: " + line)
    return notes


# ---------------------------------------------------------------- auth ------

def find_keys_file(explicit=None):
    candidates = []
    if explicit:
        candidates.append(explicit)
    for var in ("EAE_SUPABASE_KEYS_FILE", "EAE_KEYS_FILE"):
        v = os.environ.get(var)
        if v:
            candidates.append(v)
    candidates.append(os.path.join(REPO, "data", "supabase", "keys.env"))
    try:
        common = subprocess.check_output(
            ["git", "-C", REPO, "rev-parse", "--git-common-dir"],
            text=True, stderr=subprocess.DEVNULL).strip()
        if common:
            if not os.path.isabs(common):
                common = os.path.join(REPO, common)
            main = os.path.dirname(os.path.abspath(common))
            candidates.append(os.path.join(main, "data", "supabase", "keys.env"))
    except (subprocess.CalledProcessError, OSError):
        pass
    parent = os.path.dirname(REPO)
    if os.path.isdir(parent):
        try:
            for entry in sorted(os.listdir(parent)):
                candidates.append(os.path.join(parent, entry, "data", "supabase", "keys.env"))
        except OSError:
            pass
    for path in candidates:
        if path and os.path.isfile(path):
            return path
    return None


def read_keys(path):
    keys = {}
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            keys[k.strip()] = v.strip()
    return keys


def service_role_key(args):
    val = os.environ.get("SUPABASE_SERVICE_ROLE_KEY")
    if val:
        return val
    path = find_keys_file(args.keys_file)
    if not path:
        die("No Supabase keys file found (set EAE_SUPABASE_KEYS_FILE or SUPABASE_SERVICE_ROLE_KEY; "
            "expected data/supabase/keys.env in the main checkout)", code=2)
    keys = read_keys(path)
    val = keys.get("SUPABASE_SERVICE_ROLE_KEY")
    if not val:
        die(f"{path} has no SUPABASE_SERVICE_ROLE_KEY", code=2)
    return val


def auth_call(args, service_key, method, path, body=None):
    url = args.auth_url.rstrip("/") + "/admin" + path
    headers = {
        "apikey": service_key,
        "Authorization": f"Bearer {service_key}",
        "Content-Type": "application/json",
    }
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            payload = json.loads(raw) if raw else {}
        except ValueError:
            payload = {"raw": raw.decode(errors="replace")}
        return e.code, payload
    except urllib.error.URLError as e:
        die(f"Auth service at {args.auth_url} unreachable: {e.reason}", code=2)


def auth_users(args, service_key):
    status, body = auth_call(args, service_key, "GET", "/users?page=1&per_page=1000")
    if status != 200:
        die(f"Auth admin list failed ({status}): {body}", code=2)
    if isinstance(body, list):
        return body
    return body.get("users", [])


def ensure_auth_user(args, service_key, user_row):
    email = (user_row.get("email") or "").lower()
    uid = user_row["id"]
    role = user_row.get("role") or "director"
    password = args.password

    existing = None
    for u in auth_users(args, service_key):
        if (u.get("email") or "").lower() != email:
            continue
        if u.get("id") == uid:
            existing = u
        else:
            status, body = auth_call(args, service_key, "DELETE", f"/users/{u['id']}")
            if status not in (200, 204):
                die(f"Auth admin could not remove churn user {u['id']} for {email} ({status}): {body}")
            print(f"fixtures: removed Auth user {u['id']} squatting on {email}")

    if existing is None:
        payload = {
            "id": uid,
            "email": user_row["email"],
            "password": password,
            "email_confirm": True,
            "app_metadata": {"role": role},
        }
        status, body = auth_call(args, service_key, "POST", "/users", payload)
        if status not in (200, 201):
            die(f"Auth admin create for {email} failed ({status}): {body}")
        if body.get("id") not in (None, uid):
            die(f"Auth admin created unexpected id {body.get('id')} (wanted {uid})")
    else:
        meta = dict(existing.get("app_metadata") or {})
        meta["role"] = role
        payload = {"password": password, "email_confirm": True, "app_metadata": meta}
        status, body = auth_call(args, service_key, "PUT", f"/users/{uid}", payload)
        if status not in (200, 204):
            die(f"Auth admin update for {email} failed ({status}): {body}")

    status, body = auth_call(args, service_key, "GET", f"/users/{uid}")
    if status != 200:
        die(f"Auth user {uid} not readable after seeding ({status}): {body}")
    if (body.get("email") or "").lower() != email or (body.get("app_metadata") or {}).get("role") != role:
        die(f"Auth user {uid} did not end up with email={email} role={role}: {body}")


def auth_verify(args, service_key, user_row):
    drift = []
    email = (user_row.get("email") or "").lower()
    uid = user_row["id"]
    role = user_row.get("role") or "director"
    status, body = auth_call(args, service_key, "GET", f"/users/{uid}")
    if status == 404:
        drift.append(f"auth user {uid} ({email}): missing from local Auth (run seed.py)")
        return drift
    if status != 200:
        drift.append(f"auth user {uid} ({email}): Auth admin answered {status} ({body})")
        return drift
    if (body.get("email") or "").lower() != email:
        drift.append(f"auth user {uid}: email is {body.get('email')!r}, expected {email!r}")
    got_role = (body.get("app_metadata") or {}).get("role")
    if got_role != role:
        drift.append(f"auth user {uid}: app_metadata.role is {got_role!r}, expected {role!r}")
    return drift


# ------------------------------------------------------------- storage ------

def storage_target(url):
    u = urllib.parse.urlparse(url)
    host = (u.hostname or "").lower()
    path = urllib.parse.unquote(u.path).lstrip("/")
    if host == "s3.amazonaws.com":
        bucket, _, key = path.partition("/")
        if bucket and key:
            return bucket, key
    elif host.endswith(".s3.amazonaws.com"):
        bucket = host[: -len(".s3.amazonaws.com")]
        if bucket and path:
            return bucket, path
    die(f"no local Storage bucket/key mapping for manifest URL: {url}")


def encode_key(key):
    return "/".join(urllib.parse.quote(seg, safe="") for seg in key.split("/"))


def storage_object_url(args, bucket, key, public=True):
    base = args.storage_url.rstrip("/")
    prefix = "/object/public" if public else "/object"
    return f"{base}{prefix}/{urllib.parse.quote(bucket, safe='')}/{encode_key(key)}"


def storage_get(args, bucket, key):
    url = storage_object_url(args, bucket, key, public=True)
    try:
        with urllib.request.urlopen(url, timeout=120) as r:
            return r.read()
    except urllib.error.HTTPError as e:
        if e.code in (400, 404):
            return None
        if e.code == 500:
            return None
        die(f"Storage GET {bucket}/{key} failed ({e.code}): {e.read()[:200]!r}", code=2)
    except urllib.error.URLError as e:
        die(f"Storage service at {args.storage_url} unreachable: {e.reason}", code=2)


def storage_put(args, service_key, bucket, key, data, content_type):
    url = storage_object_url(args, bucket, key, public=False)
    req = urllib.request.Request(url, data=data, method="POST", headers={
        "apikey": service_key,
        "Authorization": f"Bearer {service_key}",
        "Content-Type": content_type or "application/octet-stream",
        "Content-Length": str(len(data)),
        "x-upsert": "true",
    })
    try:
        with urllib.request.urlopen(req, timeout=300) as r:
            r.read()
    except urllib.error.HTTPError as e:
        die(f"Storage upload {bucket}/{key} failed ({e.code}): {e.read()[:300]!r}")
    except urllib.error.URLError as e:
        die(f"Storage service at {args.storage_url} unreachable: {e.reason}", code=2)


def storage_delete(args, service_key, bucket, key):
    url = storage_object_url(args, bucket, key, public=False)
    req = urllib.request.Request(url, method="DELETE", headers={
        "apikey": service_key,
        "Authorization": f"Bearer {service_key}",
    })
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            r.read()
            return True
    except urllib.error.HTTPError as e:
        if e.code in (400, 404):
            return False
        die(f"Storage delete {bucket}/{key} failed ({e.code}): {e.read()[:200]!r}")
    except urllib.error.URLError as e:
        die(f"Storage service at {args.storage_url} unreachable: {e.reason}", code=2)


def payload_bytes(entry):
    path = os.path.join(HERE, entry["file"])
    data = gzip.open(path, "rb").read()
    digest = hashlib.sha256(data).hexdigest()
    if digest != entry["sha256"]:
        die(f"{entry['file']}: versioned bytes no longer match manifest (did someone edit the fixture?)")
    return data, digest


def storage_assert(args, service_key, quiet=False):
    written = unchanged = 0
    for entry in MANIFEST["files"]:
        data, digest = payload_bytes(entry)
        bucket, key = storage_target(entry["url"])
        current = storage_get(args, bucket, key)
        if current is not None and hashlib.sha256(current).hexdigest() == digest:
            unchanged += 1
            continue
        storage_put(args, service_key, bucket, key, data, entry.get("contentType"))
        check = storage_get(args, bucket, key)
        if check is None or hashlib.sha256(check).hexdigest() != digest:
            die(f"Storage upload of {entry['url']} did not verify by hash")
        written += 1
    return written, unchanged


def storage_verify(args):
    drift = []
    for entry in MANIFEST["files"]:
        bucket, key = storage_target(entry["url"])
        data = storage_get(args, bucket, key)
        if data is None:
            drift.append(f"bytes {entry['url']}: not in local Storage bucket/key {bucket}/{key} (run seed.py)")
        elif hashlib.sha256(data).hexdigest() != entry["sha256"]:
            drift.append(f"bytes {entry['url']}: local Storage copy differs from the versioned bytes")
    return drift


def remote_verify():
    import urllib.request
    drift = []
    for entry in MANIFEST["files"]:
        try:
            with urllib.request.urlopen(entry["url"], timeout=300) as r:
                data = r.read()
        except Exception as e:
            drift.append(f"remote {entry['url']}: unreachable ({e})")
            continue
        if hashlib.sha256(data).hexdigest() != entry["sha256"]:
            drift.append(f"remote {entry['url']}: live bytes differ from the versioned bytes")
    return drift


# ------------------------------------------------------------------- db ------

def db_verify(argv):
    """Compare DB rows against the versioned rows; returns drift lines."""
    drift = []
    for table in ("categories", "geographies", "datasets", "users"):
        spec = TABLES[table]
        cols, _ = fixture_columns(argv, table)
        fixture = {r["id"]: r for r in load_rows(table)}
        ids = "', '".join(fixture)
        out = run_psql(argv, [f"SELECT to_jsonb(t)::text FROM (SELECT {', '.join(cols)} FROM {table} WHERE id IN ('{ids}')) t;"])
        db = {}
        for line in out.stdout.split("\n"):
            if line.strip():
                r = json.loads(line)
                db[r["id"]] = r
        for rid, want in fixture.items():
            got = db.get(rid)
            if got is None:
                drift.append(f"{table} {rid}: missing from database")
                continue
            for col in cols:
                if col == "id":
                    continue
                if got.get(col) != want.get(col):
                    drift.append(f"{table} {rid}: {col} differs (db={got.get(col)!r} fixture={want.get(col)!r})")
        # churn squatting on fixture unique keys
        for row in fixture.values():
            if table == "categories":
                out = run_psql(argv, [f"SELECT id FROM categories WHERE id <> {q(row['id'])} AND name = {q(row['name'])};"])
                for other in out.stdout.split():
                    drift.append(f"categories: churn row {other} squats on name {row['name']}")
            elif table == "datasets":
                sql_d, _ = dataset_displacement_sql(row)
                if sql_d:
                    out = run_psql(argv, [sql_d.replace("DELETE FROM", "SELECT id FROM")])
                    for other in out.stdout.split():
                        drift.append(f"datasets: churn row {other} squats on {row.get('name') or row.get('name_long')}")
            elif table == "users":
                out = run_psql(argv, [f"SELECT id FROM users WHERE id <> {q(row['id'])} AND email = {q(row['email'])};"])
                for other in out.stdout.split():
                    drift.append(f"users: churn row {other} squats on {row['email']}")
    return drift


def remaining(argv):
    """Fixture rows still present per table (post-clean reporting)."""
    left = []
    for table in ("categories", "geographies", "datasets", "users"):
        rows = load_rows(table)
        ids = "', '".join(r["id"] for r in rows)
        out = run_psql(argv, [f"SELECT id FROM {table} WHERE id IN ('{ids}');"])
        names = {r["id"]: (r.get("name") or r.get("name_long") or r.get("email") or r["id"]) for r in rows}
        for rid in out.stdout.split():
            left.append(f"{table}: {names.get(rid, rid)} ({rid}) kept")
    return left


def clean(argv, args, service_key):
    # Guarded deletes: rows that non-fixture state still references are kept
    # and reported — cleanup must never destroy state this fixture does not own.
    tag = f"->>{q(TAG_KEY)} = {q(TAG_VALUE)}"
    statements = [
        f"DELETE FROM datasets WHERE metadata{tag};",
        f"DELETE FROM categories WHERE analysis{tag} "
        f"AND NOT EXISTS (SELECT 1 FROM datasets WHERE category_id = categories.id);",
        f"DELETE FROM geographies WHERE configuration{tag} "
        f"AND NOT EXISTS (SELECT 1 FROM datasets WHERE geography_id = geographies.id) "
        f"AND NOT EXISTS (SELECT 1 FROM snapshots WHERE geography_id = geographies.id);",
        f"DELETE FROM users WHERE about{tag} "
        f"AND NOT EXISTS (SELECT 1 FROM snapshots WHERE user_id = users.id) "
        f"AND NOT EXISTS (SELECT 1 FROM datasets_permissions WHERE user_id = users.id) "
        f"AND NOT EXISTS (SELECT 1 FROM follows WHERE user_id = users.id);",
    ]
    run_psql(argv, statements)
    left = remaining(argv)

    user_row = load_rows("users")[0]
    still_there = run_psql(argv, [f"SELECT id FROM users WHERE id = {q(user_row['id'])};"])
    if still_there.stdout.strip():
        print(f"fixtures: Auth user for {user_row['email']} kept (public.users row still referenced)")
    else:
        status, body = auth_call(args, service_key, "GET", f"/users/{user_row['id']}")
        if status == 200:
            status, body = auth_call(args, service_key, "DELETE", f"/users/{user_row['id']}")
            if status not in (200, 204):
                print(f"fixtures: could not remove Auth user {user_row['id']} ({status}): {body}")
            else:
                print(f"fixtures: removed Auth user {user_row['email']} ({user_row['id']})")
        elif status != 404:
            print(f"fixtures: Auth user lookup answered {status}: {body}")

    deleted = absent = 0
    for entry in MANIFEST["files"]:
        bucket, key = storage_target(entry["url"])
        if storage_delete(args, service_key, bucket, key):
            deleted += 1
        else:
            absent += 1
    print(f"fixtures: Storage clean done; {deleted} payload object(s) removed, {absent} already absent")

    print(f"fixtures: clean done; {len(left)} fixture rows kept (still referenced by non-fixture rows)")
    for line in left:
        print("  " + line)


def main():
    import argparse
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--host", default=DEFAULT_PSQL_HOST)
    ap.add_argument("--user", default=DEFAULT_PSQL_USER)
    ap.add_argument("--db", default=DEFAULT_PSQL_DB)
    ap.add_argument("--storage-url", default=os.environ.get("EAE_SUPABASE_STORAGE_URL", DEFAULT_STORAGE_URL),
                    help="local Supabase Storage base URL (default %(default)s)")
    ap.add_argument("--auth-url", default=os.environ.get("EAE_SUPABASE_AUTH_URL", DEFAULT_AUTH_URL),
                    help="local Supabase Auth base URL (default %(default)s)")
    ap.add_argument("--keys-file", default=None,
                    help="keys.env with SUPABASE_SERVICE_ROLE_KEY (default: main checkout's data/supabase/keys.env)")
    ap.add_argument("--password", default=os.environ.get("EAE_QA_PASSWORD", DEFAULT_QA_PASSWORD),
                    help="password for the fixture Auth user (default: $EAE_QA_PASSWORD or a local-only string)")
    ap.add_argument("--verify", action="store_true", help="report drift without writing")
    ap.add_argument("--remote", action="store_true", help="with --verify: also hash the live remote S3 payloads")
    ap.add_argument("--clean", action="store_true", help="remove the fixture rows, Auth user and Storage payloads")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()
    argv = ["psql", "-h", args.host, "-U", args.user, "-d", args.db]
    service_key = service_role_key(args)
    user_row = load_rows("users")[0]

    if args.clean:
        return clean(argv, args, service_key)

    report_column_drift(argv)

    if args.verify:
        drift = db_verify(argv) + auth_verify(args, service_key, user_row) + storage_verify(args)
        if args.remote:
            drift += remote_verify()
        if drift:
            print(f"fixtures: DRIFT ({len(drift)} findings)")
            for line in drift:
                print("  " + line)
            sys.exit(1)
        print("fixtures: verified, no drift (rows, Auth user, local Storage payload hashes)")
        return

    statements = ["BEGIN;"]
    for table in ("categories", "geographies", "datasets"):
        cols, _ = fixture_columns(argv, table)
        for row in load_rows(table):
            sql = (dataset_displacement_sql(row)[0] if table == "datasets"
                   else displacement_sql(table, row)[0] if table == "categories" else None)
            if sql:
                statements.append(sql)
            statements.append(upsert_sql(table, row, cols))
    # upgrade_check_* reads auth.uid() through rls.current_user_role(), which
    # is guest for the psql superuser; replica mode lets the fixture set the
    # director role, and the Auth admin call below writes the matching claim.
    statements.append("SET LOCAL session_replication_role = replica;")
    cols, _ = fixture_columns(argv, "users")
    for row in load_rows("users"):
        statements.append(f"DELETE FROM users WHERE id <> {q(row['id'])} AND email = {q(row['email'])};")
        statements.append(upsert_sql("users", row, cols))
    statements.append("SET LOCAL session_replication_role = origin;")
    statements.append("COMMIT;")
    run_psql(argv, statements)

    ensure_auth_user(args, service_key, user_row)
    written, unchanged = storage_assert(args, service_key, quiet=args.quiet)
    n_rows = sum(len(load_rows(t)) for t in ("categories", "geographies", "datasets", "users"))
    print(f"fixtures: {n_rows} rows upserted ({len(TABLES)} tables), "
          f"Auth user {user_row['email']} ensured (role {user_row.get('role')}), "
          f"{written + unchanged} payloads asserted in local Storage ({written} written, {unchanged} unchanged)")


if __name__ == "__main__":
    main()
