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

// Set in worktrees; the main instance routes <name>.eae.localhost to it.
const DEV_SOCKET = process.env.DEV_SOCKET || null;

// Supabase's public paths; the prefix is stripped before the request goes upstream.
const AUTH_TARGET    = 'http://127.0.0.1:54331';
const STORAGE_TARGET = 'http://127.0.0.1:54332';
const PGREST_TARGET  = 'http://127.0.0.1:54333';

const SUPABASE_ROUTES = [
  ['/auth/v1', AUTH_TARGET],
  ['/storage/v1', STORAGE_TARGET],
  ['/rest/v1', PGREST_TARGET],
  ['/api', PGREST_TARGET],
];

// Older builds baked these in; current builds carry SUPABASE_URL and
// SUPABASE_ANON_KEY from the environment.
const PROD_SUPABASE_URL      = 'https://fjuzeptiewrqfxunivnu.supabase.co';
const PROD_SUPABASE_ANON_KEY = 'sb_publishable_fyBFmd4Q_XsbecX6_9-h_w_1_EQz0lF';
const SHARED_ORIGIN          = 'http://eae.localhost';

function readEnvFile(file) {
  const out = {};
  let text;
  try { text = fs.readFileSync(file, 'utf8'); } catch (_) { return out; }
  for (const line of text.split('\n')) {
    const m = line.match(/^([A-Za-z0-9_]+)=(.*)$/);
    if (m) out[m[1]] = m[2];
  }
  return out;
}

// Written by run-supabase.
const SUPABASE_KEYS = readEnvFile(path.join(__dirname, 'data/supabase/keys.env'));
const SUPABASE_ANON_KEY = SUPABASE_KEYS.SUPABASE_ANON_KEY || process.env.SUPABASE_ANON_KEY || null;
const SUPABASE_SERVICE_ROLE_KEY = SUPABASE_KEYS.SUPABASE_SERVICE_ROLE_KEY || null;
const BUILT_SUPABASE_URL = process.env.SUPABASE_URL || SUPABASE_KEYS.SUPABASE_URL || null;
const BUILT_SUPABASE_ANON_KEY = process.env.SUPABASE_ANON_KEY || SUPABASE_ANON_KEY;
if (!SUPABASE_ANON_KEY) {
  console.warn('[SUPABASE] data/supabase/keys.env missing — anon key left as built');
}

// What deploy writes into the login pages' config.js as `world`.
const LOGIN_WORLD = process.env.LOGIN_WORLD || '/api';

// The router's 301s for the account pages' former website paths.
const MOVED = {
  '/login': '/login/',
  '/subscribe': '/login/signup/',
  '/password-reset': '/login/password-reset/',
  '/email-confirmation': '/login/email-confirmation/',
};

const PAVER_SOCKET = process.env.PAVER_SOCKET || '/tmp/paver-server.sock';
const DEPARTER_SOCKET = '/tmp/departer-server.sock';
const DEPARTER_BUILDS = path.join(__dirname, 'data/departer-builds');

// S3 buckets the apps address directly; served from the Storage bucket of the
// same name, which is filled from S3 on first request.
const MIRRORS = [
  { origin: 'https://wri-public-data.s3.amazonaws.com', bucket: 'wri-public-data' },
  { origin: 'https://energyaccess-storage.s3.amazonaws.com', bucket: 'energyaccess-storage' },
  { origin: 'https://geotiff-test.s3.amazonaws.com', bucket: 'geotiff-test' },
].map(m => ({ ...m, publicPrefix: `/storage/v1/object/public/${m.bucket}/` }));

// Keys are paths: encode the segments, not the slashes.
const encodeKey = key => key.split('/').map(encodeURIComponent).join('/');
const storagePath = (bucket, key) => `/object/${bucket}/${encodeKey(key)}`;
const READTHROUGH_TMP = fs.mkdtempSync(path.join(require('os').tmpdir(), 'eae-readthrough-'));

// In-flight imports by bucket/key; concurrent requests share one.
const readThrough = new Map();

const reloadClients = new Set();

