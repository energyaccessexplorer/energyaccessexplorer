#!/usr/bin/env node

const http = require('http');
const https = require('https');
const fs = require('fs');
const path = require('path');
const { createProxyServer } = require('http-proxy');
const { exec, execSync } = require('child_process');
const chokidar = require('chokidar');
const crypto = require('crypto');

const PORT = 80;

// Worktree mode: listen on a unix socket instead of port 80. The main
// instance (no DEV_SOCKET) routes <name>.eae.localhost to /tmp/eae-dev-<name>.sock.
const DEV_SOCKET = process.env.DEV_SOCKET || null;

// Mock auth — private key for signing dev JWTs (RS256)
let MOCK_AUTH_PRIVATE_KEY = null;
try {
  const jwk = JSON.parse(fs.readFileSync(path.join(__dirname, 'ea-private.jwk'), 'utf8'));
  MOCK_AUTH_PRIVATE_KEY = crypto.createPrivateKey({ key: jwk, format: 'jwk' });
  console.log('[AUTH] Mock auth enabled (ea-private.jwk loaded)');
} catch (_) {
  console.warn('[AUTH] ea-private.jwk not found — mock auth disabled');
}

function generateJWT(claims) {
  const header  = Buffer.from(JSON.stringify({ alg: 'RS256', typ: 'JWT' })).toString('base64url');
  const payload = Buffer.from(JSON.stringify(claims)).toString('base64url');
  const input   = `${header}.${payload}`;
  const sig     = crypto.sign('RSA-SHA256', Buffer.from(input), MOCK_AUTH_PRIVATE_KEY).toString('base64url');
  return `${input}.${sig}`;
}

const PG_SOCKET_DIR = '/tmp/eae-postgres';

function lookupUserId(email) {
  const query = `SELECT id FROM users WHERE email='${email.replace(/'/g, "''")}' LIMIT 1`;
  return new Promise(resolve => {
    exec(`psql -h "${PG_SOCKET_DIR}" -U maca -d eae -t -c "${query}"`, (err, stdout) => {
      resolve(err ? null : stdout.trim() || null);
    });
  });
}

// AWS SigV4 pre-signed S3 PUT URL (mirrors what noop.nu/auth/s3-signed-url does in prod)
function s3PresignedPut(objectKey, contentType) {
  const now      = new Date();
  const dateStr  = now.toISOString().slice(0, 10).replace(/-/g, '');
  const dtStr    = now.toISOString().replace(/[-:.]/g, '').slice(0, 15) + 'Z';
  const host     = `${S3_BUCKET}.s3.amazonaws.com`;
  const scope    = `${dateStr}/${S3_REGION}/s3/aws4_request`;
  const signedHeaders = 'content-type;host;x-amz-acl';

  const params = [
    ['X-Amz-Algorithm',    'AWS4-HMAC-SHA256'],
    ['X-Amz-Credential',   `${S3_KEY}/${scope}`],
    ['X-Amz-Date',         dtStr],
    ['X-Amz-Expires',      '3600'],
    ['X-Amz-SignedHeaders', signedHeaders],
  ].sort(([a], [b]) => a < b ? -1 : 1);

  const qs = params.map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join('&');
  const canonicalUri = `/${objectKey}`;
  const canonicalHeaders = `content-type:${contentType}\nhost:${host}\nx-amz-acl:public-read\n`;
  const canonicalRequest = ['PUT', canonicalUri, qs, canonicalHeaders, signedHeaders, 'UNSIGNED-PAYLOAD'].join('\n');
  const reqHash = crypto.createHash('sha256').update(canonicalRequest).digest('hex');
  const stringToSign = `AWS4-HMAC-SHA256\n${dtStr}\n${scope}\n${reqHash}`;

  const hmac = (k, d) => crypto.createHmac('sha256', k).update(d).digest();
  const signingKey = hmac(hmac(hmac(hmac(`AWS4${S3_SECRET}`, dateStr), S3_REGION), 's3'), 'aws4_request');
  const sig = crypto.createHmac('sha256', signingKey).update(stringToSign).digest('hex');

  return `https://${host}${canonicalUri}?${qs}&X-Amz-Signature=${sig}`;
}

