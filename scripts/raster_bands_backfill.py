#!/usr/bin/env python3
"""Backfill the two EAE-500 aggregation bands onto legacy single-band rasters.

Context
-------
EAE-500 changed the paver's crop-raster routine so that every paved raster is a
single GeoTIFF with THREE Float32 bands, in this order:

    band 1 = display value (configured resampling, e.g. near)   [UNTOUCHED]
    band 2 = area-weighted sum     (conservative totals)
    band 3 = area-weighted average

Legacy rasters (paved before the fix) carry only band 1. The tool falls back to
band 1 for aggregation on those files, so their cards/CSV keep the old wrong
behaviour until the file is upgraded.

This script upgrades legacy files IN PLACE (same S3 object key, so the
processed_files entries in the database keep pointing at the same URL -- no DB
write, no token needed):

  1. cheap HEAD of the processed object -- if it already carries the EAE-500
     marker, the dataset is done and nothing is downloaded
  2. download the dataset's original source raster AND its processed output
  3. gdalwarp the SOURCE onto the processed file's exact grid, twice:
        -r sum / -r average   (same single-pass warps the new paver does)
  4. normalise everything to Float32 and copy the legacy band-1 mask onto the
     new bands (mask == the old outline, so the script stays correct even if a
     geography's outline changed). Output nodata is -32767; see "Nodata".
  5. verify before writing anything:
        - 3 bands, all Float32, uniform nodata
        - size / geotransform / CRS identical to the legacy file
        - band 1 identical to the LEGACY band pixel for pixel, allowing only
          the sentinel -> nodata substitution
        - band order = [display, sum, average]
  6. upload, in this order (--upload only):
        a. the pre-image <key>.pre-eae500, conditionally (If-None-Match: *), so
           a rerun never clobbers a real pre-image
        b. the processed object, conditionally (If-Match: the ETag we
           downloaded), so a writer that got there first (a paver re-pave) is
           never clobbered, carrying the marker metadata that step 1 reads
     If (a) fails the processed object is not touched at all.

Scope rule: only datasets whose *source* is a raster (func=raster) ever went
through crop-raster. Vector-derived proximity rasters (substations, schools,
Outline...) are single-band BY DESIGN and must NOT be touched -- the script
excludes any dataset whose source_files have no raster entry.

Idempotency and progress (safe to run any number of times)
----------------------------------------------------------
  * object-based, and authoritative: a processed object carrying
    x-amz-meta-eae500-bands: 3 is done. One HEAD decides it with no download.
    The marker is written by the SAME atomic PUT as the content, so it can
    never disagree with it, and a crash cannot leave a file that looks
    migrated but is not.
  * content-based, for files we did not write: an output that already has >= 3
    bands but no marker is left alone and reported as "paved". Paver-paved
    files are never rewritten just to add metadata.
  * --state FILE is now only an optional LOCAL CACHE of those two outcomes, not
    the source of truth: any machine can resume from the markers alone. It is
    still written atomically, under a per-process temp name and an exclusive
    lock, after every dataset.
  * --check ignores both the marker and the cache and re-inspects the remote
    file (one download); --force (ids only) rebuilds a file that is already
    3-band.
  * failures never poison anything: only successes are recorded, so a rerun
    retries exactly the datasets that failed.

Safety and rollback
-------------------
  * Bucket versioning is NOT enabled on either bucket (checked 2026-09-11), so
    <key>.pre-eae500 is the ONLY way back. It is written before the processed
    object, and the processed PUT is skipped entirely if it fails. A pre-image
    is never overwritten (If-None-Match), so after a --force rebuild the TRUE
    original is still the one on file.
  * The processed PUT is conditional on the ETag we downloaded, so a dataset
    re-paved while the backfill is running fails loudly instead of being
    overwritten with our rebuild.
  * Sources are never written to: a candidate whose source and processed URLs
    are the same object is rejected rather than overwritten.
  * Two concurrent runs cannot corrupt anything: both may build, but only one
    can move an object -- the loser gets 412 and is reported as failed. The
    local cache is lock-protected and merges on write, so it survives that too.

Nodata
------
  The output nodata is -32767, NOT the dataset's configured rc.Nodata (paver
  writes values like 65535 or 9999 for some datasets). The tool reads
  GDAL_NODATA from every file, so both work; the divergence is deliberate, and
  the marker metadata is what now states "this file was backfilled" outright.

Example:
    ./scripts/raster_bands_backfill.py --list --api https://api.energyaccessexplorer.org
    ./scripts/raster_bands_backfill.py --all --limit 5 --upload --buckets ./buckets.json
    ./scripts/raster_bands_backfill.py --ids 9f5117fc-0e89-4380-931e-86f2296766ce --upload
    ./scripts/raster_bands_backfill.py --all --deployment all --upload --state ./state.json
    ./scripts/raster_bands_backfill.py --all --check --upload --state ./state.json

    # one geography at a time -- the safe unit, keeps a geography internally
    # consistent (some datasets on band 2 and some falling back to band 1 would
    # make its aggregate meaningless)
    ./scripts/raster_bands_backfill.py --list --geography <geography-id> --deployment all
    ./scripts/raster_bands_backfill.py --geography <geography-id> --deployment all \
        --upload --buckets ./paver-buckets.json

    # undo that geography
    ./scripts/raster_bands_backfill.py --geography <geography-id> --restore \
        --buckets ./paver-buckets.json

Restore
-------
--restore rewrites the processed object from its <key>.pre-eae500 pre-image. It
writes NO marker metadata -- leaving the marker on a restored 1-band file would
make every later run skip a file that is not migrated -- and it is conditional
on the ETag it read, so a writer that got there first wins. It requires --ids or
--geography: restoring a whole deployment is not something to do by accident.
The pre-image is left in place afterwards, so a restore is repeatable.

ACLs
----
The processed PUT sends no ACL, matching paver exactly: its presigned uploads
carry none either, and the objects are public because the BUCKET grants it
(wri-public-data has a bucket-level public READ and no ownership controls, and
both buckets serve their outputs anonymously). Sending x-amz-acl to a bucket
where ownership controls ARE enforced fails the entire PUT with
AccessControlListNotSupported -- a failure paver can never hit.

Credentials: per-bucket {"region","key","secret"} read from --buckets FILE
(JSON object keyed by bucket name, or an array of paver-buckets.json entries
that carry a "bucket" field). A key or secret may name an environment
variable instead, as "$NAME" or "${NAME}", which paver's local setup uses to
keep them out of the file. Falls back to AWS_ACCESS_KEY_ID /
AWS_SECRET_ACCESS_KEY env vars with --bucket-regions "bucket=region,...".
Without creds the script still processes + verifies locally and simply skips
the upload step. Uploads are OFF unless --upload is given; without --upload
nothing is written at all -- no pre-image and no marker -- so a dry run does
not advance progress.
"""

