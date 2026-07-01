#!/usr/bin/env node

const http = require('http');
const https = require('https');
const fs = require('fs');
const path = require('path');
const { createProxyServer } = require('http-proxy');
const { exec } = require('child_process');
const chokidar = require('chokidar');
const crypto = require('crypto');

const PORT = 80;
const PGREST_SOCKET = '/tmp/eae-pgrest.sock';
const PAVER_SOCKET = '/tmp/paver-server.sock';
const DEPARTER_SOCKET = '/tmp/departer-server.sock';
const DEPARTER_BUILDS = path.join(__dirname, 'data/departer-builds');
const CACHE_DIR = path.join(__dirname, 'cache/s3-proxy');

// WebSocket clients for live reload (using Server-Sent Events)
const clients = new Set();

// Create proxy for PostgREST
const proxy = createProxyServer({
  target: { socketPath: PGREST_SOCKET }
});

// Proxies for the paver and departer unix-socket services (mirrors prod nginx)
const paverProxy = createProxyServer({ target: { socketPath: PAVER_SOCKET } });
const departerProxy = createProxyServer({ target: { socketPath: DEPARTER_SOCKET } });

// Don't let a service hiccup take down the dev server
for (const p of [proxy, paverProxy, departerProxy]) {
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

  // Check if file exists in cache
  if (fs.existsSync(cacheFile) && fs.existsSync(metaFile)) {
    console.log(`[CACHE HIT] ${s3Url}`);
    const meta = JSON.parse(fs.readFileSync(metaFile, 'utf8'));

    res.writeHead(200, {
      'Content-Type': meta.contentType || 'application/octet-stream',
      'Content-Length': meta.contentLength,
      'Cache-Control': 'public, max-age=31536000',
      'X-Cache': 'HIT'
    });

    const readStream = fs.createReadStream(cacheFile);
    readStream.pipe(res);
    return;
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
    const contentLength = s3Res.headers['content-length'];

    // Save metadata
    fs.writeFileSync(metaFile, JSON.stringify({
      url: s3Url,
      contentType,
      contentLength,
      cachedAt: new Date().toISOString()
    }));

    // Stream to both cache file and response
    const writeStream = fs.createWriteStream(cacheFile);

    res.writeHead(200, {
      'Content-Type': contentType,
      'Content-Length': contentLength,
      'Cache-Control': 'public, max-age=31536000',
      'X-Cache': 'MISS'
    });

    s3Res.pipe(writeStream);
    s3Res.pipe(res);

    writeStream.on('finish', () => {
      console.log(`[CACHE] Saved ${s3Url} to cache`);
    });

    writeStream.on('error', (err) => {
      console.error(`[CACHE ERROR] Failed to cache ${s3Url}:`, err.message);
      fs.unlinkSync(cacheFile).catch(() => {});
      fs.unlinkSync(metaFile).catch(() => {});
    });
  }).on('error', (err) => {
    console.error(`[S3 FETCH ERROR] ${s3Url}:`, err.message);
    res.writeHead(502, { 'Content-Type': 'text/plain' });
    res.end('Bad Gateway: Failed to fetch from S3');
  });
}

// Watch source files and trigger rebuilds
console.log('[DEV-SERVER] Starting file watcher for source files...');
console.log('[DEV-SERVER] Watching: tool/src/, tool/stylesheets/, tool/views/');
console.log('[DEV-SERVER] Watching: admin/src/');

let buildInProgress = false;
let pendingBuild = false;

function runBuild(project) {
  if (buildInProgress) {
    pendingBuild = project;
    return;
  }

  buildInProgress = true;
  console.log(`[BUILD] Running bmake for ${project}...`);

  exec(`cd ${path.join(__dirname, project)} && bmake`, (error, stdout, stderr) => {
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
  'tool/views'
], {
  persistent: true,
  ignoreInitial: true,
  usePolling: false,
  cwd: __dirname,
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
  runBuild('tool');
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
  ignored: ['**/config-extras.js'], // Ignore build-generated file to prevent infinite loop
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
  runBuild('admin');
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

function serveStatic(filePath, res, url, fullUrl) {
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

  // Add cache control for main.css and main.js
  const headers = { 'Content-Type': contentType };
  if (filePath.includes('main.css') || filePath.includes('main.js')) {
    headers['Cache-Control'] = 'no-cache';
    headers['Expires'] = '-1';
  }

  res.writeHead(200, headers);
  res.end(content);
}

const server = http.createServer((req, res) => {
  const fullUrl = req.url;
  // Strip query string for static file serving (but preserve for API)
  const url = fullUrl.split('?')[0];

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
    serveStatic(path.join(DEPARTER_BUILDS, buildPath), res, url, fullUrl);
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
    const filePath = path.join(__dirname, 'tool/dist', urlPath);
    serveStatic(filePath, res, url, fullUrl);
    return;
  }

  // Serve /admin/ from admin/dist (nginx: alias /path/to/admin/dist/)
  if (url.startsWith('/admin/') || url === '/admin') {
    const urlPath = url.replace(/^\/admin\/?/, '');
    const filePath = path.join(__dirname, 'admin/dist', urlPath);
    serveStatic(filePath, res, url, fullUrl);
    return;
  }

  // Serve / from website/dist (nginx: alias /path/to/website/dist/)
  const filePath = path.join(__dirname, 'website/dist', url === '/' ? '/index.html' : url);
  serveStatic(filePath, res, url, fullUrl);
});

// Proxy websocket upgrades for paver's progress socket (/paver/socket)
server.on('upgrade', (req, socket, head) => {
  if (req.url.startsWith('/paver/') || req.url === '/paver') {
    req.url = req.url.replace('/paver', '') || '/';
    paverProxy.ws(req, socket, head);
  } else {
    socket.destroy();
  }
});

server.listen(PORT, () => {
  console.log(`Development server running on http://localhost:${PORT}`);
  console.log('Routes:');
  console.log('  / -> website/dist/');
  console.log('  /tool/ -> tool/dist/');
  console.log('  /admin/ -> admin/dist/');
  console.log('  /api/ -> PostgREST (unix socket)');
  console.log('  /paver/ -> Paver (unix socket, +ws /paver/socket)');
  console.log('  /departer/ -> Departer (unix socket)');
  console.log('  /departer/builds/ -> data/departer-builds/ (offline zips + logs)');
  console.log('  /s3-proxy/ -> wri-public-data.s3.amazonaws.com (cached)');
  console.log('  /__live_reload__ -> SSE endpoint');
  console.log('');
  console.log(`S3 Cache directory: ${CACHE_DIR}`);
  console.log('');
  console.log('Watching for changes:');
  console.log('  tool/src/, tool/stylesheets/, tool/views/, admin/src/');
});