const supabaseProxy = createProxyServer({});
const paverProxy = createProxyServer({ target: { socketPath: PAVER_SOCKET } });
const departerProxy = createProxyServer({ target: { socketPath: DEPARTER_SOCKET } });

// Sockets are checked per request so worktrees can come and go.
const worktreeProxy = createProxyServer({});

function worktreeSocketFor(hostHeader) {
  if (DEV_SOCKET) return null; // worktree instances don't route to other worktrees
  const host = (hostHeader || '').split(':')[0];
  const m = host.match(/^([A-Za-z0-9_-]+)\.eae\.localhost$/);
  if (!m) return null;
  const sock = `/tmp/eae-dev-${m[1]}.sock`;
  return fs.existsSync(sock) ? sock : { missing: m[1] };
}

// `<name>.localhost` (no `.eae.`) would otherwise be served by the main checkout.
function unqualifiedWorktreeHost(hostHeader) {
  if (DEV_SOCKET) return null;
  const host = (hostHeader || '').split(':')[0];
  if (host === 'eae.localhost') return null;
  const m = host.match(/^([A-Za-z0-9_-]+)\.localhost$/);
  return m ? m[1] : null;
}

for (const p of [supabaseProxy, paverProxy, departerProxy, worktreeProxy]) {
  p.on('error', (err, req, res) => {
    console.error(`[PROXY] ${err.code || err.message}`);
    if (res && res.writeHead && !res.headersSent) {
      res.writeHead(502, { 'Content-Type': 'text/plain' });
      res.end('Bad Gateway: upstream service not reachable');
    }
  });
}

// GoTrue answers CORS preflights itself; Storage and PostgREST do not.
const CORS_ALLOW_HEADERS = 'accept, accept-profile, apikey, authorization, cache-control, content-profile, content-type, prefer, range, x-client-info, x-upsert';
const CORS_EXPOSE_HEADERS = 'content-length, content-range, content-type, etag, last-modified, location, range, x-upsert';

function corsPreflight(req, res) {
  res.writeHead(204, {
    'Access-Control-Allow-Origin': req.headers.origin || '*',
    'Access-Control-Allow-Methods': 'GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS',
    'Access-Control-Allow-Headers': req.headers['access-control-request-headers'] || CORS_ALLOW_HEADERS,
    'Access-Control-Expose-Headers': CORS_EXPOSE_HEADERS,
    'Access-Control-Max-Age': '600',
    'Vary': 'Origin',
  });
  res.end();
}

function addCorsHeaders(req, proxyRes) {
  if (!req.headers.origin) return;
  proxyRes.headers['access-control-allow-origin'] = req.headers.origin;
  proxyRes.headers['access-control-expose-headers'] = CORS_EXPOSE_HEADERS;
  const vary = proxyRes.headers['vary'];
  proxyRes.headers['vary'] = vary ? `${vary}, Origin` : 'Origin';
}

supabaseProxy.on('proxyRes', (proxyRes, req) => addCorsHeaders(req, proxyRes));

function supabaseRoute(url) {
  for (const [prefix, target] of SUPABASE_ROUTES) {
    if (url === prefix || url.startsWith(prefix + '/')) return { prefix, target };
  }
  return null;
}

function mirrorKeyFor(url) {
  for (const mirror of MIRRORS) {
    if (!url.startsWith(mirror.publicPrefix)) continue;
    try {
      return { "bucket": mirror.bucket, "key": decodeURIComponent(url.slice(mirror.publicPrefix.length)) };
    } catch (_) {
      return null;
    }
  }
  return null;
}

// A one-byte GET also catches imported metadata whose local file is absent;
// HEAD checks only the database row. Missing public objects answer 400/500.
function storageObjectExists(bucket, key) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      host: '127.0.0.1', port: 54332, method: 'GET',
      path: storagePath('public/' + bucket, key),
      headers: { 'range': 'bytes=0-0' },
    }, r => {
      r.resume();
      resolve(r.statusCode === 200 || r.statusCode === 206);
    });
    req.on('error', reject);
    req.end();
  });
}