const PGREST_SOCKET = process.env.PGREST_SOCKET || '/tmp/eae-pgrest.sock';
// Worktree mode gets its own Paver socket (named after the worktree, set by
// run-worktree); the main instance uses the shared /tmp/paver-server.sock.
const PAVER_SOCKET = process.env.PAVER_SOCKET || '/tmp/paver-server.sock';
const DEPARTER_SOCKET = '/tmp/departer-server.sock';
const DEPARTER_BUILDS = path.join(__dirname, 'data/departer-builds');
const CACHE_DIR = path.join(__dirname, 'cache/s3-proxy');
const GEOTIFF_TEST_DIR = path.join(__dirname, 'cache/geotiff-test');

// Temporary store for presigned URLs so the proxy handler can forward to S3
const presignCache = new Map(); // fileId → { presignedUrl, contentType }

// S3 credentials from paver-buckets.json (gitignored — absent in worktrees, so presigned uploads are disabled there).
let S3_KEY, S3_SECRET, S3_REGION = 'us-east-1', S3_BUCKET = 'wri-public-data';
try {
  const bucketsPath = process.env.PAVER_BUCKETS || path.join(__dirname, 'paver/paver-buckets.json');
  const paverBuckets = JSON.parse(fs.readFileSync(bucketsPath, 'utf8'));
  const s3WorldBucket = paverBuckets.find(b => b.name === 'world');
  S3_KEY    = s3WorldBucket?.key;
  S3_SECRET = s3WorldBucket?.secret;
  S3_REGION = s3WorldBucket?.region || S3_REGION;
  S3_BUCKET = s3WorldBucket?.bucket || S3_BUCKET;
} catch (_) {
  console.warn('[S3] paver-buckets.json not found — presigned S3 uploads disabled');
}
const S3_UPLOADS_DIR = 'EnergyAccess/uploads';

// WebSocket clients for live reload (using Server-Sent Events)
const clients = new Set();

// Create proxy for PostgREST
const proxy = createProxyServer({
  target: { socketPath: PGREST_SOCKET }
});

// Proxies for the paver and departer unix-socket services (mirrors prod nginx)
const paverProxy = createProxyServer({ target: { socketPath: PAVER_SOCKET } });
const departerProxy = createProxyServer({ target: { socketPath: DEPARTER_SOCKET } });

// Subdomain router (main instance only): <name>.eae.localhost → the worktree
// dev-server listening on /tmp/eae-dev-<name>.sock. Socket existence is checked
// per-request so worktrees can come and go without restarting this server.
const worktreeProxy = createProxyServer({});

function worktreeSocketFor(hostHeader) {
  if (DEV_SOCKET) return null; // worktree instances don't route to other worktrees
  const host = (hostHeader || '').split(':')[0];
  const m = host.match(/^([A-Za-z0-9_-]+)\.eae\.localhost$/);
  if (!m) return null;
  const sock = `/tmp/eae-dev-${m[1]}.sock`;
  return fs.existsSync(sock) ? sock : { missing: m[1] };
}

// Catches the confusing case of a `<name>.localhost` host that's missing the
// `.eae.` segment (e.g. `subgeographies.localhost` instead of
// `subgeographies.eae.localhost`): without this it silently falls through
// and gets served by the main checkout instead of the intended worktree.
function unqualifiedWorktreeHost(hostHeader) {
  if (DEV_SOCKET) return null; // only the main instance owns this ambiguity
  const host = (hostHeader || '').split(':')[0];
  if (host === 'eae.localhost') return null;
  const m = host.match(/^([A-Za-z0-9_-]+)\.localhost$/);
  return m ? m[1] : null;
}

// Don't let a service hiccup take down the dev server
for (const p of [proxy, paverProxy, departerProxy, worktreeProxy]) {
  p.on('error', (err, req, res) => {
    console.error(`[PROXY] ${err.code || err.message}`);
    if (res && res.writeHead && !res.headersSent) {
      res.writeHead(502, { 'Content-Type': 'text/plain' });
      res.end('Bad Gateway: upstream service not reachable');
    }
  });
}

// Ensure cache directory exists
if (!fs.existsSync(CACHE_DIR)) {
  fs.mkdirSync(CACHE_DIR, { recursive: true });
  console.log(`[CACHE] Created cache directory: ${CACHE_DIR}`);
}

