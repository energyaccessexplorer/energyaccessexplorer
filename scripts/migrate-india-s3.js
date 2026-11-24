#!/usr/bin/env node
//
// Migrates India-tree datasets' S3 files from the old shared "world" bucket
// (wri-public-data) to the new dedicated "india" bucket (energyaccess-storage),
// and updates datasets.source_files / datasets.processed_files to match.
//
// Copy-only: never deletes anything from the old bucket. Identifies files to
// migrate purely via the PostgREST API (datasets actually referencing a
// wri-public-data URL under India's geography tree) — never by S3 folder
// listing, since some folders (uploads/, paver-outputs/) are shared across
// all geographies.
//
// Usage:
//   node scripts/migrate-india-s3.js --token=<jwt> [--api=http://eae.localhost/api] [--apply] [--out=manifest.json]
//     [--fields=source_files,processed_files]
//
// Without --apply, runs in dry-run mode: prints the full plan, touches nothing.

const https = require('https');
const http = require('http');
const fs = require('fs');

const INDIA_GEOGRAPHY_ID = '7d10f6b0-32b1-4803-b202-4c4325cc4d83';
const OLD_BUCKET_HOST = 'wri-public-data.s3.amazonaws.com';
const OLD_BUCKET_LEGACY_PREFIX = 'https://s3.amazonaws.com/wri-public-data/';
const NEW_BUCKET_HOST = 'energyaccess-storage.s3.amazonaws.com';
const NEW_BUCKET_NAME = 'india'; // paver-buckets.json config name, for /s3-presigned

function parseArgs() {
  const args = { api: 'http://eae.localhost/api', apply: false, out: null, token: null, paver: null, fields: ['source_files', 'processed_files'] };
  for (const arg of process.argv.slice(2)) {
    const [key, ...rest] = arg.replace(/^--/, '').split('=');
    const value = rest.join('=');
    if (key === 'apply') args.apply = true;
    else if (key === 'api') args.api = value;
    else if (key === 'out') args.out = value;
    else if (key === 'token') args.token = value;
    else if (key === 'paver') args.paver = value;
    else if (key === 'fields') args.fields = value.split(',');
  }
  if (!args.token) {
    console.error('Error: --token is required (a JWT with write access to datasets).');
    process.exit(1);
  }
  const unknown = args.fields.filter((f) => !['source_files', 'processed_files'].includes(f));
  if (unknown.length) {
    console.error(`Error: unknown --fields: ${unknown.join(', ')}`);
    process.exit(1);
  }
  if (!args.paver) args.paver = args.api.replace(/\/api$/, '/paver');
  return args;
}

async function apiGet(api, token, path) {
  const results = [];
  let offset = 0;
  const pageSize = 1000;
  for (;;) {
    const res = await fetch(`${api}${path}`, {
      headers: {
        Authorization: `Bearer ${token}`,
        Range: `${offset}-${offset + pageSize - 1}`,
        'Range-Unit': 'items',
        Prefer: 'count=exact',
      },
      signal: AbortSignal.timeout(30000),
    });
    if (!res.ok && res.status !== 206) {
      throw new Error(`GET ${path} failed: ${res.status} ${await res.text()}`);
    }
    const page = await res.json();
    results.push(...page);
    if (page.length < pageSize) break;
    offset += pageSize;
  }
  return results;
}

