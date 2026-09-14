#!/usr/bin/env python3
"""Self-test for raster_bands_backfill.py.

The backfill is a one-shot production migration, so the point of this file is
that its safety properties are checkable WITHOUT touching production:

  * it builds its own GDAL fixtures in a temp dir (a coarse "legacy" raster and
    the finer source it was cut from);
  * it imports the real script and drives the real process_file() and State,
    with http_get / head_object / sigv4_put replaced by stubs -- so no S3
    request of any kind is made, and --upload never reaches AWS;
  * it asserts the properties argued for in the review notes
    (notes/EAE-500/backfill-review.md -- a local, untracked working note):
    rebuild correctness, content-based and marker-based idempotency, --force,
    the src==dst guard, the band-1 proof, the pre-image ordering (fail-closed),
    If-Match, the malformed-input refusals, and the state cache under
    concurrency.

Usage:
    python3 scripts/raster_bands_backfill_selftest.py          # offline, no network
    python3 scripts/raster_bands_backfill_selftest.py --keep   # keep the temp dir

Requires the GDAL binaries the backfill itself needs: gdalinfo, gdalwarp,
gdalbuildvrt, gdal_translate, gdal_calc.py.
"""

import argparse
import contextlib
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import types

HERE = os.path.dirname(os.path.abspath(__file__))
BACKFILL = os.path.join(HERE, "raster_bands_backfill.py")


def load_backfill():
    spec = importlib.util.spec_from_file_location("raster_bands_backfill", BACKFILL)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["raster_bands_backfill"] = mod
    spec.loader.exec_module(mod)
    return mod


results = []


def check(name, ok, detail=""):
    results.append((name, ok, detail))
    print(f"  {'PASS' if ok else 'FAIL'}  {name}" + (f"   [{detail}]" if detail else ""))


def gdal(cmd):
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        sys.exit(f"fixture command failed: {' '.join(cmd)}\n{p.stderr.strip()}")
    return p


def build_fixtures(d):
    """A 40x40 constant source plus the 20x20 single-band file cut from it."""
    gdal(["gdal_create", "-of", "GTiff", "-outsize", "40", "40", "-bands", "1",
          "-ot", "Float32", "-a_srs", "EPSG:3857", "-a_ullr", "0", "4000", "4000", "0",
          "-a_nodata", "-9999", "-burn", "1.0", f"{d}/source.tif"])
    gdal(["gdalwarp", "-q", "-r", "near", "-ts", "20", "20", "-te", "0", "0", "4000", "4000",
          "-ot", "Float32", "-dstnodata", "-1", f"{d}/source.tif", f"{d}/legacy.tif"])
    # a legacy whose grid is larger than the source -> a nodata border strip
    gdal(["gdalwarp", "-q", "-r", "near", "-ts", "20", "20", "-te", "0", "0", "6000", "6000",
          "-ot", "Float32", "-dstnodata", "-1", f"{d}/source.tif", f"{d}/legacy_hole.tif"])
    # the same file, but with its masked cells as NaN instead of the sentinel.
    # NaN != NaN in IEEE arithmetic, so the band-1 proof must treat NaN as
    # "absent" -- otherwise it refuses files that are in fact untouched.
    gdal(["gdal_calc.py", "-A", f"{d}/legacy_hole.tif", "--calc",
          "numpy.where(A==-1, numpy.nan, A)", "--type", "Float32", "--NoDataValue", "-1",
          "--hideNoData", "--overwrite", f"--outfile={d}/legacy_nan.tif"])
    # malformed inputs the verifier must refuse
    gdal(["gdal_create", "-of", "GTiff", "-outsize", "20", "20", "-bands", "1",
          "-ot", "Float32", "-a_srs", "EPSG:3857", "-a_ullr", "0", "4000", "4000", "0",
          "-burn", "1.0", f"{d}/no_nodata.tif"])
    gdal(["gdal_create", "-of", "GTiff", "-outsize", "20", "20", "-bands", "1",
          "-ot", "Float32", "-a_ullr", "0", "4000", "4000", "0", "-a_nodata", "-1",
          "-burn", "1.0", f"{d}/no_crs.tif"])
    gdal(["gdal_create", "-of", "GTiff", "-outsize", "20", "20", "-bands", "2",
          "-ot", "Float32", "-a_srs", "EPSG:3857", "-a_ullr", "0", "4000", "4000", "0",
          "-a_nodata", "-1", "-burn", "1.0", f"{d}/two_band.tif"])
    # a processed file that was never produced by crop-raster: data + an Alpha
    # band. Out of scope, not broken -- rewriting it would DESTROY the alpha.
    gdal(["gdal_create", "-of", "GTiff", "-outsize", "20", "20", "-bands", "2",
          "-ot", "UInt32", "-a_srs", "EPSG:3857", "-a_ullr", "0", "4000", "4000", "0",
          "-a_nodata", "1000000", "-burn", "5", f"{d}/alpha_raw.tif"])
    gdal(["gdal_translate", "-of", "GTiff", "-b", "1", "-b", "2", "-colorinterp_2", "alpha",
          f"{d}/alpha_raw.tif", f"{d}/alpha_legacy.tif"])


