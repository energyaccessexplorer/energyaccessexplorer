import json
import subprocess
import sys

DSN = "host=127.0.0.1 port=5433 dbname=eae user=eae"
TABLE = "datasets"
SOURCE_EXPR = "metadata->>'sources'"
TRANS_COL = "sources_translations"
LOCALE = "zh"
CHUNK_PATH = "/tmp/eae-sources-chunks/zh/chunk-5.json"

def query(source_text):
    cmd = [
        "python3", "scripts/translation_backfill_tools.py",
        "--dsn", DSN,
        "query",
        "--table", TABLE,
        "--source-expr", SOURCE_EXPR,
        "--translations-col", TRANS_COL,
        "--source-text", source_text,
        "--locale", LOCALE,
    ]
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode != 0:
        print(f"query failed: {result.stderr}", file=sys.stderr)
        raise RuntimeError(f"query failed: {result.stderr}")
    return json.loads(result.stdout)

with open(CHUNK_PATH) as f:
    rows = json.load(f)

cached = []
missing = []
for row in rows:
    try:
        res = query(row["source_text"])
    except Exception as e:
        print(f"Error querying {row['id']}: {e}", file=sys.stderr)
        raise
    if res.get("found"):
        cached.append({"id": row["id"], "translated": res["translation"]})
    else:
        missing.append(row)

print(f"cached: {len(cached)}")
print(f"missing: {len(missing)}")

with open("/tmp/chunk-5-cached.json", "w") as f:
    json.dump(cached, f, ensure_ascii=False, indent=2)

with open("/tmp/chunk-5-missing.json", "w") as f:
    json.dump(missing, f, ensure_ascii=False, indent=2)

print("Wrote /tmp/chunk-5-cached.json and /tmp/chunk-5-missing.json")