// S3 caching proxy function
function proxyCachedS3File(s3Url, res) {
  // Create a hash of the URL to use as filename
  const urlHash = crypto.createHash('md5').update(s3Url).digest('hex');
  const cacheFile = path.join(CACHE_DIR, urlHash);
  const metaFile = cacheFile + '.meta';

  // Check if file exists in cache. Existence alone is not enough: a partial
  // download can leave a truncated cache file behind, so verify the body's
  // real size against the recorded one and treat a mismatch as a miss.
  if (fs.existsSync(cacheFile) && fs.existsSync(metaFile)) {
    let meta = null;
    try { meta = JSON.parse(fs.readFileSync(metaFile, 'utf8')); } catch { meta = null; }

    const expected = Number(meta && meta.contentLength);
    const actual = fs.existsSync(cacheFile) ? fs.statSync(cacheFile).size : -1;

    if (meta && Number.isFinite(expected) && expected > 0 && actual === expected) {
      console.log(`[CACHE HIT] ${s3Url}`);

      res.writeHead(200, {
        'Content-Type': meta.contentType || 'application/octet-stream',
        'Content-Length': expected,
        'Cache-Control': 'public, max-age=31536000',
        'X-Cache': 'HIT'
      });

      const readStream = fs.createReadStream(cacheFile);
      readStream.pipe(res);
      return;
    }

    // Incomplete/corrupt entry — drop it and fall through to a fetch.
    console.warn(`[CACHE CORRUPT] ${s3Url} (have ${actual}, want ${expected}) — refetching`);
    try { fs.unlinkSync(cacheFile); } catch {}
    try { fs.unlinkSync(metaFile); } catch {}
  }

  // Cache miss - fetch from S3
  console.log(`[CACHE MISS] Fetching ${s3Url}`);

  https.get(s3Url, (s3Res) => {
    if (s3Res.statusCode !== 200) {
      res.writeHead(s3Res.statusCode, s3Res.headers);
      s3Res.pipe(res);
      return;
    }

    const contentType = s3Res.headers['content-type'] || 'application/octet-stream';
    const contentLength = Number(s3Res.headers['content-length']) || undefined;

    // Stream through a temp file and only promote it to a real cache entry
    // (temp + rename, meta written last) once the body has fully landed, so a
    // partial download can never become a valid, servable entry.
    const tmpFile = cacheFile + '.tmp';
    const writeStream = fs.createWriteStream(tmpFile);
    let bytes = 0;
    s3Res.on('data', c => { bytes += c.length; });

    const finishMeta = () => {
      if (contentLength !== undefined && bytes !== contentLength) {
        throw new Error(`short body: got ${bytes}, expected ${contentLength}`);
      }
      fs.writeFileSync(metaFile + '.tmp', JSON.stringify({
        url: s3Url,
        contentType,
        contentLength: bytes,
        cachedAt: new Date().toISOString()
      }));
      fs.renameSync(tmpFile, cacheFile);
      fs.renameSync(metaFile + '.tmp', metaFile);
      console.log(`[CACHE] Saved ${s3Url} to cache (${bytes} bytes)`);
    };

    res.writeHead(200, {
      'Content-Type': contentType,
      'Content-Length': contentLength,
      'Cache-Control': 'public, max-age=31536000',
      'X-Cache': 'MISS'
    });

    s3Res.pipe(writeStream);
    s3Res.pipe(res);

    writeStream.on('finish', () => {
      try { finishMeta(); }
      catch (err) {
        console.error(`[CACHE ERROR] ${s3Url}:`, err.message);
        try { fs.unlinkSync(tmpFile); } catch {}
      }
    });

    // A stall/abort mid-body leaves a short response with a Content-Length
    // outstanding; destroying the response makes the browser reject the
    // fetch() instead of waiting forever on a body that will never arrive.
    const discard = (err) => {
      console.error(`[CACHE ERROR] Failed to cache ${s3Url}:`, err.message);
      try { fs.unlinkSync(tmpFile); } catch {}
      try { fs.unlinkSync(metaFile + '.tmp'); } catch {}
      if (!res.writableEnded) res.destroy();
    };
    writeStream.on('error', discard);

    // These fire on the response stream, not the request, so without them a
    // mid-body ECONNRESET/abort leaves the client connection open forever.
    s3Res.on('error', discard);
    s3Res.on('aborted', () => discard(new Error('S3 response aborted')));
    s3Res.on('close', () => {
      if (contentLength !== undefined && bytes !== contentLength) discard(new Error('S3 response closed early'));
    });
  }).on('error', (err) => {
    console.error(`[S3 FETCH ERROR] ${s3Url}:`, err.message);
    if (!res.headersSent) {
      res.writeHead(502, { 'Content-Type': 'text/plain' });
      res.end('Bad Gateway: Failed to fetch from S3');
    } else {
      res.destroy();
    }
  });
}