import argparse
import hashlib
import hmac
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import OrderedDict

try:
    import fcntl  # POSIX only; without it the state cache simply goes unlocked
except ImportError:  # pragma: no cover
    fcntl = None

OUT_NODATA = -32767.0            # deliberate divergence from paver's rc.Nodata; see docstring
META_BANDS = "eae500-bands"      # object user-metadata marking an object we migrated
PREIMAGE_SUFFIX = ".pre-eae500"  # the ONLY rollback path: bucket versioning is off
DEFAULT_REGIONS = {"wri-public-data": "us-east-1", "energyaccess-storage": "ap-south-1"}

GDAL = {}  # populated by find_gdal()

# --------------------------------------------------------------------------- gdal


def find_gdal():
    for n in ["gdalinfo", "gdalwarp", "gdalbuildvrt", "gdal_translate", "gdal_calc.py", "gdal_calc"]:
        GDAL[n] = shutil.which(n)
    missing = [n for n, p in GDAL.items() if not p]
    if missing:
        sys.exit(f"missing GDAL tools on PATH: {', '.join(missing)}")


def run(cmd):
    if args.verbose:
        print("   $", " ".join(cmd), file=sys.stderr)
    return subprocess.run(cmd, capture_output=True, text=True)


def gdalinfo_json(path):
    p = run([GDAL["gdalinfo"], "-json", path])
    if p.returncode != 0:
        raise RuntimeError(f"gdalinfo failed: {p.stderr.strip()}")
    return json.loads(p.stdout)


def checksum(path):
    p = run([GDAL["gdalinfo"], "-checksum", path])
    if p.returncode != 0:
        raise RuntimeError("gdalinfo -checksum failed")
    return [int(m) for m in re.findall(r"Checksum=(\d+)", p.stdout)]


def stats_max(path):
    """Largest pixel value, via gdalinfo -stats; None when unavailable."""
    p = run([GDAL["gdalinfo"], "-stats", path])
    m = re.search(r"STATISTICS_MAXIMUM=([-0-9.eE+]+)", p.stdout)
    return float(m.group(1)) if m else None


def band1_mismatch(legacy_tif, final_tif, sentinel, out):
    """Write a 0/1 mask: 1 wherever band 1 of final_tif differs from the LEGACY
    band, allowing only the sentinel -> OUT_NODATA substitution.

    All zeros means band 1 is provably untouched, because it is compared against
    the original pixels rather than against a rebuild of them -- two products of
    the same transformation would agree even if the transformation were wrong.

    NaN counts as "absent" on both sides. A handful of these rasters carry NaN
    for their masked cells instead of the nodata value, and NaN != NaN in IEEE
    arithmetic, so a naive comparison would flag every one of them and refuse a
    file that is in fact untouched.

    Returns gdal_calc's return code.
    """
    a_absent = f"((A=={sentinel})*1+numpy.isnan(A))"
    b_absent = f"((B=={OUT_NODATA:g})*1+numpy.isnan(B))"
    p = run([GDAL["gdal_calc.py"] or GDAL["gdal_calc"],
             "-A", legacy_tif, "--A_band=1",
             "-B", final_tif, "--B_band=1", "--hideNoData",
             "--calc", f"({a_absent}!={b_absent})+(({a_absent}==0)*({b_absent}==0)*(A!=B))",
             "--type", "Byte", "--overwrite", "--outfile", out])
    return p.returncode


def single_band(path, band):
    """Extract one band of path into a temp single-band file; returns its path."""
    out = path + f".b{band}.tif"
    p = run([GDAL["gdal_translate"], "-b", str(band), "-of", "GTiff", path, out])
    if p.returncode != 0:
        raise RuntimeError(f"band extract failed: {p.stderr.strip()}")
    return out


# --------------------------------------------------------------------------- http