function storeObject(bucket, key, file, contentType, size) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      host: '127.0.0.1', port: 54332, method: 'POST',
      path: storagePath(bucket, key),
      headers: {
        'authorization': `Bearer ${SUPABASE_SERVICE_ROLE_KEY}`,
        'content-type': contentType,
        'content-length': size,
        'x-upsert': 'true',
      },
    }, r => {
      let body = '';
      r.on('data', c => { body += c; });
      r.on('end', () => {
        if (r.statusCode >= 200 && r.statusCode < 300) resolve();
        else reject(new Error(`Storage answered ${r.statusCode}: ${body.slice(0, 200)}`));
      });
    });

    req.on('error', reject);
    fs.createReadStream(file).pipe(req);
  });
}

// Only a complete body is stored; a truncated download never becomes an object.
function fetchAndStore(bucket, key) {
  const tmpFile = path.join(READTHROUGH_TMP, crypto.randomBytes(8).toString('hex'));
  const mirror = MIRRORS.find(m => m.bucket === bucket);
  const s3Url = `${mirror.origin}/${encodeKey(key)}`;

  return new Promise((resolve, reject) => {
    const unlink = () => fs.unlink(tmpFile, () => {});
    const fail = err => { unlink(); reject(err); };

    https.get(s3Url, s3Res => {
      if (s3Res.statusCode !== 200) {
        s3Res.resume();
        fail(new Error(`S3 answered ${s3Res.statusCode} for ${key}`));
        return;
      }

      const contentType = s3Res.headers['content-type'] || 'application/octet-stream';
      const expected = Number(s3Res.headers['content-length']);
      const writeStream = fs.createWriteStream(tmpFile);

      let bytes = 0;
      s3Res.on('data', c => { bytes += c.length; });
      s3Res.pipe(writeStream);

      const discard = err => {
        s3Res.destroy();
        writeStream.destroy();
        fail(err);
      };

      writeStream.on('error', discard);
      s3Res.on('error', discard);
      s3Res.on('aborted', () => discard(new Error(`S3 response aborted for ${key}`)));
      s3Res.on('close', () => {
        if (Number.isFinite(expected) && bytes !== expected)
          discard(new Error(`short body for ${key}: ${bytes} of ${expected}`));
      });

      writeStream.on('finish', () => {
        if (Number.isFinite(expected) && bytes !== expected) {
          discard(new Error(`short body for ${key}: ${bytes} of ${expected}`));
          return;
        }

        storeObject(bucket, key, tmpFile, contentType, bytes)
          .then(() => {
            unlink();
            console.log(`[READ-THROUGH] ${bucket}/${key} (${bytes} bytes, ${contentType})`);
            resolve();
          }, fail);
      });
    }).on('error', fail);
  });
}

function importObject(bucket, key) {
  const id = `${bucket}/${key}`;
  const running = readThrough.get(id);
  if (running) return running;

  const p = fetchAndStore(bucket, key).finally(() => readThrough.delete(id));
  readThrough.set(id, p);
  return p;
}

async function serveMirroredObject(bucket, key, req, res, fullUrl) {
  try {
    if (!await storageObjectExists(bucket, key)) await importObject(bucket, key);
  } catch (err) {
    // Storage's own answer is still the one to return.
    console.warn(`[READ-THROUGH] ${bucket}/${key}: ${err.message}`);
  }

  req.url = fullUrl.slice('/storage/v1'.length);
  supabaseProxy.web(req, res, { target: STORAGE_TARGET });
}

let buildInProgress = false;
let pendingBuild = false;

// No `lint`: its `eslint --fix` rewrites watched files and would loop.
const BUILD_TARGETS = {
  tool: 'reconfig build',
  admin: 'build',
};

// One git operation touches many files; build once per burst.
const BUILD_DEBOUNCE_MS = 500;
const debounceTimers = {};
let loggedMidMergeSkip = false;

function scheduleBuild(project) {
  clearTimeout(debounceTimers[project]);
  debounceTimers[project] = setTimeout(() => runBuild(project), BUILD_DEBOUNCE_MS);
}

