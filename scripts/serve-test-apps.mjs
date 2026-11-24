// Serves the built apps locally, laid out as production serves them:
//   /        website/dist
//   /tool/   tool/dist
//   /admin/  admin/dist
// Directory URLs get index.html; extensionless tool/admin paths fall back to
// the app's index.html (SPA). For testing the staging Supabase integration in
// a browser without depending on where the static files are hosted.
//
//   node scripts/serve-test-apps.mjs [port]

import { createServer } from 'node:http';
import { readFileSync, existsSync, statSync } from 'node:fs';
import { join, resolve, extname } from 'node:path';

const ROOT = process.cwd();
const PORT = Number(process.argv[2] || 8099);
const TYPES = {
	'.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css',
	'.json': 'application/json', '.svg': 'image/svg+xml', '.png': 'image/png',
	'.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.gif': 'image/gif',
	'.ico': 'image/x-icon', '.woff': 'font/woff', '.woff2': 'font/woff2',
	'.ttf': 'font/ttf', '.txt': 'text/plain', '.tsv': 'text/tab-separated-values',
	'.map': 'application/json', '.geojson': 'application/json', '.tif': 'image/tiff',
	'.xml': 'application/xml', '.pdf': 'application/pdf', '.webmanifest': 'application/manifest+json',
};

function fileFor(url) {
	const [rawPath, query] = url.split(/\?(.*)/s);
	const path = decodeURIComponent(rawPath);
	let base = 'website/dist', rest = path;
	if (path.startsWith('/tool/')) { base = 'tool/dist'; rest = path.slice(5); }
	else if (path.startsWith('/admin/')) { base = 'admin/dist'; rest = path.slice(6); }

	let file = join(ROOT, base, rest);
	if (!file.startsWith(join(ROOT, base))) return null; // traversal
	if (existsSync(file) && statSync(file).isDirectory()) {
		// Relative asset URLs only resolve right on a trailing-slash URL.
		if (!rest.endsWith('/')) return { redirect: rawPath + '/' + (query === undefined ? '' : '?' + query) };
		file = join(file, 'index.html');
	}
	if (existsSync(file) && statSync(file).isFile()) return file;

	if (!extname(rest) && base !== 'website/dist') return join(ROOT, base, 'index.html');
	if (!extname(rest)) return join(ROOT, base, rest, 'index.html');
	return null;
}

createServer((req, res) => {
	if (req.url === '/admin' || req.url === '/tool') {
		res.writeHead(302, { Location: req.url + '/' });
		res.end();
		return;
	}
	const file = fileFor(req.url);
	if (file?.redirect) {
		res.writeHead(302, { Location: file.redirect });
		res.end();
		return;
	}
	if (!file || !existsSync(file)) { res.writeHead(404); res.end('Not found: ' + req.url); return; }
	res.writeHead(200, { 'Content-Type': TYPES[extname(file)] || 'application/octet-stream', 'Cache-Control': 'no-cache' });
	res.end(readFileSync(file));
}).listen(PORT, '127.0.0.1', () => console.log(`http://127.0.0.1:${PORT}/ (website), /tool/, /admin/`));