// Watch source files and trigger rebuilds
console.log('[DEV-SERVER] Starting file watcher for source files...');
console.log('[DEV-SERVER] Watching: tool/src/, tool/stylesheets/, tool/views/, tool/locales/');
console.log('[DEV-SERVER] Watching: admin/src/');

let buildInProgress = false;
let pendingBuild = false;

// Watch-triggered rebuilds must skip the `lint` target: it runs
// `eslint --fix` directly on the watched src/ directory, which rewrites
// files there and re-triggers the watcher, causing an endless
// build -> lint -> change -> build loop. Linting still runs via the
// normal `bmake`/`bmake default` entry point outside this dev loop.
const BUILD_TARGETS = {
  tool: 'reconfig build',
  admin: 'build',
};

// A single git operation (merge, checkout, rebase --continue) can touch
// dozens of watched files in one burst, each on its own chokidar timer —
// without debouncing, that fires a build per file instead of one build for
// the whole burst. 500ms of quiet after the last change is plenty for a
// human edit but short enough that it doesn't feel laggy.
const BUILD_DEBOUNCE_MS = 500;
const debounceTimers = {};
let loggedMidMergeSkip = false;

function scheduleBuild(project) {
  clearTimeout(debounceTimers[project]);
  debounceTimers[project] = setTimeout(() => runBuild(project), BUILD_DEBOUNCE_MS);
}

// While a merge/rebase/cherry-pick is unresolved, source files routinely
// contain conflict markers and git keeps touching files as the user stages
// resolutions — every one of those touches would otherwise queue a build
// that's doomed to fail on broken syntax. Skip until the repo is clean.
function isMidMergeOrRebase() {
  let gitDir;
  try {
    gitDir = execSync('git rev-parse --git-dir', { cwd: __dirname, encoding: 'utf8' }).trim();
  } catch (e) {
    return false;
  }
  if (!path.isAbsolute(gitDir)) gitDir = path.join(__dirname, gitDir);
  return ['MERGE_HEAD', 'CHERRY_PICK_HEAD', 'rebase-merge', 'rebase-apply']
    .some((name) => fs.existsSync(path.join(gitDir, name)));
}

const waitingForMergeResolution = new Set();
let mergeWatchTimer = null;

function runBuild(project) {
  if (isMidMergeOrRebase()) {
    if (!loggedMidMergeSkip) {
      console.log('[BUILD] Skipping — repo has an unresolved merge/rebase; will resume once it\'s clean');
      loggedMidMergeSkip = true;
    }
    // Resolving a merge doesn't necessarily touch files again (the working
    // tree already holds the resolved content), so nothing may fire a
    // 'change' event once MERGE_HEAD goes away — poll instead so the build
    // actually resumes rather than sitting stale until an unrelated edit.
    waitingForMergeResolution.add(project);
    if (!mergeWatchTimer) {
      mergeWatchTimer = setInterval(() => {
        if (!isMidMergeOrRebase()) {
          clearInterval(mergeWatchTimer);
          mergeWatchTimer = null;
          loggedMidMergeSkip = false;
          console.log('[BUILD] Merge/rebase resolved — resuming build');
          const projects = [...waitingForMergeResolution];
          waitingForMergeResolution.clear();
          projects.forEach(runBuild);
        }
      }, 2000);
    }
    return;
  }
  loggedMidMergeSkip = false;

  if (buildInProgress) {
    pendingBuild = project;
    return;
  }

  buildInProgress = true;
  console.log(`[BUILD] Running bmake for ${project}...`);

  exec(`cd ${path.join(__dirname, project)} && bmake ${BUILD_TARGETS[project]}`, (error, stdout, stderr) => {
    buildInProgress = false;

    if (error) {
      console.error(`[BUILD ERROR] ${project}:`, error.message);
      return;
    }

    if (stderr) {
      console.error(`[BUILD STDERR] ${project}:`, stderr);
    }

    console.log(`[BUILD] ${project} build complete`);

    // Notify clients to reload CSS
    console.log(`[RELOAD] Notifying ${clients.size} connected clients`);
    clients.forEach(client => {
      try {
        client.write(`data: ${JSON.stringify({ action: 'reload' })}\n\n`);
      } catch (e) {
        clients.delete(client);
      }
    });

    // Run pending build if any
    if (pendingBuild) {
      const project = pendingBuild;
      pendingBuild = false;
      runBuild(project);
    }
  });
}