def http_get(url, dest, timeout=900, retries=3):
    """Download url to dest; returns the object's ETag (for a later If-Match)."""
    headers = {"Accept": "*/*"}
    if os.environ.get("EAE_API_TOKEN"):
        headers["Authorization"] = "Bearer " + os.environ["EAE_API_TOKEN"]
    last = None
    for attempt in range(retries):
        try:
            req = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(req, timeout=timeout) as r, open(dest, "wb") as f:
                shutil.copyfileobj(r, f)
                return r.headers.get("ETag")
        except Exception as e:  # noqa: BLE001
            last = e
            time.sleep(1 + attempt)
    raise RuntimeError(f"GET {url}: {last}")


def head_object(url, timeout=60, retries=3):
    """HEAD url, returning (status, headers) with lower-cased header names.

    Any HTTP status is returned rather than raised -- the callers find 404/403
    meaningful -- and only transport failures are retried.
    """
    last = None
    for attempt in range(retries):
        try:
            req = urllib.request.Request(url, method="HEAD", headers={"Accept": "*/*"})
            try:
                with urllib.request.urlopen(req, timeout=timeout) as r:
                    return r.status, {k.lower(): v for k, v in r.headers.items()}
            except urllib.error.HTTPError as e:
                return e.code, {k.lower(): v for k, v in (e.headers or {}).items()}
        except Exception as e:  # noqa: BLE001
            last = e
            time.sleep(1 + attempt)
    raise RuntimeError(f"HEAD {url}: {last}")


def already_migrated(url):
    """True when the processed object already carries our marker (one cheap HEAD)."""
    code, headers = head_object(url)
    return code == 200 and headers.get(f"x-amz-meta-{META_BANDS}") == "3"


# --------------------------------------------------------------------------- S3 (SigV4, stdlib only)


def parse_s3_url(url):
    """Return (bucket, key, region_hint) for any *.s3*.amazonaws.com URL form."""
    p = urllib.parse.urlparse(url)
    host = p.netloc.lower()
    m = re.match(r"^(?:([a-z0-9.-]+)\.)?s3(?:[.-]([a-z0-9-]+))?\.amazonaws\.com(?:\.cn)?$", host)
    if not m:
        raise ValueError(f"not an S3 URL: {url}")
    labels, region = m.group(1), m.group(2)
    if labels:  # virtual-hosted style: bucket.s3[.region].amazonaws.com
        bucket, key = labels, p.path.lstrip("/")
        hint = region or "us-east-1"
    else:  # path style: s3[.region].amazonaws.com/bucket/key
        parts = p.path.lstrip("/").split("/", 1)
        bucket = parts[0]
        key = parts[1] if len(parts) > 1 else ""
        hint = region or "us-east-1"
    return bucket, urllib.parse.unquote(key), hint


def sigv4_put(bucket, key, region, ak, sk, payload, content_type,
              metadata=None, if_none_match=None, if_match=None):
    """PUT an object; returns the HTTP status (412/428 mean a precondition failed).

    metadata           -> x-amz-meta-<k> headers (the migration marker)
    if_none_match="*"  -> write only if the object does NOT exist (pre-image)
    if_match=<etag>    -> write only if the object is still the one we read

    No ACL header is sent: paver sends none either, and the objects are public
    because the bucket grants it. On a bucket with ownership controls enforced
    an ACL header fails the whole PUT (AccessControlListNotSupported).
    """
    host = f"{bucket}.s3.{region}.amazonaws.com"
    path = "/" + urllib.parse.quote(key, safe="/")
    now = time.gmtime()
    amzdate = time.strftime("%Y%m%dT%H%M%SZ", now)
    datestamp = time.strftime("%Y%m%d", now)
    payload_hash = hashlib.sha256(payload).hexdigest()

    headers = {
        "host": host,
        "content-type": content_type,
        "x-amz-content-sha256": payload_hash,
        "x-amz-date": amzdate,
    }
    for k, v in (metadata or {}).items():
        headers[f"x-amz-meta-{k}"] = str(v)
    if if_none_match:
        headers["if-none-match"] = if_none_match
    if if_match:
        headers["if-match"] = if_match

    canonical_headers = "".join(f"{k}:{headers[k]}\n" for k in sorted(headers))
    signed_headers = ";".join(sorted(headers))
    canonical_request = "\n".join([
        "PUT", path, "", canonical_headers, signed_headers, payload_hash,
    ])

    scope = f"{datestamp}/{region}/s3/aws4_request"
    string_to_sign = "\n".join([
        "AWS4-HMAC-SHA256", amzdate, scope,
        hashlib.sha256(canonical_request.encode()).hexdigest(),
    ])

    def hm(key, msg):
        return hmac.new(key, msg.encode(), hashlib.sha256).digest()

    k_date = hm(("AWS4" + sk).encode(), datestamp)
    k_signing = hm(hm(hm(k_date, region), "s3"), "aws4_request")
    signature = hmac.new(k_signing, string_to_sign.encode(), hashlib.sha256).hexdigest()

    auth = (f"AWS4-HMAC-SHA256 Credential={ak}/{scope}, "
            f"SignedHeaders={signed_headers}, Signature={signature}")
    req = urllib.request.Request(
        f"https://{host}{path}", data=payload, method="PUT",
        headers={"Authorization": auth, **headers},
    )
    try:
        with urllib.request.urlopen(req, timeout=900) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code


def _credential(value):
    """Expand a $NAME or ${NAME} credential from the environment."""
    if not value or not value.startswith("$"):
        return value
    return os.environ.get(value.lstrip("$").strip("{}")) or None


