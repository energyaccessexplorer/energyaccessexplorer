#!/usr/bin/env python3
"""Small DB helper for the backfill-translations workflow.

The workflow performs translations via external agents; this script only
queries and persists, so the agent doesn't have to hand-write psql.
"""
import argparse
import glob
import json
import os
import shutil
import subprocess
import sys


def find_psql():
    p = shutil.which("psql")
    if p:
        return p
    matches = sorted(glob.glob("/nix/store/*-postgresql-*/bin/psql"))
    if not matches:
        raise RuntimeError("psql not found on PATH or under /nix/store")
    return matches[0]


def default_dsn():
    host = os.environ.get("PGHOST")
    db = os.environ.get("PGDATABASE", "eae")
    if host:
        return f"host={host} dbname={db}"
    return f"host=127.0.0.1 port=5432 dbname={db}"


def psql_json(psql_bin, dsn, sql):
    out = subprocess.run(
        [psql_bin, dsn, "-t", "-A", "-c", sql],
        check=True, capture_output=True, text=True,
    ).stdout.strip()
    return json.loads(out) if out else []


def missing_rows(psql_bin, dsn, table, source_expr, translations_col, locale):
    sql = f"""
        select coalesce(json_agg(row_to_json(t)), '[]'::json)
        from (
            select id, ({source_expr}) as source_text
            from {table}
            where ({source_expr}) is not null
              and length(trim(({source_expr}))) > 0
              and not (coalesce({translations_col}, '{{}}'::jsonb) ? '{locale}')
        ) t;
    """
    return psql_json(psql_bin, dsn, sql)


def existing_translation_map(psql_bin, dsn, table, source_expr, translations_col):
    """Map of source_text -> {locale: translation} from rows that already
    carry translations for the same English text in this table/column."""
    sql = f"""
        select coalesce(json_agg(row_to_json(t)), '[]'::json)
        from (
            select ({source_expr}) as source_text, {translations_col} as translations
            from {table}
            where ({source_expr}) is not null
              and length(trim(({source_expr}))) > 0
              and {translations_col} is not null
        ) t;
    """
    by_source = {}
    for row in psql_json(psql_bin, dsn, sql):
        slot = by_source.setdefault(row["source_text"], {})
        for locale, text in (row["translations"] or {}).items():
            if text and locale not in slot:
                slot[locale] = text
    return by_source


def dollar_quote(text):
    tag = "tr"
    i = 0
    while f"${tag}{i}$" in text:
        i += 1
    d = f"${tag}{i}$"
    return f"{d}{text}{d}"


def apply_update(psql_bin, dsn, table, translations_col, row_id, locale, translated):
    sql = (
        f"UPDATE {table} SET {translations_col} = "
        f"coalesce({translations_col}, '{{}}'::jsonb) || "
        f"jsonb_build_object('{locale}', {dollar_quote(translated)}) "
        f"WHERE id = '{row_id}';"
    )
    out = subprocess.run(
        [psql_bin, dsn, "-v", "ON_ERROR_STOP=1", "-c", sql],
        capture_output=True, text=True,
    )
    return out.returncode == 0


def cmd_missing(psql_bin, dsn, table, source_expr, translations_col, locale, limit):
    try:
        rows = missing_rows(psql_bin, dsn, table, source_expr, translations_col, locale)
    except subprocess.CalledProcessError as e:
        print(json.dumps({"error": e.stderr.strip() or "psql failed"}))
        return
    if limit:
        rows = rows[:limit]
    print(json.dumps(rows, ensure_ascii=False))


def cmd_existing(psql_bin, dsn, table, source_expr, translations_col):
    try:
        by_source = existing_translation_map(psql_bin, dsn, table, source_expr, translations_col)
    except subprocess.CalledProcessError as e:
        print(json.dumps({"error": e.stderr.strip() or "psql failed"}))
        return
    print(json.dumps(by_source, ensure_ascii=False))


