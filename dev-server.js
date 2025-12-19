#!/usr/bin/env node

const http = require('http');
const fs = require('fs');
const path = require('path');
const { createProxyServer } = require('http-proxy');
const { exec } = require('child_process');
const chokidar = require('chokidar');

const PORT = 80;
const PGREST_SOCKET = '/tmp/eae-pgrest.sock';

// WebSocket clients for live reload (using Server-Sent Events)
const clients = new Set();

// Create proxy for PostgREST
const proxy = createProxyServer({
  target: { socketPath: PGREST_SOCKET }
});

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

function serveStatic(filePath, res) {
  if (!fs.existsSync(filePath)) {
    res.writeHead(404, { 'Content-Type': 'text/plain' });
    res.end('Not Found');
    return;
  }

  const stat = fs.statSync(filePath);

  // If directory, try index.html
  if (stat.isDirectory()) {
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
    '.eot': 'application/vnd.ms-fontobject'
  };

  const contentType = contentTypes[ext] || 'application/octet-stream';
  let content = fs.readFileSync(filePath);

  // Inject live reload script into HTML files
  if (ext === '.html') {
    let html = content.toString();
    if (html.includes('</head>')) {
      html = html.replace('</head>', `${RELOAD_SCRIPT}</head>`);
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

  // Proxy /api/ requests to PostgREST
  if (url.startsWith('/api/')) {
    req.url = fullUrl.replace('/api', '');
    proxy.web(req, res);
    return;
  }

  // Serve /tool/ from tool/dist (nginx: alias /path/to/tool/dist/)
  if (url.startsWith('/tool/')) {
    const urlPath = url.replace('/tool/', '');
    const filePath = path.join(__dirname, 'tool/dist', urlPath);
    serveStatic(filePath, res);
    return;
  }

  // Serve /admin/ from admin/dist (nginx: alias /path/to/admin/dist/)
  if (url.startsWith('/admin/')) {
    const urlPath = url.replace('/admin/', '');
    const filePath = path.join(__dirname, 'admin/dist', urlPath);
    serveStatic(filePath, res);
    return;
  }

  // Serve / from website/dist (nginx: alias /path/to/website/dist/)
  const filePath = path.join(__dirname, 'website/dist', url === '/' ? '/index.html' : url);
  serveStatic(filePath, res);
});

server.listen(PORT, () => {
  console.log(`Development server running on http://localhost:${PORT}`);
  console.log('Routes:');
  console.log('  / -> website/dist/');
  console.log('  /tool/ -> tool/dist/');
  console.log('  /admin/ -> admin/dist/');
  console.log('  /api/ -> PostgREST (unix socket)');
  console.log('  /__live_reload__ -> SSE endpoint');
  console.log('');
  console.log('Watching for changes:');
  console.log('  tool/dist/**/*.{css,js}');
});