def creds_for(bucket):
    """Return (region, access_key, secret) or (region, None, None)."""
    cfg = args.buckets_cfg or {}
    e = cfg.get(bucket)
    region = ((e or {}).get("region") or args.regions.get(bucket)
              or DEFAULT_REGIONS.get(bucket, "us-east-1"))
    ak = _credential((e or {}).get("key")) or os.environ.get("AWS_ACCESS_KEY_ID")
    sk = _credential((e or {}).get("secret")) or os.environ.get("AWS_SECRET_ACCESS_KEY")
    return region, (ak if ak and sk else None), (sk if ak and sk else None)


# --------------------------------------------------------------------------- state (idempotency)


class State:
    """Optional LOCAL CACHE of finished datasets, keyed by 'dataset_id:output_url'.

    Not the source of truth -- the S3 marker is -- just a way to avoid even the
    HEAD when rerunning from the same machine. Only successes are recorded.

    Terminal statuses: 'uploaded' (wrote the object), 'migrated' (the remote
    object already carried our marker), 'paved' (3 bands written by paver, which
    we deliberately leave alone). 'verified' (built locally, never uploaded) is
    terminal only while --upload is off, so a later --upload run picks it up.
    """

    TERMINAL = ("migrated", "paved", "out-of-scope")

    def __init__(self, path):
        self.path = path
        self.data = OrderedDict()
        if path and os.path.exists(path):
            try:
                self.data = json.load(open(path))
            except Exception as e:  # noqa: BLE001
                print(f"[state] ignoring unreadable state file {path}: {e}", file=sys.stderr)

    def key(self, ds, url):
        return f"{ds['id']}:{url}"

    def record(self, ds, url, entry):
        if not self.path:
            return
        # Lock, then re-read and merge before writing. Without both, two
        # concurrent runs interleave: each holds its own in-memory dict, so the
        # later os.replace silently drops the other's records.
        lock = open(self.path + ".lock", "a+") if fcntl else None
        try:
            if lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
            if os.path.exists(self.path):
                try:
                    for k, v in json.load(open(self.path)).items():
                        self.data.setdefault(k, v)
                except Exception:  # noqa: BLE001
                    pass
            self.data[self.key(ds, url)] = entry
            tmp = f"{self.path}.{os.getpid()}.tmp"
            with open(tmp, "w") as f:
                json.dump(self.data, f, indent=1)
            os.replace(tmp, self.path)  # atomic on POSIX
        finally:
            if lock:
                fcntl.flock(lock, fcntl.LOCK_UN)
                lock.close()

    def needs_work(self, ds, url):
        if args.check or args.force:
            return True
        e = self.data.get(self.key(ds, url))
        if not e:
            return True
        if e.get("status") == "restored":
            return True  # back to 1-band: it needs rebuilding again
        if e.get("status") in self.TERMINAL:
            return False
        if args.upload and e.get("status") != "uploaded":
            return True  # was only verified locally; still needs the upload
        return False


# --------------------------------------------------------------------------- the pipeline