// Watch tool source files
const toolWatcher = chokidar.watch([
  'tool/src',
  'tool/stylesheets',
  'tool/views',
  'tool/locales'
], {
  persistent: true,
  ignoreInitial: true,
  usePolling: false,
  cwd: __dirname,
  ignored: (watchedPath) => watchedPath.endsWith('translations.js.tmp'),
  awaitWriteFinish: {
    stabilityThreshold: 300,
    pollInterval: 100
  }
});

toolWatcher.on('ready', () => {
  console.log('[DEV-SERVER] Tool file watcher ready');
  console.log('[DEV-SERVER] Watching paths:', toolWatcher.getWatched());
});

toolWatcher.on('add', (addedPath) => {
  console.log(`[ADD] ${addedPath}`);
});

toolWatcher.on('change', (changedPath) => {
  console.log(`[CHANGE] ${changedPath}`);
  scheduleBuild('tool');
});

toolWatcher.on('unlink', (removedPath) => {
  console.log(`[REMOVE] ${removedPath}`);
});

toolWatcher.on('error', (error) => {
  console.error('[WATCHER ERROR] tool:', error);
});

// Watch admin source files
const adminWatcher = chokidar.watch([
  'admin/src'
], {
  persistent: true,
  ignoreInitial: true,
  usePolling: false,
  cwd: __dirname,
  ignored: (watchedPath) => watchedPath.endsWith('config-extras.js'),
  awaitWriteFinish: {
    stabilityThreshold: 300,
    pollInterval: 100
  }
});

adminWatcher.on('ready', () => {
  console.log('[DEV-SERVER] Admin file watcher ready');
  console.log('[DEV-SERVER] Admin watching paths:', adminWatcher.getWatched());
});

adminWatcher.on('add', (addedPath) => {
  console.log(`[ADD] ${addedPath}`);
});

adminWatcher.on('change', (changedPath) => {
  console.log(`[CHANGE] ${changedPath}`);
  scheduleBuild('admin');
});

adminWatcher.on('unlink', (removedPath) => {
  console.log(`[REMOVE] ${removedPath}`);
});

adminWatcher.on('error', (error) => {
  console.error('[WATCHER ERROR] admin:', error);
});

// S3 proxy fetch interceptor
const S3_PROXY_SCRIPT = `
<script>
(function() {
  const originalFetch = window.fetch;
  window.fetch = function(url, options) {
    if (typeof url === 'string' && url.includes('wri-public-data.s3.amazonaws.com')) {
      url = url.replace('https://wri-public-data.s3.amazonaws.com/', '/s3-proxy/');
      console.log('[S3 Proxy] Redirected to:', url);
    }
    return originalFetch.call(this, url, options);
  };
  console.log('[S3 Proxy] Fetch interceptor installed');
})();
</script>
`;

// Live reload client script
const RELOAD_SCRIPT = `
<script>
(function() {
  const evtSource = new EventSource('/__live_reload__');
  evtSource.onmessage = function(e) {
    const data = JSON.parse(e.data);
    if (data.action === 'reload') {
      console.log('[Live Reload] Reloading CSS...');
      const links = document.querySelectorAll('link[rel="stylesheet"]');
      links.forEach(link => {
        const href = link.href.split('?')[0];
        link.href = href + '?' + Date.now();
      });
    }
  };
  console.log('[Live Reload] Connected');
})();
</script>
`;

function safeJoin(root, urlPath) {
  let decoded;
  try {
    decoded = decodeURIComponent(urlPath);
  } catch {
    return null;
  }
  const filePath = path.join(root, decoded);
  if (filePath !== root && !filePath.startsWith(root + path.sep)) return null;
  return filePath;
}