async function apiPatch(api, token, path, body) {
  const res = await fetch(`${api}${path}`, {
    method: 'PATCH',
    headers: {
      Authorization: `Bearer ${token}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(30000),
  });
  if (!res.ok) {
    throw new Error(`PATCH ${path} failed: ${res.status} ${await res.text()}`);
  }
}

// Extracts the key (everything after "EnergyAccess/") from either URL form,
// and returns null if the endpoint isn't a wri-public-data URL at all, or
// already points at the new bucket (already migrated).
function extractKey(endpoint) {
  if (!endpoint) return null;
  if (endpoint.includes(NEW_BUCKET_HOST)) return null; // already migrated

  let path = null;
  if (endpoint.startsWith(`https://${OLD_BUCKET_HOST}/`)) {
    path = endpoint.slice(`https://${OLD_BUCKET_HOST}/`.length);
  } else if (endpoint.startsWith(OLD_BUCKET_LEGACY_PREFIX)) {
    path = endpoint.slice(OLD_BUCKET_LEGACY_PREFIX.length);
  }
  if (path === null) return null;

  const idx = path.indexOf('EnergyAccess/');
  if (idx === -1) return null;
  return path.slice(idx + 'EnergyAccess/'.length);
}

function newEndpointFor(key) {
  return `https://${NEW_BUCKET_HOST}/EnergyAccess/${key}`;
}

const REQUEST_TIMEOUT_MS = 30000;

async function getPresignedUrl(paverBase, token, method, key) {
  const idx = key.lastIndexOf('/');
  const directory = idx === -1 ? '' : key.slice(0, idx);
  const filename = idx === -1 ? key : key.slice(idx + 1);
  const url = `${paverBase}/s3-presigned?directory=${encodeURIComponent('EnergyAccess/' + directory)}&filename=${encodeURIComponent(filename)}&s3=${NEW_BUCKET_NAME}&method=${method}`;
  const res = await fetch(url, { headers: { Authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS) });
  if (!res.ok) throw new Error(`presign failed for ${key}: ${res.status} ${await res.text()}`);
  return res.text();
}

// Streams GET(oldUrl) -> PUT(presigned new url), no buffering of the full
// file in memory. Uses UNSIGNED-PAYLOAD-compatible presigned URL (paver's
// s3presigned already supports streaming PUT via query-string auth).
// Every socket gets an explicit timeout so a hung connection fails loudly
// instead of blocking a worker (and the whole pool) forever.
function streamCopy(oldUrl, presignedPutUrl) {
  return new Promise((resolve, reject) => {
    let settled = false;
    const fail = (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    };

    const getReq = https.get(oldUrl, (getRes) => {
      if (getRes.statusCode !== 200) {
        fail(new Error(`GET ${oldUrl} -> ${getRes.statusCode}`));
        getRes.resume();
        return;
      }
      const dest = new URL(presignedPutUrl);
      const putReq = https.request(
        {
          hostname: dest.hostname,
          path: dest.pathname + dest.search,
          method: 'PUT',
          headers: {
            'content-length': getRes.headers['content-length'],
            'content-type': getRes.headers['content-type'] || 'application/octet-stream',
          },
        },
        (putRes) => {
          let body = '';
          putRes.on('data', (c) => (body += c));
          putRes.on('end', () => {
            if (settled) return;
            settled = true;
            if (putRes.statusCode >= 200 && putRes.statusCode < 300) resolve();
            else reject(new Error(`PUT -> ${putRes.statusCode} ${body}`));
          });
        },
      );
      putReq.setTimeout(REQUEST_TIMEOUT_MS, () => putReq.destroy(new Error('PUT timed out')));
      putReq.on('error', fail);
      getRes.on('error', fail);
      getRes.pipe(putReq);
    });
    getReq.setTimeout(REQUEST_TIMEOUT_MS, () => getReq.destroy(new Error('GET timed out')));
    getReq.on('error', fail);
  });
}

async function objectExists(headUrl) {
  return new Promise((resolve) => {
    const req = https.request(headUrl, { method: 'HEAD' }, (res) => {
      res.resume();
      resolve(res.statusCode >= 200 && res.statusCode < 300);
    });
    req.setTimeout(REQUEST_TIMEOUT_MS, () => req.destroy());
    req.on('error', () => resolve(false));
    req.end();
  });
}

async function main() {
  const args = parseArgs();

  console.log(`API:   ${args.api}`);
  console.log(`Paver: ${args.paver}`);
  console.log(`Mode:  ${args.apply ? 'APPLY (will copy + patch)' : 'DRY RUN (no changes)'}`);
  console.log(`Fields: ${args.fields.join(', ')}`);
  console.log();

  console.log('Fetching India geography tree...');
  const tree = await apiGet(args.api, args.token, `/geographies_tree_up?path=cs.{${INDIA_GEOGRAPHY_ID}}&select=id`);
  const geographyIds = tree.map((g) => g.id);
  console.log(`  ${geographyIds.length} geographies in India's tree.`);

  console.log('Fetching India-tree datasets...');
  const idFilter = `in.(${geographyIds.join(',')})`;
  const datasets = await apiGet(
    args.api,
    args.token,
    `/datasets?geography_id=${encodeURIComponent(idFilter)}&select=id,source_files,processed_files`,
  );
  console.log(`  ${datasets.length} datasets.`);
  console.log();

  // Build the migration plan.
  const plan = []; // { datasetId, field, updatedArray }
  const uniqueKeys = new Map(); // key -> { oldUrl, newUrl }

  for (const ds of datasets) {
    for (const field of args.fields) {
      const arr = ds[field] || [];
      let changed = false;
      const keysTouched = [];
      const updated = arr.map((entry) => {
        const key = extractKey(entry.endpoint);
        if (!key) return entry;
        changed = true;
        keysTouched.push(key);
        if (!uniqueKeys.has(key)) {
          uniqueKeys.set(key, { oldUrl: entry.endpoint, newUrl: newEndpointFor(key) });
        }
        return { ...entry, endpoint: newEndpointFor(key) };
      });
      if (changed) plan.push({ datasetId: ds.id, field, updated, keysTouched });
    }
  }

  console.log(`Plan: ${uniqueKeys.size} unique files to copy, ${plan.length} dataset field updates across ${new Set(plan.map((p) => p.datasetId)).size} datasets.`);
  console.log();

  const manifest = { startedAt: new Date().toISOString(), apply: args.apply, copies: [], patches: [], errors: [] };
  const outPath = args.out || `migration-manifest-${Date.now()}.json`;

  function checkpoint() {
    fs.writeFileSync(outPath, JSON.stringify(manifest, null, 2));
  }
  // Checkpoint on interruption too, so a killed/crashed run doesn't lose its
  // progress record (the copy/patch work already done is real and safe to
  // leave as-is — only the bookkeeping would otherwise be lost).
  for (const sig of ['SIGINT', 'SIGTERM']) {
    process.on(sig, () => {
      manifest.finishedAt = new Date().toISOString();
      manifest.interrupted = true;
      checkpoint();
      console.log(`\nInterrupted — manifest checkpointed to ${outPath}`);
      process.exit(1);
    });
  }

  // Runs `worker(item)` over `items` with up to `concurrency` in flight at once.
  async function pool(items, concurrency, worker) {
    let next = 0;
    let done = 0;
    async function run() {
      while (next < items.length) {
        const i = next++;
        await worker(items[i], i);
        done++;
        if (done % 50 === 0 || done === items.length) {
          console.log(`  progress: ${done}/${items.length}`);
          checkpoint();
        }
      }
    }
    await Promise.all(Array.from({ length: Math.min(concurrency, items.length) }, run));
  }

  // Copy step.
  const copyEntries = [...uniqueKeys.entries()];
  console.log(`Copying ${copyEntries.length} files${args.apply ? '' : ' (dry run)'}...`);
  await pool(copyEntries, args.apply ? 8 : 1, async ([key, { oldUrl, newUrl }]) => {
    if (!args.apply) {
      manifest.copies.push({ key, oldUrl, newUrl, status: 'dry-run' });
      return;
    }
    try {
      const already = await objectExists(newUrl);
      if (already) {
        manifest.copies.push({ key, oldUrl, newUrl, status: 'skipped-exists' });
        return;
      }
      let lastErr;
      for (let attempt = 1; attempt <= 3; attempt++) {
        try {
          const presignedPut = await getPresignedUrl(args.paver, args.token, 'PUT', key);
          await streamCopy(oldUrl, presignedPut);
          manifest.copies.push({ key, oldUrl, newUrl, status: 'copied' });
          lastErr = null;
          break;
        } catch (e) {
          lastErr = e;
          if (attempt < 3) await new Promise((r) => setTimeout(r, 500 * attempt));
        }
      }
      if (lastErr) throw lastErr;
    } catch (e) {
      console.error(`ERROR copying ${key}: ${e.message}`);
      manifest.errors.push({ key, oldUrl, newUrl, step: 'copy', error: e.message });
    }
  });
  console.log();

  // DB update step. Skip datasets whose files all failed to copy.
  const failedKeys = new Set(manifest.errors.filter((e) => e.step === 'copy').map((e) => e.key));

  console.log(`Patching ${plan.length} dataset fields${args.apply ? '' : ' (dry run)'}...`);
  await pool(plan, args.apply ? 8 : 1, async (item) => {
    const hasFailedKey = item.keysTouched.some((key) => failedKeys.has(key));

    if (!args.apply) {
      manifest.patches.push({ datasetId: item.datasetId, field: item.field, status: 'dry-run', value: item.updated });
      return;
    }
    if (hasFailedKey) {
      manifest.patches.push({ datasetId: item.datasetId, field: item.field, status: 'skipped-copy-failed' });
      return;
    }
    try {
      await apiPatch(args.api, args.token, `/datasets?id=eq.${item.datasetId}`, { [item.field]: item.updated });
      manifest.patches.push({ datasetId: item.datasetId, field: item.field, status: 'patched' });
    } catch (e) {
      console.error(`ERROR patching dataset ${item.datasetId} (${item.field}): ${e.message}`);
      manifest.errors.push({ datasetId: item.datasetId, field: item.field, step: 'patch', error: e.message });
    }
  });

  manifest.finishedAt = new Date().toISOString();
  checkpoint();
  console.log();
  console.log(`Manifest written to ${outPath}`);
  console.log(`Copies: ${manifest.copies.length}, Patches: ${manifest.patches.length}, Errors: ${manifest.errors.length}`);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