def preimage_url(url):
    """The <key>.pre-eae500 URL for a processed object, keeping the URL's style."""
    p = urllib.parse.urlparse(url)
    return urllib.parse.urlunparse(p._replace(path=p.path + PREIMAGE_SUFFIX))


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def process_file(ds, legacy_url, src_url, workdir):
    """Upgrade one legacy single-band processed raster in place.

    Returns (status, entry). Statuses:
      migrated - the remote object already carries our marker; nothing downloaded
      skipped  - remote already has >= 3 bands from paver ("paved"); left alone
      verified - rebuilt and verified locally, NOT uploaded
      uploaded - rebuilt, verified, pre-imaged, uploaded back to S3
      failed / no-creds
    """
    id_, name = ds["id"], ds.get("name_long") or ds.get("name") or ds["id"]

    # Never let the source be the overwrite target. The rebuild would verify
    # fine, so an original upload would be destroyed looking like a success.
    if src_url == legacy_url:
        return "failed", {"status": "failed",
                          "reason": "source and processed URLs are the same object"}

    # Object-based idempotency: one HEAD decides it, with no download.
    if not (args.check or args.force):
        try:
            if already_migrated(legacy_url):
                return "migrated", {"status": "migrated", "reason": "remote marker present"}
        except Exception as e:  # noqa: BLE001
            print(f"[warn] marker HEAD failed for {legacy_url}: {e}", file=sys.stderr)

    bucket, key, _ = parse_s3_url(legacy_url)
    legacy_tif = os.path.join(workdir, "legacy.tif")
    src_tif = os.path.join(workdir, "source.tif")
    legacy_etag = http_get(legacy_url, legacy_tif)
    http_get(src_url, src_tif)

    info = gdalinfo_json(legacy_tif)
    bands = info.get("bands") or []
    if len(bands) >= 3 and not args.force:
        # Paver already wrote the three bands. Leave it alone and say so -- we
        # never rewrite a paved file just to add our marker.
        return "skipped", {"status": "skipped", "reason": f"already {len(bands)} bands (paved)"}
    if len(bands) != 1 and not args.force:
        # Some processed files were never produced by crop-raster at all: they
        # carry an Alpha band alongside the data (livestock counts, for
        # instance). Rewriting one would DESTROY that alpha channel, so they are
        # out of scope rather than broken -- and left completely alone.
        if any((b.get("colorInterpretation") or "") == "Alpha" for b in bands):
            return "out-of-scope", {
                "status": "out-of-scope",
                "reason": f"{len(bands)} bands with an Alpha channel -- not a "
                          f"crop-raster artifact"}
        # A legacy crop-raster file is 1-band by definition, so anything else
        # means something we did not expect. Refuse to guess; --force is the way
        # through, where band 1 stays the display band.
        return "failed", {"status": "failed", "reason": f"unexpected band count {len(bands)}"}
    gt = info["geoTransform"]
    if gt[2] != 0 or gt[4] != 0 or gt[1] <= 0 or gt[5] >= 0:
        return "failed", {"status": "failed", "reason": "rotated/unsupported geotransform"}
    sentinel = bands[0].get("noDataValue")
    if sentinel is None:
        return "failed", {"status": "failed", "reason": "no band nodata tag"}
    sentinel = float(sentinel)
    w, h = info["size"]
    xmin, ymax = gt[0], gt[3]
    xmax, ymin = xmin + w * gt[1], ymax + h * gt[5]
    if not (info.get("coordinateSystem") or {}).get("wkt"):
        return "failed", {"status": "failed", "reason": "no CRS"}

    te = [f"{v:.10f}" for v in (xmin, ymin, xmax, ymax)]

    def warp(method):
        out = os.path.join(workdir, f"{method}.tif")
        p = run([GDAL["gdalwarp"], "-t_srs", "EPSG:3857",
                 "-te", *te, "-ts", str(w), str(h), "-r", method,
                 "-ot", "Float32", "-dstnodata", f"{OUT_NODATA:g}",
                 "-wo", "NUM_THREADS=ALL_CPUS",
                 "-co", "COMPRESS=DEFLATE", "-co", "ZLEVEL=6",
                 src_tif, out])
        if p.returncode != 0:
            raise RuntimeError(f"warp {method} failed: {p.stderr.strip()[-500:]}")
        return out

    sum_tif = warp("sum")
    avg_tif = warp("average")

    def calc(inp, out, expr, extra=None):
        cmd = [GDAL["gdal_calc.py"] or GDAL["gdal_calc"], "-A", inp, "--A_band=1",
               "--outfile", out, "--type=Float32", f"--NoDataValue={OUT_NODATA:g}",
               "--calc", expr]
        cmd += list(extra or [])
        p = run(cmd)
        if p.returncode != 0:
            raise RuntimeError(f"gdal_calc failed: {p.stderr.strip()[-500:]}")

    # band 1: legacy values as Float32 with the legacy sentinel swapped for the
    # uniform nodata value (masked cells are nodata under both conventions).
    b1 = os.path.join(workdir, "b1.tif")
    calc(legacy_tif, b1, f"((A=={sentinel})*{OUT_NODATA!r})+((A!={sentinel})*A)")
    b2 = os.path.join(workdir, "b2.tif")
    calc(legacy_tif, b2, f"((A=={sentinel})*{OUT_NODATA!r})+((A!={sentinel})*B)",
         ["-B", sum_tif, "--B_band=1"])
    b3 = os.path.join(workdir, "b3.tif")
    calc(legacy_tif, b3, f"((A=={sentinel})*{OUT_NODATA!r})+((A!={sentinel})*B)",
         ["-B", avg_tif, "--B_band=1"])

    final = os.path.join(workdir, "final.tif")
    vrt = os.path.join(workdir, "stack.vrt")
    p = run([GDAL["gdalbuildvrt"], "-separate", vrt, b1, b2, b3])
    if p.returncode != 0:
        raise RuntimeError(f"gdalbuildvrt failed: {p.stderr.strip()[-300:]}")
    p = run([GDAL["gdal_translate"], "-of", "GTiff",
             "-co", "COMPRESS=DEFLATE", "-co", "PREDICTOR=1", "-co", "ZLEVEL=9",
             vrt, final])
    if p.returncode != 0:
        raise RuntimeError(f"gdal_translate failed: {p.stderr.strip()[-300:]}")

    # ---- verification ------------------------------------------------------
    finfo = gdalinfo_json(final)
    problems = []
    if len(finfo.get("bands") or []) != 3:
        problems.append(f"band count {len(finfo.get('bands') or [])} != 3")
    if not problems:
        ftypes = [b["type"] for b in finfo["bands"]]
        fnods = [b.get("noDataValue") for b in finfo["bands"]]
        if ftypes != ["Float32"] * 3:
            problems.append(f"types {ftypes}")
        elif any(abs((fnods[i] or 0) - OUT_NODATA) > 0.5 for i in range(3)):
            problems.append(f"nodata {fnods}")
    if not problems and finfo["size"] != [w, h]:
        problems.append(f"size {finfo['size']} != {w}x{h}")
    if not problems:
        fgt = finfo["geoTransform"]
        if any(abs(fgt[i] - gt[i]) > 1e-6 for i in range(6)):
            problems.append(f"geotransform drift")
    if not problems:
        fwkt = (finfo.get("coordinateSystem") or {}).get("wkt")
        if fwkt != (info.get("coordinateSystem") or {}).get("wkt"):
            problems.append("CRS mismatch")

    c1 = None
    if not problems:
        # Band 1 must match the LEGACY band, not merely a rebuild of it:
        # comparing two products of the same transformation would hide a fault
        # in the transformation itself. This mask is 0 exactly when every pixel
        # matches, allowing only the sentinel -> nodata substitution.
        c1 = checksum(b1)[0]
        mm = os.path.join(workdir, "band1_mismatch.tif")
        if band1_mismatch(legacy_tif, final, sentinel, mm) != 0:
            problems.append("band-1 comparison could not be run")
        else:
            worst = stats_max(mm)
            if worst is None:
                problems.append("band-1 comparison produced no statistics")
            elif worst != 0:
                problems.append("band1 differs from the legacy band (band 1 was touched)")
    if not problems:
        # band order: band 2 == sum warp, band 3 == average warp.
        for i, ref in ((2, b2), (3, b3)):
            if checksum(single_band(final, i))[0] != checksum(ref)[0]:
                problems.append(f"band{i} checksum mismatch")
                break

    if problems:
        return "failed", {"status": "failed", "reason": "; ".join(problems)}

    size = os.path.getsize(final)
    if args.upload:
        region, ak, sk = creds_for(bucket)
        if not ak:
            return "no-creds", {"status": "no-creds",
                                "reason": f"no AWS creds for bucket {bucket} ({region})"}

        # 1) the pre-image. Bucket versioning is off on both buckets (checked
        #    2026-09-11), so this is the only way back. If it fails the
        #    processed object is not touched. If-None-Match means a rerun -- or
        #    a --force rebuild -- can never clobber the true original.
        preimage_key = key + PREIMAGE_SUFFIX
        with open(legacy_tif, "rb") as f:
            preimage = f.read()
        code = sigv4_put(bucket, preimage_key, region, ak, sk, preimage,
                         content_type="image/tiff", if_none_match="*")
        if code not in (200, 201, 412):  # 412 = a pre-image already exists
            return "failed", {"status": "failed",
                              "reason": f"pre-image PUT returned {code}; "
                                        f"processed object left untouched"}

        # 2) the processed object, carrying the marker step 1 of a later run
        #    reads. If-Match pins it to the object we actually downloaded, so a
        #    paver re-pave racing us wins instead of being overwritten.
        with open(final, "rb") as f:
            payload = f.read()
        last = None
        for attempt in range(3):
            try:
                code = sigv4_put(bucket, key, region, ak, sk, payload,
                                 content_type="image/tiff",
                                 metadata={META_BANDS: 3}, if_match=legacy_etag)
                if code not in (200, 201):
                    raise RuntimeError(f"HTTP {code}")
                break
            except Exception as e:  # noqa: BLE001
                last = e
                time.sleep(2 + attempt)
        else:
            return "failed", {"status": "failed", "reason": f"PUT failed: {last}"}

        # 3) post-upload check: publicly readable, marker present, length
        #    consistent when the server advertises one.
        code, headers = head_object(legacy_url)
        if code != 200 or headers.get(f"x-amz-meta-{META_BANDS}") != "3":
            return "failed", {"status": "failed",
                              "reason": f"post-upload HEAD {code}: marker missing"}
        length = int(headers.get("content-length") or 0)
        if length and length != size:
            return "failed", {"status": "failed",
                              "reason": f"post-upload HEAD len {length} != {size}"}
        return "uploaded", {"status": "uploaded", "size": size, "band1_checksum": c1,
                            "bucket": bucket, "key": key, "preimage": preimage_key}

    return "verified", {"status": "verified", "size": size, "band1_checksum": c1,
                        "bucket": bucket, "key": key}


