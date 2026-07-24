#!/usr/bin/env python3
import argparse
import glob
import json
import os
import shutil
import subprocess
import sys
import tempfile

FIELD_MAPPINGS = [
    ("datasets", "metadata->>'description'", "description_translations"),
    ("datasets", "metadata->>'cautions'", "cautions_translations"),
    ("datasets", "metadata->>'sources'", "sources_translations"),
    ("datasets", "metadata->>'license'", "license_translations"),
    ("datasets", "metadata->>'suggested_citation'", "suggested_citation_translations"),
    ("categories", "description", "description_translations"),
]


def find_psql():
    p = shutil.which("psql")
    if p:
        return p
    matches = sorted(glob.glob("/nix/store/*-postgresql-*/bin/psql"))
    if not matches:
        raise RuntimeError("psql not found on PATH or under /nix/store")
    return matches[0]


def find_translator(locale):
    name = f"translate-en-{locale}"
    p = shutil.which(name)
    if p:
        return p
    matches = glob.glob(f"/nix/store/*-{name}/bin/{name}")
    if not matches:
        raise RuntimeError(f"{name} not found on PATH or under /nix/store")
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


def missing_rows(psql_bin, dsn, table, source_expr, translations_col, locale, public_only):
    deployment_filter = "'public' = any(deployment) and" if public_only and table == "datasets" else ""
    sql = f"""
        select coalesce(json_agg(row_to_json(t)), '[]'::json)
        from (
            select id, ({source_expr}) as source_text
            from {table}
            where {deployment_filter}
                  ({source_expr}) is not null
              and length(trim(({source_expr}))) > 0
              and not (coalesce({translations_col}, '{{}}'::jsonb) ? '{locale}')
        ) t;
    """
    return psql_json(psql_bin, dsn, sql)


def dollar_quote(text):
    tag = "tr"
    i = 0
    while f"${tag}{i}$" in text:
        i += 1
    d = f"${tag}{i}$"
    return f"{d}{text}{d}"


def translate(translator_bin, text):
    out = subprocess.run(
        [translator_bin, text], check=True, capture_output=True, text=True,
    ).stdout.strip()
    return out


def translate_cached(translator_bin, text, cache):
    if text not in cache:
        cache[text] = translate(translator_bin, text)
    return cache[text]


def main():
    parser = argparse.ArgumentParser(description="Backfill missing dataset/category translations using a local model")
    parser.add_argument("--locale", default="fr")
    parser.add_argument("--dsn", default=None)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--all-deployments", action="store_true", help="backfill datasets in every deployment, not just 'public'")
    args = parser.parse_args()

    dsn = args.dsn or default_dsn()
    psql_bin = find_psql()
    translator_bin = find_translator(args.locale)
    public_only = not args.all_deployments

    print(f"dsn: {dsn}")
    print(f"translator: {translator_bin}")
    print(f"scope: {'all deployments' if args.all_deployments else 'public deployment only'}")

    cache = {}
    updates = []
    for table, source_expr, translations_col in FIELD_MAPPINGS:
        rows = missing_rows(psql_bin, dsn, table, source_expr, translations_col, args.locale, public_only)
        distinct = len({row["source_text"] for row in rows})
        print(f"{table}.{translations_col}: {len(rows)} missing '{args.locale}' ({distinct} distinct texts)")

        for row in rows:
            translated = translate_cached(translator_bin, row["source_text"], cache)
            print(f"  {row['id']}: {row['source_text'][:60]!r} -> {translated[:60]!r}")
            updates.append(
                f"UPDATE {table} SET {translations_col} = "
                f"coalesce({translations_col}, '{{}}'::jsonb) || "
                f"jsonb_build_object('{args.locale}', {dollar_quote(translated)}) "
                f"WHERE id = '{row['id']}';"
            )

    if not updates:
        print("Nothing to backfill.")
        return

    if args.dry_run:
        print(f"\nDry run: {len(updates)} update(s) generated, not applied.")
        return

    sql = "\\set ON_ERROR_STOP on\nBEGIN;\n" + "\n".join(updates) + "\nCOMMIT;\n"
    with tempfile.NamedTemporaryFile("w", suffix=".sql", delete=False) as f:
        f.write(sql)
        sql_path = f.name

    try:
        subprocess.run([psql_bin, dsn, "-f", sql_path], check=True)
    finally:
        os.unlink(sql_path)

    print(f"\nApplied {len(updates)} update(s). Re-checking...")

    remaining = 0
    for table, source_expr, translations_col in FIELD_MAPPINGS:
        rows = missing_rows(psql_bin, dsn, table, source_expr, translations_col, args.locale, public_only)
        remaining += len(rows)
        print(f"{table}.{translations_col}: {len(rows)} still missing '{args.locale}'")

    if remaining:
        print(f"\n{remaining} translation(s) still missing.")
        sys.exit(1)

    print("\nNo missing translations remain.")


if __name__ == "__main__":
    main()
