#!/usr/bin/env python3
"""Writes the repave and originals reports for one MIGRATE_DIR:
reports/<stamp>/{re-encoded,repaved,all}.tsv and summary.txt.

re-encoded   rasters re-encoded from their published file
repaved      rasters rebuilt from their recorded parameters
all          both, plus every file copied as it is
"""
import collections
import csv
import datetime
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
report_dir = root / "reports" / datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
report_dir.mkdir(parents=True, exist_ok=False)


def latest(name):
    path = root / name
    entries = {}
    if not path.exists():
        return []
    with path.open() as f:
        for number, line in enumerate(f, 1):
            if not line.strip():
                continue
            try:
                entry = json.loads(line)
            except json.JSONDecodeError as e:
                raise SystemExit(f"{path}:{number}: {e}")
            entries[(entry.get("old", ""), entry.get("geography") or "")] = entry
    return list(entries.values())


rasters = latest("manifest.jsonl")
copies = latest("copies.jsonl")
groups = {
    "re-encoded": [e for e in rasters if e.get("routine") == "re-encode"],
    "repaved": [e for e in rasters if e.get("routine") not in (None, "", "re-encode", "copy")],
    "all": rasters + copies,
}
fields = [
    "status", "routine", "dataset", "geography", "root", "old", "new",
    "old_bytes", "new_bytes", "old_bands", "new_bands", "copied",
    "peak_rss_bytes", "cpu_user_s", "cpu_sys_s", "wall_s", "error", "warning",
]

summary = []
for name, entries in groups.items():
    path = report_dir / f"{name}.tsv"
    with path.open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=fields, delimiter="\t", extrasaction="ignore")
        writer.writeheader()
        writer.writerows(sorted(entries, key=lambda e: (e.get("dataset") or "", e.get("geography") or "", e.get("old") or "")))

    statuses = collections.Counter(e.get("status", "unknown") for e in entries)
    routines = collections.Counter(e.get("routine", "unknown") for e in entries)
    complete = [e for e in entries if e.get("status") in ("done", "verified")]
    before = sum(e.get("old_bytes", 0) for e in complete)
    after = sum(e.get("new_bytes", 0) for e in complete)
    summary.append(f"{name}: {len(entries)} files")
    summary.append("  routines: " + (", ".join(f"{k}={v}" for k, v in sorted(routines.items())) or "none"))
    summary.append("  statuses: " + (", ".join(f"{k}={v}" for k, v in sorted(statuses.items())) or "none"))
    summary.append(f"  completed bytes: {before} -> {after}")
    summary.append(f"  rows: {path}")

(report_dir / "summary.txt").write_text("\n".join(summary) + "\n")
print("\n".join(summary))
print(f"Report directory: {report_dir}")