def restore_file(ds, legacy_url, workdir):
    """Put the pre-image back over the processed object -- the inverse of process_file.

    Writes exactly one object, from the <key>.pre-eae500 bytes, with NO marker
    metadata: leaving the marker on a restored 1-band file would make every
    later run skip a file that is not migrated. Conditional on the ETag it read,
    so a writer that got there first wins. The pre-image is left in place, so a
    restore can be repeated.

    Returns (status, entry): restored / no-preimage / no-creds / failed.
    """
    bucket, key, _ = parse_s3_url(legacy_url)
    region, ak, sk = creds_for(bucket)
    if not ak:
        return "no-creds", {"status": "no-creds",
                            "reason": f"no AWS creds for bucket {bucket} ({region})"}

    code, headers = head_object(legacy_url)
    if code != 200:
        return "failed", {"status": "failed",
                          "reason": f"processed object not readable (HEAD {code})"}
    etag = headers.get("etag")

    pre_url = preimage_url(legacy_url)
    preimage = os.path.join(workdir, "preimage.tif")
    try:
        http_get(pre_url, preimage)
    except Exception as e:  # noqa: BLE001
        return "no-preimage", {"status": "no-preimage",
                               "reason": f"no pre-image at {pre_url}: {e}"}
    wanted = sha256_of(preimage)
    with open(preimage, "rb") as f:
        payload = f.read()

    try:
        code = sigv4_put(bucket, key, region, ak, sk, payload,
                         content_type="image/tiff", if_match=etag)
    except Exception as e:  # noqa: BLE001
        return "failed", {"status": "failed", "reason": f"restore PUT failed: {e}"}
    if code not in (200, 201):
        return "failed", {"status": "failed", "reason": f"restore PUT returned {code}"}

    # Prove it: the object is byte-identical to the pre-image and unmarked.
    code, headers = head_object(legacy_url)
    if code != 200:
        return "failed", {"status": "failed", "reason": f"post-restore HEAD {code}"}
    if headers.get(f"x-amz-meta-{META_BANDS}"):
        return "failed", {"status": "failed",
                          "reason": "restored object still carries the marker"}
    back = os.path.join(workdir, "restored.tif")
    http_get(legacy_url, back)
    if sha256_of(back) != wanted:
        return "failed", {"status": "failed",
                          "reason": "restored bytes differ from the pre-image"}
    return "restored", {"status": "restored", "size": len(payload), "sha256": wanted,
                        "bucket": bucket, "key": key}