function serveStatic(filePath, res, url, fullUrl, host) {
  host = host || 'eae.localhost';
  if (!fs.existsSync(filePath)) {
    res.writeHead(404, { 'Content-Type': 'text/plain' });
    res.end('Not Found');
    return;
  }

  const stat = fs.statSync(filePath);

  // If directory, redirect to URL with trailing slash to fix relative paths
  if (stat.isDirectory()) {
    if (url && !url.endsWith('/')) {
      // Preserve query string in redirect
      const queryString = fullUrl && fullUrl.includes('?') ? fullUrl.substring(fullUrl.indexOf('?')) : '';
      res.writeHead(301, { 'Location': url + '/' + queryString });
      res.end();
      return;
    }
    filePath = path.join(filePath, 'index.html');
    if (!fs.existsSync(filePath)) {
      res.writeHead(404, { 'Content-Type': 'text/plain' });
      res.end('Not Found');
      return;
    }
  }

  const ext = path.extname(filePath);
  const contentTypes = {
    '.html': 'text/html; charset=UTF-8',
    '.css': 'text/css',
    '.js': 'application/javascript',
    '.json': 'application/json',
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.gif': 'image/gif',
    '.svg': 'image/svg+xml',
    '.ico': 'image/x-icon',
    '.woff': 'font/woff',
    '.woff2': 'font/woff2',
    '.ttf': 'font/ttf',
    '.eot': 'application/vnd.ms-fontobject',
    '.log': 'text/plain; charset=UTF-8',
    '.zip': 'application/zip'
  };

  const contentType = contentTypes[ext] || 'application/octet-stream';
  let content = fs.readFileSync(filePath);

  // Inject S3 proxy and live reload scripts into HTML files
  if (ext === '.html') {
    let html = content.toString();
    if (html.includes('</head>')) {
      html = html.replace('</head>', `${S3_PROXY_SCRIPT}${RELOAD_SCRIPT}</head>`);
      content = Buffer.from(html);
    }
  }

  // Rewrite production auth server URL to local mock for .html and .js files
  if (ext === '.html' || ext === '.js') {
    let text = content.toString();
    // Plain URL (used in config.js) and base64-encoded URL (used in login.html)
    if (text.includes('noop.nu/auth') || text.includes('aHR0cHM6Ly9ub29wLm51L2F1dGg=')) {
      text = text.replaceAll('https://noop.nu/auth', `http://${host}/auth`);
      text = text.replaceAll('aHR0cHM6Ly9ub29wLm51L2F1dGg=', Buffer.from(`http://${host}/auth`).toString('base64'));
      content = Buffer.from(text);
    }
  }

  const headers = {
    'Content-Type': contentType,
    'Content-Length': content.length,
    'ETag': `"${stat.size.toString(16)}-${Math.floor(stat.mtimeMs).toString(16)}"`,
    'Cache-Control': 'no-cache',
    'Expires': '-1',
  };

  res.writeHead(200, headers);
  res.end(content);
}