// Conflicted sources cannot build; wait until the merge or rebase is done.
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
    // Resolving may not touch any file again, so poll for it.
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

    console.log(`[RELOAD] Notifying ${reloadClients.size} connected clients`);
    reloadClients.forEach(client => {
      try {
        client.write(`data: ${JSON.stringify({ action: 'reload' })}\n\n`);
      } catch (e) {
        reloadClients.delete(client);
      }
    });

    if (pendingBuild) {
      const project = pendingBuild;
      pendingBuild = false;
      runBuild(project);
    }
  });
}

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

// Object URLs in data name S3 or the shared host; fetch them through this one.
const OBJECT_FETCH_SCRIPT = `
<script>
(function() {
  const mirrors = ${JSON.stringify([
    ...MIRRORS.map(m => [m.origin + '/', m.publicPrefix]),
    [SHARED_ORIGIN + '/storage/v1/', '/storage/v1/'],
  ])};
  const originalFetch = window.fetch;
  window.fetch = function(url, options) {
    if (typeof url === 'string') {
      for (const [origin, prefix] of mirrors) {
        if (url.startsWith(origin)) {
          url = prefix + url.slice(origin.length);
          break;
        }
      }
    }
    return originalFetch.call(this, url, options);
  };
  console.log('[objects] fetch interceptor installed');
})();
</script>
`;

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

  // Relative asset paths need the trailing slash.
  if (stat.isDirectory()) {
    if (url && !url.endsWith('/')) {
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

  if (ext === '.html' || ext === '.js' || ext === '.json') {
    const origin = `http://${host}`;
    const swaps = [
      [PROD_SUPABASE_URL, origin],
      [PROD_SUPABASE_ANON_KEY, SUPABASE_ANON_KEY],
      [BUILT_SUPABASE_URL, origin],
      [BUILT_SUPABASE_ANON_KEY, SUPABASE_ANON_KEY],
      [SHARED_ORIGIN + '/api', origin + '/api'],
      [SHARED_ORIGIN + '/storage/v1/', origin + '/storage/v1/'],
    ];
    if (url.startsWith('/tool/'))
      swaps.push(['https://world.energyaccessexplorer.org', origin + '/api']);
    let text = content.toString();
    let changed = false;
    for (const [from, to] of swaps) {
      if (!from || !to || from === to || !text.includes(from)) continue;
      text = text.replaceAll(from, to);
      changed = true;
    }
    if (changed) content = Buffer.from(text);
  }

  // After the swaps: the fetch script must keep naming the shared origin.
  if (ext === '.html') {
    let html = content.toString();
    if (html.includes('</head>')) {
      html = html.replace('</head>', `${OBJECT_FETCH_SCRIPT}${RELOAD_SCRIPT}</head>`);
      content = Buffer.from(html);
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

// Routes follow the production nginx config.
const server = http.createServer((req, res) => {
  const fullUrl = req.url;
  const url = fullUrl.split('?')[0];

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

  const mirrorKey = mirrorKeyFor(url);
  if (mirrorKey && (req.method === 'GET' || req.method === 'HEAD')) {
    serveMirroredObject(mirrorKey.bucket, mirrorKey.key, req, res, fullUrl);
    return;
  }

  const sup = supabaseRoute(url);
  if (sup) {
    if (req.method === 'OPTIONS') { corsPreflight(req, res); return; }
    req.url = fullUrl.slice(sup.prefix.length) || '/';
    supabaseProxy.web(req, res, { target: sup.target });
    return;
  }

  if (url === '/__live_reload__') {
    res.writeHead(200, {
      'Content-Type': 'text/event-stream',
      'Cache-Control': 'no-cache',
      'Connection': 'keep-alive',
      'Access-Control-Allow-Origin': '*'
    });

    reloadClients.add(res);
    req.on('close', () => reloadClients.delete(res));

    res.write('data: {"action":"connected"}\n\n');
    return;
  }

  // Before the /departer proxy.
  if (url.startsWith('/departer/builds')) {
    const buildPath = url.replace(/^\/departer\/builds\/?/, '');
    serveStatic(path.join(DEPARTER_BUILDS, buildPath), res, url, fullUrl, req.headers.host);
    return;
  }

  if (url.startsWith('/departer/') || url === '/departer') {
    req.url = fullUrl.replace('/departer', '') || '/';
    departerProxy.web(req, res);
    return;
  }

  if (url.startsWith('/paver/') || url === '/paver') {
    req.url = fullUrl.replace('/paver', '') || '/';
    paverProxy.web(req, res);
    return;
  }

  const moved = MOVED[url.replace(/\/$/, '')];
  if (moved && url !== moved) {
    const queryString = fullUrl.includes('?') ? fullUrl.substring(fullUrl.indexOf('?')) : '';
    res.writeHead(301, { 'Location': moved + queryString });
    res.end();
    return;
  }

  if (url === '/login/config.js') {
    const config = { url: `http://${req.headers.host || 'eae.localhost'}`, key: SUPABASE_ANON_KEY, world: LOGIN_WORLD };
    res.writeHead(200, { 'Content-Type': 'application/javascript', 'Cache-Control': 'no-cache' });
    res.end(`window.SUPABASE = ${JSON.stringify(config)};\nwindow.BASE = "/login";\n`);
    return;
  }

  if (url.startsWith('/login/')) {
    const filePath = safeJoin(path.join(__dirname, 'login'), url.replace(/^\/login\//, ''));
    if (!filePath) { res.writeHead(404); res.end('Not Found'); return; }
    serveStatic(filePath, res, url, fullUrl, req.headers.host);
    return;
  }

  if (url.startsWith('/common/') || url === '/common') {
    const urlPath = url.replace(/^\/common\/?/, '');
    const filePath = safeJoin(path.join(__dirname, 'common'), urlPath);
    if (!filePath) { res.writeHead(404); res.end('Not Found'); return; }
    serveStatic(filePath, res, url, fullUrl, req.headers.host);
    return;
  }

  if (url.startsWith('/tool/') || url === '/tool') {
    const urlPath = url.replace(/^\/tool\/?/, '');
    const filePath = safeJoin(path.join(__dirname, 'tool/dist'), urlPath);
    if (!filePath) { res.writeHead(404); res.end('Not Found'); return; }
    serveStatic(filePath, res, url, fullUrl, req.headers.host);
    return;
  }

  if (url.startsWith('/admin/') || url === '/admin') {
    const urlPath = url.replace(/^\/admin\/?/, '');
    const filePath = safeJoin(path.join(__dirname, 'admin/dist'), urlPath);
    if (!filePath) { res.writeHead(404); res.end('Not Found'); return; }
    serveStatic(filePath, res, url, fullUrl, req.headers.host);
    return;
  }

  const filePath = safeJoin(path.join(__dirname, 'website/dist'), url === '/' ? '/index.html' : url);
  if (!filePath) { res.writeHead(404); res.end('Not Found'); return; }
  serveStatic(filePath, res, url, fullUrl, req.headers.host);
});

// Paver's progress websocket (/paver/socket).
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
  console.log('  /common/ -> common/ (working copy)');
  console.log('  /login/ -> login/ (working copy, config.js generated)');
  console.log('  /tool/ -> tool/dist/');
  console.log('  /admin/ -> admin/dist/');
  console.log('  /api/, /rest/v1/ -> PostgREST :54333 (eae_supabase)');
  console.log('  /auth/v1/ -> Auth :54331');
  console.log('  /storage/v1/ -> Storage :54332');
  console.log('  /paver/ -> Paver (unix socket, +ws /paver/socket)');
  console.log('  /departer/ -> Departer (unix socket)');
  console.log('  /departer/builds/ -> data/departer-builds/ (offline zips + logs)');
  console.log('  /__live_reload__ -> SSE endpoint');
  console.log('');
  for (const m of MIRRORS)
    console.log(`Storage mirror: ${m.bucket} <- ${m.origin}`);

  console.log('Watching for changes:');
  console.log('  tool/src/, tool/stylesheets/, tool/views/, admin/src/');
});