def cmd_query(psql_bin, dsn, table, source_expr, translations_col, source_text, locale):
    sql = (
        f"select ({translations_col}->>'{locale}') as translation "
        f"from {table} "
        f"where ({source_expr}) = {dollar_quote(source_text)} "
        f"and ({translations_col} ? '{locale}') "
        f"limit 1"
    )
    try:
        out = subprocess.run(
            [psql_bin, dsn, "-t", "-A", "-c", sql],
            check=True, capture_output=True, text=True,
        )
    except subprocess.CalledProcessError as e:
        print(json.dumps({"found": False, "error": e.stderr.strip() or "psql failed"}))
        return
    lines = [l for l in out.stdout.splitlines() if l]
    translation = lines[0] if lines else None
    print(json.dumps({"found": translation is not None, "translation": translation}))


def cmd_persist(psql_bin, dsn, table, translations_col, row_id, locale, translated, dry_run):
    if dry_run:
        print(json.dumps({"ok": True, "dry_run": True}))
        return
    try:
        ok = apply_update(psql_bin, dsn, table, translations_col, row_id, locale, translated)
    except subprocess.CalledProcessError as e:
        print(json.dumps({"ok": False, "error": e.stderr.strip() or "psql failed"}))
        return
    print(json.dumps({"ok": ok}))


def cmd_persist_batch(psql_bin, dsn, table, translations_col, locale, dry_run):
    payload = sys.stdin.read()
    try:
        items = json.loads(payload) if payload else []
    except json.JSONDecodeError as e:
        print(json.dumps({"error": f"invalid json: {e}"}))
        return
    if dry_run:
        print(json.dumps({"ok": len(items), "failed": [], "total": len(items), "dry_run": True}))
        return
    ok_count = 0
    failures = []
    for item in items:
        try:
            ok = apply_update(
                psql_bin, dsn, table, translations_col, item["id"], locale, item["translated"]
            )
        except subprocess.CalledProcessError as e:
            failures.append({"id": item.get("id"), "error": e.stderr.strip() or "psql failed"})
            continue
        if ok:
            ok_count += 1
        else:
            failures.append({"id": item.get("id"), "error": "update returned no rows"})
    print(json.dumps({"ok": ok_count, "failed": failures, "total": len(items)}))


def parse_args():
    parser = argparse.ArgumentParser(description="DB tools for the backfill-translations workflow")
    parser.add_argument("--dsn", default=None, help="PostgreSQL connection string")
    parser.add_argument("--dry-run", action="store_true",
                        help="do not write to the database (persist/persist-batch become no-ops)")
    sub = parser.add_subparsers(dest="cmd", required=True)

    for name in ("missing", "existing"):
        p = sub.add_parser(name)
        p.add_argument("--table", required=True)
        p.add_argument("--source-expr", required=True)
        p.add_argument("--translations-col", required=True)
        if name == "missing":
            p.add_argument("--locale", required=True)
            p.add_argument("--limit", type=int, default=0)

    p = sub.add_parser("query")
    p.add_argument("--table", required=True)
    p.add_argument("--source-expr", required=True)
    p.add_argument("--translations-col", required=True)
    p.add_argument("--source-text", required=True)
    p.add_argument("--locale", required=True)

    p = sub.add_parser("persist")
    p.add_argument("--table", required=True)
    p.add_argument("--translations-col", required=True)
    p.add_argument("--id", required=True)
    p.add_argument("--locale", required=True)
    p.add_argument("--translated", required=True)

    p = sub.add_parser("persist-batch")
    p.add_argument("--table", required=True)
    p.add_argument("--translations-col", required=True)
    p.add_argument("--locale", required=True)

    return parser.parse_args()


def main():
    args = parse_args()
    dsn = args.dsn or default_dsn()
    psql_bin = find_psql()

    if args.cmd == "missing":
        cmd_missing(psql_bin, dsn, args.table, args.source_expr, args.translations_col, args.locale, args.limit)
    elif args.cmd == "existing":
        cmd_existing(psql_bin, dsn, args.table, args.source_expr, args.translations_col)
    elif args.cmd == "query":
        cmd_query(psql_bin, dsn, args.table, args.source_expr, args.translations_col, args.source_text, args.locale)
    elif args.cmd == "persist":
        cmd_persist(psql_bin, dsn, args.table, args.translations_col, args.id, args.locale, args.translated, args.dry_run)
    elif args.cmd == "persist-batch":
        cmd_persist_batch(psql_bin, dsn, args.table, args.translations_col, args.locale, args.dry_run)


if __name__ == "__main__":
    main()