const server = http.createServer((req, res) => {
  const fullUrl = req.url;
  // Strip query string for static file serving (but preserve for API)
  const url = fullUrl.split('?')[0];

  // Route worktree subdomains before anything else
  const wtSock = worktreeSocketFor(req.headers.host);
  if (wtSock) {
    if (wtSock.missing) {
      res.writeHead(404, { 'Content-Type': 'text/plain' });
      res.end(`No dev-server running for worktree '${wtSock.missing}' (expected /tmp/eae-dev-${wtSock.missing}.sock — start it with run-worktree)`);
      return;
    }
    worktreeProxy.web(req, res, { target: { socketPath: wtSock } });
    return;
  }

  const unqualifiedName = unqualifiedWorktreeHost(req.headers.host);
  if (unqualifiedName) {
    res.writeHead(404, { 'Content-Type': 'text/plain' });
    res.end(`Unrecognized host '${req.headers.host}' — did you mean '${unqualifiedName}.eae.localhost'? (the main checkout serves eae.localhost; worktrees serve <name>.eae.localhost)`);
    return;
  }

  // Mock auth service — handles login requests locally instead of noop.nu
  if (url === '/auth/login') {
    res.setHeader('Access-Control-Allow-Origin', req.headers.origin || '*');
    res.setHeader('Access-Control-Allow-Headers', 'Content-Type');

    if (req.method === 'OPTIONS') { res.writeHead(204); res.end(); return; }

    if (!MOCK_AUTH_PRIVATE_KEY) {
      res.writeHead(503); res.end('Mock auth not configured (ea-private.jwk missing)'); return;
    }

    let body = '';
    req.on('data', chunk => body += chunk);
    req.on('end', async () => {
      try {
        const { email } = JSON.parse(body);
        const userId = await lookupUserId(email);
        if (!userId) { res.writeHead(401); res.end('Unknown user'); return; }
        const now   = Math.floor(Date.now() / 1000);
        const token = generateJWT({ id: userId, iat: now, exp: now + 86400 });
        res.writeHead(200, { 'Content-Type': 'text/plain' });
        res.end(token);
        console.log(`[AUTH] Mock token issued for ${email}`);
      } catch (e) {
        res.writeHead(400); res.end('Bad request');
      }
    });
    return;
  }

  // S3 pre-signed URL — mirrors noop.nu/auth/s3-signed-url used in production
  if (url === '/auth/s3-signed-url') {
    res.setHeader('Access-Control-Allow-Origin', req.headers.origin || '*');
    res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization');

    if (req.method === 'OPTIONS') { res.writeHead(204); res.end(); return; }

    if (!S3_KEY) {
      res.writeHead(503); res.end('S3 uploads not configured (paver-buckets.json missing)'); return;
    }

    let body = '';
    req.on('data', c => body += c);
    req.on('end', () => {
      try {
        const { path: fileId, 'content-type': contentType } = JSON.parse(body);
        const objectKey = `${S3_UPLOADS_DIR}/${fileId}`;
        const presignedUrl = s3PresignedPut(objectKey, contentType);
        presignCache.set(fileId, { presignedUrl, contentType });
        setTimeout(() => presignCache.delete(fileId), 7200000); // expire after 2h
        // Return a local proxy URL — browser PUTs here (same origin, no CORS),
        // and the dev-server forwards to S3 server-side.
        const proxyUrl = `http://${req.headers.host}/s3-proxy-put/${fileId}`;
        console.log(`[S3-PRESIGN] ${objectKey} → proxy ${proxyUrl}`);
        res.writeHead(200, { 'Content-Type': 'text/plain' });
        res.end(proxyUrl);
      } catch (e) {
        console.error('[S3-PRESIGN ERROR]', e.message);
        res.writeHead(400); res.end('Bad request');
      }
    });
    return;
  }

  // S3 upload proxy — browser PUTs here (same origin), we forward to S3 (no CORS needed)
  if (url.startsWith('/s3-proxy-put/') && req.method === 'PUT') {
    const fileId = url.replace('/s3-proxy-put/', '');
    const cached = presignCache.get(fileId);
    if (!cached) { res.writeHead(404); res.end('Unknown upload ID'); return; }

    const { presignedUrl, contentType } = cached;
    const s3Url = new URL(presignedUrl);
    const s3Req = https.request({
      hostname: s3Url.hostname,
      path:     s3Url.pathname + s3Url.search,
      method:   'PUT',
      headers:  {
        'content-type':   contentType,
        'x-amz-acl':      'public-read',
        'content-length': req.headers['content-length'],
      },
    }, (s3Res) => {
      console.log(`[S3-PROXY-PUT] ${fileId} → S3 ${s3Res.statusCode}`);
      res.writeHead(s3Res.statusCode === 200 ? 200 : s3Res.statusCode);
      s3Res.pipe(res);
    });

    s3Req.on('error', (e) => {
      console.error('[S3-PROXY-PUT ERROR]', e.message);
      if (!res.headersSent) { res.writeHead(502); res.end('S3 upload failed'); }
    });

    req.pipe(s3Req);
    return;
  }

  // Live reload event stream
  if (url === '/__live_reload__') {
    res.writeHead(200, {
      'Content-Type': 'text/event-stream',
      'Cache-Control': 'no-cache',
      'Connection': 'keep-alive',
      'Access-Control-Allow-Origin': '*'
    });

    clients.add(res);
    req.on('close', () => clients.delete(res));

    res.write('data: {"action":"connected"}\n\n');
    return;
  }

  // Re-encoded rasters under test; the local database points at them by absolute URL.
  if (url.startsWith('/geotiff-test/')) {
    const filePath = safeJoin(GEOTIFF_TEST_DIR, url.replace('/geotiff-test/', ''));
    if (!filePath || !fs.existsSync(filePath) || !fs.statSync(filePath).isFile()) {
      res.writeHead(404, { 'Content-Type': 'text/plain', 'Access-Control-Allow-Origin': '*' });
      res.end('Not Found');
      return;
    }
    res.writeHead(200, {
      'Content-Type': 'image/tiff',
      'Content-Length': fs.statSync(filePath).size,
      'Access-Control-Allow-Origin': '*',
      // Each file is a new key that never changes; /s3-proxy/ caches the same way.
      'Cache-Control': 'public, max-age=31536000',
    });
    fs.createReadStream(filePath).pipe(res);
    return;
  }

  // S3 caching proxy for wri-public-data
  if (url.startsWith('/s3-proxy/')) {
    const s3Path = url.replace('/s3-proxy/', '');
    const s3Url = `https://wri-public-data.s3.amazonaws.com/${s3Path}`;
    proxyCachedS3File(s3Url, res);
    return;
  }

  // Proxy /api/ requests to PostgREST
  if (url.startsWith('/api/')) {
    req.url = fullUrl.replace('/api', '');
    proxy.web(req, res);
    return;
  }

  // Serve finished departer offline builds + logs (nginx: alias /var/www/departer/)
  // Must come before the /departer proxy below.
  if (url.startsWith('/departer/builds')) {
    const buildPath = url.replace(/^\/departer\/builds\/?/, '');
    serveStatic(path.join(DEPARTER_BUILDS, buildPath), res, url, fullUrl, req.headers.host);
    return;
  }

  // Proxy /departer/ to the departer service (nginx: rewrite ^/departer/(.*) /$1)
  if (url.startsWith('/departer/') || url === '/departer') {
    req.url = fullUrl.replace('/departer', '') || '/';
    departerProxy.web(req, res);
    return;
  }

  // Proxy /paver/ to the paver service (nginx: proxy_pass unix:.../)
  if (url.startsWith('/paver/') || url === '/paver') {
    req.url = fullUrl.replace('/paver', '') || '/';
    paverProxy.web(req, res);
    return;
  }

  // Serve /tool/ from tool/dist (nginx: alias /path/to/tool/dist/)
  if (url.startsWith('/tool/') || url === '/tool') {
    const urlPath = url.replace(/^\/tool\/?/, '');
    const filePath = safeJoin(path.join(__dirname, 'tool/dist'), urlPath);
    if (!filePath) { res.writeHead(404); res.end('Not Found'); return; }
    serveStatic(filePath, res, url, fullUrl, req.headers.host);
    return;
  }

  // Serve /admin/ from admin/dist (nginx: alias /path/to/admin/dist/)
  if (url.startsWith('/admin/') || url === '/admin') {
    const urlPath = url.replace(/^\/admin\/?/, '');
    const filePath = safeJoin(path.join(__dirname, 'admin/dist'), urlPath);
    if (!filePath) { res.writeHead(404); res.end('Not Found'); return; }
    serveStatic(filePath, res, url, fullUrl, req.headers.host);
    return;
  }

  // Serve / from website/dist (nginx: alias /path/to/website/dist/)
  const filePath = safeJoin(path.join(__dirname, 'website/dist'), url === '/' ? '/index.html' : url);
  if (!filePath) { res.writeHead(404); res.end('Not Found'); return; }
  serveStatic(filePath, res, url, fullUrl, req.headers.host);
});