# --------------------------------------------------------------------------- progress


def _hm(seconds):
    seconds = int(seconds)
    return f"{seconds // 3600:d}:{(seconds % 3600) // 60:02d}:{seconds % 60:02d}" if seconds >= 3600 \
        else f"{(seconds % 3600) // 60:02d}:{seconds % 60:02d}"


def progress(i, total, status, entry, item_seconds, total_seconds):
    """One stderr line per dataset: position, status, speed and a running ETA.

    stderr, so the machine-readable one-JSON-per-dataset stream on stdout stays
    clean. --quiet turns it off. The ETA is naive (mean of everything so far),
    which is fine for a homogeneous job like this one and honest about being an
    estimate rather than a promise.
    """
    if args.quiet:
        return
    pct = (100.0 * i / total) if total else 100.0
    eta = ""
    if i and total > i:
        eta = "  eta " + _hm(total_seconds / i * (total - i))
    name = entry.get("name") or entry.get("id") or "?"
    name = name if len(name) <= 34 else name[:31] + "..."
    size = entry.get("size")
    sz = f"{size / 1e6:6.2f}MB" if isinstance(size, int) else " " * 8
    rate = f"{size / item_seconds / 1e6:5.1f}MB/s" if isinstance(size, int) and item_seconds > 0 else " " * 9
    note = ""
    if status == "failed":
        note = "  <- " + str(entry.get("reason", ""))[:70]
    elif status == "no-preimage":
        note = "  <- no pre-image"
    print(f"[{i:>4}/{total}] {pct:5.1f}%  {status:<13} {item_seconds:6.1f}s {sz} {rate}{eta}  {name}{note}",
          file=sys.stderr, flush=True)


# --------------------------------------------------------------------------- orchestration


def fetch_all_datasets(api):
    rows, off = [], 0
    while True:
        url = (f"{api}/datasets?select=id,name,name_long,geography_id,deployment,"
               f"source_files,processed_files&limit=300&offset={off}")
        headers = {"Accept": "application/json"}
        if os.environ.get("EAE_API_TOKEN"):
            headers["Authorization"] = "Bearer " + os.environ["EAE_API_TOKEN"]
        with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=120) as r:
            page = json.load(r)
        if not page:
            break
        rows += page
        off += 300
    return rows


