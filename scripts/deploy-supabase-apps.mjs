// Uploads built apps to a Supabase Storage bucket for site-router to serve.
//
//   SUPABASE_URL=… SUPABASE_SERVICE_ROLE_KEY=… \
//     node scripts/deploy-supabase-apps.mjs --bucket=staging --branch=staging \
//       website/dist tool/dist admin/dist
//
// Each app's dist/ lands at <branch>/<app>/ in the bucket, where <app> is the
// directory's basename (website/dist -> staging/website). Objects are replaced
// (x-upsert) and marked no-cache, so a redeploy is picked up immediately.

import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join, relative } from 'node:path';
import process from 'node:process';

const TYPES = {
	html: 'text/html', js: 'text/javascript', mjs: 'text/javascript', css: 'text/css',
	json: 'application/json', map: 'application/json', svg: 'image/svg+xml',
	png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif',
	ico: 'image/x-icon', woff: 'font/woff', woff2: 'font/woff2', ttf: 'font/ttf',
	txt: 'text/plain', tsv: 'text/tab-separated-values', xml: 'application/xml',
	webmanifest: 'application/manifest+json', pdf: 'application/pdf',
	geojson: 'application/json', tif: 'image/tiff', tiff: 'image/tiff',
};

const args = { bucket: 'staging', branch: 'staging', dirs: [] };
for (const arg of process.argv.slice(2)) {
	const [key, value] = arg.replace(/^--/, '').split('=');
	if (key === 'bucket' || key === 'branch') args[key] = value;
	else if (arg.startsWith('--')) { console.error(`unknown option ${arg}`); process.exit(2); }
	else args.dirs.push(arg);
}
if (!args.dirs.length) { console.error('usage: deploy-supabase-apps.mjs [--bucket=…] [--branch=…] <dir>…'); process.exit(2); }

const { SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY } = process.env;
if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY) {
	console.error('SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are required');
	process.exit(1);
}

function* files(dir) {
	for (const entry of readdirSync(dir)) {
		const path = join(dir, entry);
		if (statSync(path).isDirectory()) yield* files(path);
		else if (!entry.startsWith('.')) yield path;
	}
}

const jobs = [];
for (const dir of args.dirs) {
	const app = dir.replace(/\/+$/, '').split('/').filter(Boolean).at(-2);
	for (const path of files(dir)) jobs.push({ app, path, dir });
}
console.log(`${jobs.length} files to ${SUPABASE_URL}/storage/v1/object/${args.bucket}/${args.branch}/…`);

let done = 0, failed = 0;
async function upload({ app, path, dir }) {
	const key = `${args.branch}/${app}/${relative(dir, path)}`;
	const ext = path.split('.').at(-1).toLowerCase();
	const res = await fetch(`${SUPABASE_URL}/storage/v1/object/${args.bucket}/${key}`, {
		method: 'POST',
		headers: {
			apikey: SUPABASE_SERVICE_ROLE_KEY,
			Authorization: `Bearer ${SUPABASE_SERVICE_ROLE_KEY}`,
			'Content-Type': TYPES[ext] || 'application/octet-stream',
			'Cache-Control': 'no-cache',
			'x-upsert': 'true',
		},
		body: readFileSync(path),
	});
	if (!res.ok) {
		failed++;
		console.error(`FAIL ${key}: ${res.status} ${await res.text()}`);
	}
	if (++done % 25 === 0 || done === jobs.length) console.log(`  ${done}/${jobs.length}`);
}

await Promise.all(Array.from({ length: 8 }, async () => {
	for (const job of jobs) {
		if (job.taken) continue;
		job.taken = true;
		await upload(job);
	}
}));

console.log(failed ? `${failed} uploads failed` : `Deployed ${jobs.length} files.`);
process.exit(failed ? 1 : 0);