// Proxy websocket upgrades for paver's progress socket (/paver/socket)
server.on('upgrade', (req, socket, head) => {
  socket.on('error', (err) => {
    console.error(`[UPGRADE] ${err.code || err.message}`);
  });

  const wtSock = worktreeSocketFor(req.headers.host);
  if (wtSock && !wtSock.missing) {
    worktreeProxy.ws(req, socket, head, { target: { socketPath: wtSock } });
    return;
  }
  if (req.url.startsWith('/paver/') || req.url === '/paver') {
    req.url = req.url.replace('/paver', '') || '/';
    paverProxy.ws(req, socket, head);
  } else {
    socket.destroy();
  }
});

if (DEV_SOCKET) {
  try { fs.unlinkSync(DEV_SOCKET); } catch (_) {}
  process.on('exit', () => { try { fs.unlinkSync(DEV_SOCKET); } catch (_) {} });
}

server.listen(DEV_SOCKET || PORT, () => {
  console.log(DEV_SOCKET
    ? `Development server (worktree mode) on unix socket ${DEV_SOCKET}`
    : `Development server running on http://localhost:${PORT}`);
  console.log('Routes:');
  console.log('  / -> website/dist/');
  console.log('  /tool/ -> tool/dist/');
  console.log('  /admin/ -> admin/dist/');
  console.log('  /api/ -> PostgREST (unix socket)');
  console.log('  /paver/ -> Paver (unix socket, +ws /paver/socket)');
  console.log('  /departer/ -> Departer (unix socket)');
  console.log('  /departer/builds/ -> data/departer-builds/ (offline zips + logs)');
  console.log('  /s3-proxy/ -> wri-public-data.s3.amazonaws.com (cached)');
  console.log('  /auth/s3-signed-url -> S3 pre-signed PUT URL (mirrors noop.nu/auth)');
  console.log('  /__live_reload__ -> SSE endpoint');
  console.log('');
  console.log(`S3 Cache directory: ${CACHE_DIR}`);
  console.log('');
  console.log('Watching for changes:');
  console.log('  tool/src/, tool/stylesheets/, tool/views/, admin/src/');
});