def band_values(path, band):
    out = subprocess.run(["gdal_translate", "-b", str(band), "-of", "XYZ", path, "/vsistdout/"],
                         capture_output=True, text=True).stdout
    return sorted({float(line.split()[2]) for line in out.strip().splitlines()})


def describe(path):
    info = json.loads(subprocess.run(["gdalinfo", "-json", path],
                                     capture_output=True, text=True).stdout)
    return {"bands": len(info["bands"]), "types": [b["type"] for b in info["bands"]],
            "nodata": [b.get("noDataValue") for b in info["bands"]],
            "values": {i: band_values(path, i) for i in (1, 2, 3)}}


# --------------------------------------------------------------- child mode


def child_state_writer(m, path, tag, start_at):
    """One of N concurrent state writers; waits for a common start time."""
    import time
    st = m.State(path)
    while time.time() < start_at:
        pass
    done, errs = 0, []
    for i in range(150):
        try:
            st.record({"id": f"{tag}-{i}"}, f"url-{i}", {"status": "uploaded"})
            done += 1
        except Exception as e:  # noqa: BLE001
            errs.append(type(e).__name__ + ": " + str(e))
            break
        time.sleep(0.0005)
    print(json.dumps({"tag": tag, "recorded": done, "errors": errs[:1]}))
    return 0


def run_state_race(workdir, m):
    import time
    path = os.path.join(workdir, "race.json")
    start_at = time.time() + 3.0
    procs = [subprocess.Popen(
        [sys.executable, os.path.abspath(__file__), "--child", path, f"p{i}", str(start_at)],
        stdout=subprocess.PIPE, text=True) for i in range(3)]
    for p in procs:
        out, _ = p.communicate()
        if p.returncode != 0:
            return None, f"child exited {p.returncode}"
        if '"errors": []' not in out.replace("'", '"'):
            return None, out.strip()
    return (len(json.load(open(path))) if os.path.exists(path) else 0), ""