def candidates(rows, want_deployment):
    out = []
    for r in rows:
        srcs = [f for f in (r.get("source_files") or [])
                if isinstance(f, dict) and f.get("func") == "raster"]
        outs = [f for f in (r.get("processed_files") or [])
                if isinstance(f, dict) and f.get("func") == "raster"]
        if not srcs or not outs:
            continue
        depl = r.get("deployment") or []
        # A test-ONLY geography is not shipped, so it is not our problem. A
        # dataset flagged ['protected','public','test'] IS shipped, and skipping
        # it would silently withhold the majority of the work (113 of 289
        # candidates, measured against the live API on 2026-09-11).
        if (want_deployment == "prod"
                and {"test", "training"} & set(depl)
                and not {"public", "protected"} & set(depl)):
            continue
        out.append((r, srcs, outs))
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--api", default=os.environ.get("EAE_API", "https://api.energyaccessexplorer.org"))
    ap.add_argument("--deployment", choices=["prod", "all"], default="prod",
                    help="prod = skip datasets flagged test/training (default)")
    ap.add_argument("--list", action="store_true", help="list candidate datasets, don't process")
    ap.add_argument("--ids", help="comma-separated dataset ids to process")
    ap.add_argument("--geography", help="only datasets whose geography_id is this")
    ap.add_argument("--all", action="store_true", help="process every candidate")
    ap.add_argument("--limit", type=int, default=None, help="process only the first N candidates")
    ap.add_argument("--upload", action="store_true", help="actually PUT to S3 (default: process+verify only)")
    ap.add_argument("--force", action="store_true",
                    help="rebuild even files that already have 3 bands (requires --ids)")
    ap.add_argument("--check", action="store_true",
                    help="ignore the S3 marker and the local cache; re-inspect every remote file")
    ap.add_argument("--restore", action="store_true",
                    help="undo: rewrite each processed object from its "
                         "<key>.pre-eae500 pre-image (requires --ids or "
                         "--geography; implies --upload)")
    ap.add_argument("--state", default=os.environ.get("EAE500_STATE",
                    os.path.join(os.getcwd(), ".eae500-raster-bands.state.json")),
                    help="optional LOCAL CACHE only -- the S3 marker is the source of "
                         "truth, so a missing cache costs one HEAD, never a redo "
                         "(default ./.eae500-raster-bands.state.json, 'none' to disable)")
    ap.add_argument("--buckets", help="JSON: {bucket:{region,key,secret}} or paver-buckets array")
    ap.add_argument("--bucket-regions", default="", help="bucket=region,... override")
    ap.add_argument("--keep", action="store_true", help="keep temp dirs (debugging)")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--quiet", action="store_true",
                    help="no per-dataset progress on stderr (the stdout JSON is unaffected)")
    global args
    args = ap.parse_args()

    if args.force and not (args.ids or args.geography):
        ap.error("--force requires --ids or --geography "
                 "(never mass-overwrite already-3-band files)")
    if args.restore and not (args.ids or args.geography):
        ap.error("--restore requires --ids or --geography "
                 "(never restore a whole deployment by accident)")
    if args.restore:
        args.upload = True  # restoring IS a write; never let it be a silent no-op
    if not (args.list or args.ids or args.all or args.geography):
        ap.error("give --ids, --geography, --all, or --list")
    if args.state.lower() == "none":
        args.state = None

    args.regions = {}
    for pair in filter(None, args.bucket_regions.split(",")):
        b, r = pair.split("=")
        args.regions[b.strip()] = r.strip()

    args.buckets_cfg = {}
    if args.buckets:
        raw = json.load(open(args.buckets))
        if isinstance(raw, list):  # paver-buckets.json style entries
            args.buckets_cfg = {e["bucket"]: e for e in raw if "bucket" in e}
        else:
            args.buckets_cfg = raw

    rows = fetch_all_datasets(args.api)

    # Count what the deployment filter withholds instead of doing it silently:
    # a ["protected","public","test"] dataset IS shipped, so "prod" must not
    # hide it -- and if anything is withheld, the run should say so out loud.
    cands = candidates(rows, args.deployment)
    withheld = (len(candidates(rows, "all")) - len(cands)) if args.deployment == "prod" else 0
    print(f"[plan] {len(cands)} candidate datasets of {len(rows)} "
          f"(deployment: {args.deployment}"
          + (f"; {withheld} withheld as test/training-only" if withheld else "")
          + ")", file=sys.stderr)

    if args.geography:
        cands = [(r, s, o) for (r, s, o) in cands if r.get("geography_id") == args.geography]
        print(f"[plan] geography {args.geography}: {len(cands)} dataset(s), "
              f"{sum(len(o) for _, _, o in cands)} processed raster object(s)",
              file=sys.stderr)

    if args.ids:
        want = {x.strip() for x in args.ids.split(",")}
        cands = [(r, s, o) for (r, s, o) in cands if r["id"] in want]
        missing = want - {r["id"] for r, _, _ in cands}
        if missing:
            print(f"[plan] ids not among candidates: {sorted(missing)}", file=sys.stderr)
    elif args.limit:
        cands = cands[: args.limit]

    if args.list:
        for r, srcs, outs in cands:
            for o in outs:
                print(json.dumps({"id": r["id"], "name": r.get("name_long") or r.get("name") or r["id"],
                                  "geography_id": r["geography_id"],
                                  "deployment": r["deployment"],
                                  "source": srcs[0]["endpoint"],
                                  "output": o["endpoint"]}))
        return 0

    find_gdal()
    state = State(args.state)
    log, counts = [], {}
    total = sum(len(outs) for _, _, outs in cands)
    started, done_n = time.time(), 0
    if not args.quiet:
        print(f"[start] {total} object(s) to consider; the marker decides which need work",
              file=sys.stderr, flush=True)
    for r, srcs, outs in cands:
        src_url = srcs[0]["endpoint"]
        for o in outs:
            t0 = time.time()
            if args.restore or state.needs_work(r, o["endpoint"]):
                workdir = tempfile.mkdtemp(prefix=f"eae500-{r['id'][:8]}-")
                try:
                    if args.restore:
                        status, entry = restore_file(r, o["endpoint"], workdir)
                    else:
                        status, entry = process_file(r, o["endpoint"], src_url, workdir)
                except Exception as e:  # noqa: BLE001
                    status, entry = "failed", {"status": "failed", "reason": str(e)}
                finally:
                    if not args.keep:
                        shutil.rmtree(workdir, ignore_errors=True)
                entry.setdefault("id", r["id"])
                entry.setdefault("name", r.get("name_long") or r.get("name") or r["id"])
                entry.setdefault("output", o["endpoint"])
            else:
                prior = state.data[state.key(r, o["endpoint"])]
                status = "skipped-state"
                entry = {"status": prior.get("status"), "id": r["id"],
                         "name": r["name_long"] or r["name"],
                         "output": o["endpoint"], "reason": "already in state"}
            log.append(entry)
            counts[status] = counts.get(status, 0) + 1
            done_n += 1
            progress(done_n, total, status, entry, time.time() - t0, time.time() - started)
            print(json.dumps(entry), flush=True)
            if status in ("uploaded", "verified", "migrated", "skipped", "restored",
                          "out-of-scope") and entry.get("status"):
                # content-skipped files are cached as "paved", so needs_work
                # treats them as terminal without another download.
                state.record(r, o["endpoint"], {
                    "status": ("paved" if status == "skipped"
                               else status if status == "restored"
                               else entry["status"]),
                    "size": entry.get("size"),
                    "band1_checksum": entry.get("band1_checksum"),
                    "bucket": entry.get("bucket"),
                    "key": entry.get("key")})

    print(f"\n[summary] {counts}", file=sys.stderr)
    if not args.quiet:
        print(f"[summary] elapsed {_hm(time.time() - started)}", file=sys.stderr)
    failures = [e for e in log if e.get("status") == "failed" or e.get("status") == "no-preimage"]
    if failures:
        print(f"[summary] {len(failures)} needing a look:", file=sys.stderr)
        for e in failures[:20]:
            print(f"      {e.get('name') or e.get('id')}: {str(e.get('reason'))[:110]}", file=sys.stderr)
        if len(failures) > 20:
            print(f"      ... and {len(failures) - 20} more", file=sys.stderr)
        print("[summary] nothing was written for those; a rerun retries exactly them",
              file=sys.stderr)
    print(f"[summary] state: {args.state or 'disabled'}", file=sys.stderr)
    return 1 if counts.get("failed", 0) else 0


if __name__ == "__main__":
    sys.exit(main())