# ------------------------------------------------------------------- main


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--keep", action="store_true", help="keep the fixture temp dir")
    ap.add_argument("--child", nargs=3, metavar=("STATE", "TAG", "START_AT"),
                    help=argparse.SUPPRESS)
    opts = ap.parse_args()

    m = load_backfill()

    if opts.child:
        return child_state_writer(m, opts.child[0], opts.child[1], float(opts.child[2]))

    workdir = tempfile.mkdtemp(prefix="eae500-selftest-")
    print(f"fixtures: {workdir}\n")
    try:
        build_fixtures(workdir)

        legacy_url = "https://wri-public-data.s3.us-east-1.amazonaws.com/EnergyAccess/paver-outputs/legacy"
        src_url = "https://wri-public-data.s3.us-east-1.amazonaws.com/EnergyAccess/UGA/source.tif"
        meta = f"x-amz-meta-{m.META_BANDS}"

        def make_args(**kw):
            base = dict(upload=False, verbose=False, keep=True, check=False, force=False,
                        state=None, regions={}, buckets_cfg={})
            base.update(kw)
            return types.SimpleNamespace(**base)

        # each case gets its own workdir, exactly as the real script mkdtemps one
        # per dataset; the fixtures dir is never written into.
        case = {"wd": None}

        def run_case(legacy_file, src_file=None, head=None, s3=None, **argkw):
            m.args = make_args(**argkw)
            m.find_gdal()
            calls = {"get": 0, "puts": []}
            wd = tempfile.mkdtemp(prefix="case-", dir=workdir)
            case["wd"] = wd

            def fake_get(url, dest, **_kw):
                calls["get"] += 1
                shutil.copyfile(legacy_file if url == legacy_url else (src_file or f"{workdir}/source.tif"), dest)
                return '"etag-1"'

            stub = head or {}
            m.http_get = fake_get
            m.head_object = lambda url, **_kw: (stub.get("code", 200), stub.get("headers", {}))
            if s3:
                m.sigv4_put = s3(calls)
                m.creds_for = lambda bucket: ("us-east-1", "AKIATEST", "secret")
            else:
                # No S3 stub: assert the code never even tries. Without this a
                # case could fall through to the real client, and monkeypatched
                # stubs from an earlier case would leak onto the shared module.
                def explode(*a, **k):
                    raise AssertionError("sigv4_put was called with no stub in place -- "
                                         "this would have written to S3")
                m.sigv4_put = explode
                m.creds_for = lambda bucket: ("us-east-1", None, None)
            return m.process_file({"id": "ds-1", "name_long": "Dataset One"},
                                  legacy_url, src_file or src_url, wd), calls

        def fake_s3(behaviour):
            def factory(calls):
                def put(bucket, key, region, ak, sk, payload, content_type, **kw):
                    calls["puts"].append({"key": key.split("/")[-1], "meta": kw.get("metadata"),
                                          "if_none_match": kw.get("if_none_match"),
                                          "if_match": kw.get("if_match")})
                    return behaviour(key)
                return put
            return factory

        print("== rebuild correctness ==")
        (status, _), calls = run_case(f"{workdir}/legacy.tif")
        check("1-band legacy -> verified", status == "verified", status)
        final = os.path.join(case["wd"], "final.tif")
        check("a 3-band file was produced", os.path.exists(final))
        if os.path.exists(final):
            d = describe(final)
            check("3 bands, all Float32, uniform nodata",
                  d["bands"] == 3 and d["types"] == ["Float32"] * 3
                  and all(abs(n - m.OUT_NODATA) < 0.5 for n in d["nodata"]), json.dumps(d["nodata"]))
            check("band order [display=1, sum=4, average=1]",
                  d["values"][1] == [1.0] and d["values"][2] == [4.0] and d["values"][3] == [1.0],
                  json.dumps(d["values"]))
            keep_final = os.path.join(workdir, "final_3band.tif")
            shutil.copyfile(final, keep_final)
        check("final GTiff uses paver's PREDICTOR=1",
              "PREDICTOR=1" in open(BACKFILL).read() and "PREDICTOR=2" not in open(BACKFILL).read())

        print("== a nodata border strip propagates ==")
        (status, _), _ = run_case(f"{workdir}/legacy_hole.tif")
        check("legacy with nodata strip -> verified", status == "verified", status)

        print("== idempotency ==")
        (status, _), calls = run_case(keep_final)
        check("3-band, no marker -> skipped (paved)", status == "skipped", status)
        (status, _), calls = run_case(keep_final, head={"code": 200, "headers": {meta: "3"}})
        check("marked object -> migrated", status == "migrated", status)
        check("  ...with ZERO downloads", calls["get"] == 0, f"gets={calls['get']}")
        (status, _), calls = run_case(keep_final, force=True)
        check("--force rebuilds instead of skipping", status == "verified", status)
        check("  ...and does download", calls["get"] == 2)

        print("== malformed input is refused, not guessed at ==")
        for label, path, expect in (("no nodata tag", "no_nodata.tif", "no band nodata tag"),
                                    ("no CRS", "no_crs.tif", "no CRS"),
                                    ("2 bands", "two_band.tif", "unexpected band count 2")):
            (status, entry), _ = run_case(f"{workdir}/{path}")
            check(f"{label} -> failed ({expect})",
                  status == "failed" and expect in entry.get("reason", ""),
                  f"{status}: {entry.get('reason')}")

        # A data+Alpha processed file is not a crop-raster artifact at all.
        # Rewriting one would destroy the alpha channel, so it is out of scope
        # rather than broken -- and it is left completely alone.
        (status, entry), calls = run_case(f"{workdir}/alpha_legacy.tif", upload=True,
                                          s3=fake_s3(lambda key: 200))
        check("data+Alpha bands -> out-of-scope, not failed", status == "out-of-scope", status)
        check("  ...writes nothing", not calls["puts"], str(calls["puts"]))
        check("  ...and says why", "Alpha" in str(entry.get("reason")),
              str(entry.get("reason"))[:80])

        print("== F4  source == processed is refused ==")
        m.args = make_args()
        m.find_gdal()
        m.sigv4_put = lambda *a, **k: (_ for _ in ()).throw(
            AssertionError("sigv4_put called in the src==dst case"))
        m.http_get = lambda *a, **k: (_ for _ in ()).throw(
            AssertionError("http_get called in the src==dst case"))
        status, entry = m.process_file({"id": "ds-1", "name_long": "x"}, legacy_url, legacy_url,
                                       tempfile.mkdtemp(prefix="case-", dir=workdir))
        check("same src+processed URL -> failed", status == "failed", entry.get("reason", ""))

        print("== F6  band 1 is proven against the LEGACY pixels ==")
        (status, _entry), _ = run_case(f"{workdir}/legacy_nan.tif")
        check("a legacy whose masked cells are NaN still verifies", status == "verified", status)
        rc = m.band1_mismatch(f"{workdir}/legacy.tif", keep_final, -1, f"{workdir}/mm_ok.tif")
        check("identical band 1 -> mask all zero", rc == 0 and m.stats_max(f"{workdir}/mm_ok.tif") == 0)
        gdal(["gdal_calc.py", "-A", keep_final, "--calc", "A*2", "--type", "Float32",
              "--NoDataValue=-32767", "--overwrite", "--outfile", f"{workdir}/final_x2.tif"])
        m.band1_mismatch(f"{workdir}/legacy.tif", f"{workdir}/final_x2.tif", -1, f"{workdir}/mm_bad.tif")
        check("a touched band 1 -> mask max 1", m.stats_max(f"{workdir}/mm_bad.tif") == 1.0)

        print("== pre-image ordering: written first, fail-closed ==")
        (status, _), calls = run_case(f"{workdir}/legacy.tif", upload=True, check=True,
                                      head={"code": 200, "headers": {meta: "3"}},
                                      s3=fake_s3(lambda key: 200))
        order = [p["key"] for p in calls["puts"]]
        check("uploaded", status == "uploaded", status)
        check("pre-image written BEFORE the processed object",
              order == ["legacy.pre-eae500", "legacy"], str(order))
        check("pre-image is conditional (If-None-Match: *)",
              calls["puts"][0]["if_none_match"] == "*")
        check("processed PUT carries the marker", calls["puts"][1]["meta"] == {m.META_BANDS: 3})
        check("processed PUT is conditional (If-Match: downloaded ETag)",
              calls["puts"][1]["if_match"] == '"etag-1"')

        (status, _), calls = run_case(f"{workdir}/legacy.tif", upload=True, check=True,
                                      head={"code": 200, "headers": {meta: "3"}},
                                      s3=fake_s3(lambda key: 403 if key.endswith(m.PREIMAGE_SUFFIX) else 200))
        puts = [p["key"] for p in calls["puts"]]
        check("pre-image failure -> failed", status == "failed", status)
        check("  ...and the processed object was NEVER written",
              puts == ["legacy.pre-eae500"], str(puts))

        (status, _), calls = run_case(f"{workdir}/legacy.tif", upload=True, check=True,
                                      head={"code": 200, "headers": {meta: "3"}},
                                      s3=fake_s3(lambda key: 412 if key.endswith(m.PREIMAGE_SUFFIX) else 200))
        check("412 (pre-image already there) -> still uploaded",
              status == "uploaded" and calls["puts"][0]["key"] == "legacy.pre-eae500", status)

        (status, entry), _ = run_case(f"{workdir}/legacy.tif", upload=True, check=True,
                                      head={"code": 200, "headers": {meta: "3"}},
                                      s3=fake_s3(lambda key: 412 if not key.endswith(m.PREIMAGE_SUFFIX) else 200))
        check("If-Match 412 -> failed (a racing writer wins)", status == "failed",
              str(entry.get("reason"))[:40])

        (status, _), _ = run_case(f"{workdir}/legacy.tif", upload=True, check=True,
                                  head={"code": 200, "headers": {meta: "3"}})
        check("no creds for the bucket -> no-creds (nothing written)", status == "no-creds", status)
        print("== --restore puts the pre-image back ==")

        def run_restore(legacy_file, head=None, s3=None, missing_preimage=False, **argkw):
            m.args = make_args(**argkw)
            m.find_gdal()
            calls = {"get": 0, "puts": []}
            wd = tempfile.mkdtemp(prefix="restore-", dir=workdir)
            pre = m.preimage_url(legacy_url)

            def fake_get(url, dest, **_kw):
                calls["get"] += 1
                if missing_preimage and url == pre:
                    raise RuntimeError("HTTP 404")
                shutil.copyfile(legacy_file, dest)
                return '"etag-1"'

            stub = head or {}
            m.http_get = fake_get
            m.head_object = lambda url, **_kw: (stub.get("code", 200), stub.get("headers", {}))
            if s3:
                m.sigv4_put = s3(calls)
                m.creds_for = lambda bucket: ("us-east-1", "AKIATEST", "secret")
            else:
                m.sigv4_put = lambda *a, **k: (_ for _ in ()).throw(
                    AssertionError("sigv4_put called with no stub in place"))
                m.creds_for = lambda bucket: ("us-east-1", None, None)
            return m.restore_file({"id": "ds-1", "name_long": "Dataset One"}, legacy_url, wd), calls

        (status, _entry), calls = run_restore(f"{workdir}/legacy.tif", upload=True,
                                              head={"code": 200, "headers": {"etag": '"etag-1"'}},
                                              s3=fake_s3(lambda key: 200))
        check("restore -> restored", status == "restored", status)
        check("  ...writes the PROCESSED key, not the pre-image",
              bool(calls["puts"]) and not calls["puts"][0]["key"].endswith(m.PREIMAGE_SUFFIX),
              str([p["key"] for p in calls["puts"]]))
        check("  ...carries NO marker (a marked 1-band file would be skipped forever)",
              calls["puts"][0]["meta"] is None, str(calls["puts"][0]["meta"]))
        check("  ...is conditional on the ETag read",
              calls["puts"][0]["if_match"] == '"etag-1"', str(calls["puts"][0]["if_match"]))

        (status, _entry), _ = run_restore(f"{workdir}/legacy.tif", upload=True,
                                          missing_preimage=True, s3=fake_s3(lambda key: 200))
        check("no pre-image -> no-preimage (nothing written)", status == "no-preimage", status)

        (status, entry), _ = run_restore(f"{workdir}/legacy.tif", upload=True,
                                         head={"code": 200,
                                               "headers": {"etag": '"e"', meta: "3"}},
                                         s3=fake_s3(lambda key: 200))
        check("a restored object still carrying the marker -> failed", status == "failed",
              str(entry.get("reason"))[:50])

        print("== candidate selection: test-visible vs test-only ==")

        def row(i, geo, depl):
            return {"id": f"ds-{i}", "name": f"n{i}", "geography_id": geo, "deployment": depl,
                    "source_files": [{"func": "raster",
                                      "endpoint": "https://wri-public-data.s3.us-east-1.amazonaws.com/src"}],
                    "processed_files": [{"func": "raster",
                                         "endpoint": "https://wri-public-data.s3.us-east-1.amazonaws.com/out"}]}

        sample = [row(1, "g1", ["public", "protected", "test"]),
                  row(2, "g1", ["test"]),
                  row(3, "g2", ["training"]),
                  row(4, "g2", ["protected"])]
        prod = m.candidates(sample, "prod")
        check("a ['public','protected','test'] dataset is KEPT",
              any(r["id"] == "ds-1" for r, _, _ in prod))
        check("a test-only dataset is withheld", not any(r["id"] == "ds-2" for r, _, _ in prod))
        check("a training-only dataset is withheld", not any(r["id"] == "ds-3" for r, _, _ in prod))
        check("prod keeps 2 of the 4", len(prod) == 2, str(len(prod)))
        check("--deployment all keeps all 4", len(m.candidates(sample, "all")) == 4)

        print("== --geography and --restore at the CLI ==")
        m.fetch_all_datasets = lambda api: sample

        def run_cli(argv):
            buf = io.StringIO()
            old = sys.argv
            sys.argv = ["prog"] + argv
            try:
                with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(io.StringIO()):
                    m.main()
            finally:
                sys.argv = old
            return buf.getvalue()

        def cli_refuses(argv):
            try:
                run_cli(argv)
                return False
            except SystemExit:
                return True

        out = run_cli(["--list", "--geography", "g2", "--deployment", "all"])
        listed = [json.loads(l) for l in out.strip().splitlines() if l.startswith("{")]
        check("--list --geography lists only that geography",
              {d["geography_id"] for d in listed} == {"g2"},
              str({d["geography_id"] for d in listed}))
        check("  ...and all of its candidates", len(listed) == 2, str(len(listed)))
        check("--restore without a selector is refused", cli_refuses(["--restore"]))
        check("--force without a selector is refused", cli_refuses(["--force"]))
        run_cli(["--list", "--restore", "--geography", "g2"])
        check("--restore implies --upload", getattr(m.args, "upload", None) is True)

        print("== state cache ==")
        state_path = os.path.join(workdir, "state.json")
        m.args = make_args(upload=True, state=state_path)
        st = m.State(state_path)
        check("empty cache -> work to do", st.needs_work({"id": "a"}, "u") is True)
        st.record({"id": "a"}, "u", {"status": "migrated"})
        check("'migrated' is terminal", st.needs_work({"id": "a"}, "u") is False)
        st.record({"id": "b"}, "u", {"status": "paved"})
        check("'paved' is terminal", st.needs_work({"id": "b"}, "u") is False)
        st.record({"id": "c"}, "u", {"status": "verified"})
        check("'verified' is NOT terminal under --upload", st.needs_work({"id": "c"}, "u") is True)
        st.record({"id": "d"}, "u", {"status": "restored"})
        check("'restored' needs work again", st.needs_work({"id": "d"}, "u") is True)
        check("no shared .tmp left behind", not os.path.exists(state_path + ".tmp"))

        print("== concurrent state writers ==")
        got, err = run_state_race(workdir, m)
        check("every record survived (3 x 150)", got == 450, err or str(got))
    finally:
        if opts.keep:
            print(f"\nkept: {workdir}")
        else:
            shutil.rmtree(workdir, ignore_errors=True)

    bad = [r for r in results if not r[1]]
    print(f"\n# {len(results) - len(bad)}/{len(results)} checks passed")
    for name, _ok, detail in bad:
        print(f"  FAILED: {name}  {detail}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
