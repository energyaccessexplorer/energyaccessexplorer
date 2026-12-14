// A tiny local server standing in for Supabase REST, Storage, the world
// countries API and the admin Worker's static assets, so the browser export
// can be tested end to end without a hosted project.
//
// usage: node fixture-server.mjs --dist admin/dist --fixture <dir> --kit <dir> --tag test --port 8787
//
// <dir> holds api/{geography.json,all.json,collection.json} and
// export/data/files/* from a real local export.

import http from "node:http";
import fs from "node:fs";
import path from "node:path";

const args = process.argv.slice(2);
const opt = (name, fallback) => {
	const i = args.indexOf(`--${name}`);
	return i >= 0 ? args[i + 1] : fallback;
};

const DIST = path.resolve(opt("dist", "admin/dist"));
const FIXTURE = path.resolve(opt("fixture", "cache/tmp/client-export/fixture"));
const KIT = path.resolve(opt("kit", "cache/tmp/client-export/kit-build"));
const TAG = opt("tag", "test");
const PORT = Number(opt("port", 8787));
const SINK = path.resolve(opt("sink", "cache/tmp/client-export"));

const geography = JSON.parse(fs.readFileSync(path.join(FIXTURE, "api/geography.json")));
const all = JSON.parse(fs.readFileSync(path.join(FIXTURE, "api/all.json")));
const collection = JSON.parse(fs.readFileSync(path.join(FIXTURE, "api/collection.json")));
const FILES = path.join(FIXTURE, "export/data/files");

const MIME = {
	".html": "text/html; charset=utf-8",
	".js":   "application/javascript",
	".mjs":  "application/javascript",
	".css":  "text/css",
	".json": "application/json",
	".svg":  "image/svg+xml",
	".png":  "image/png",
	".jpg":  "image/jpeg",
	".woff": "font/woff",
	".woff2": "font/woff2",
	".geojson": "application/geo+json",
	".tif":  "image/tiff",
	".csv":  "text/csv",
	".zip":  "application/zip",
};

function send(res, status, body, headers = {}) {
	res.writeHead(status, {
		"Access-Control-Allow-Origin": "*",
		"Access-Control-Allow-Headers": "authorization,apikey,accept,content-type,range",
		"Access-Control-Allow-Methods": "GET,HEAD,OPTIONS",
		...headers,
	});
	res.end(body);
}

function json(res, body, status = 200) {
	const text = JSON.stringify(body);
	send(res, status, text, {
		"Content-Type": "application/json",
		"Content-Length": Buffer.byteLength(text),
	});
}

function serve_file(res, file, method) {
	if (!fs.existsSync(file)) return send(res, 404, "not found");
	const stat = fs.statSync(file);
	if (!stat.isFile()) return send(res, 404, "not found");
	const headers = {
		"Content-Type": MIME[path.extname(file)] || "application/octet-stream",
		"Content-Length": stat.size,
		"Cache-Control": "no-cache",
	};
	if (method === "HEAD") return send(res, 200, "", headers);
	res.writeHead(200, {
		...headers,
		"Access-Control-Allow-Origin": "*",
	});
	fs.createReadStream(file).pipe(res);
}

const server = http.createServer((req, res) => {
	if (req.method === "OPTIONS") return send(res, 204, "");

	const url = new URL(req.url, `http://localhost:${PORT}`);
	const p = url.pathname;

	if (p === "/__ping") return send(res, 200, "ok");

	if (p === "/__sink/start" && req.method === "POST") {
		const name = path.basename(url.searchParams.get("name") || "saved.zip");
		fs.writeFileSync(path.join(SINK, name), "");
		return send(res, 200, "ok");
	}

	if (p === "/__sink/append" && req.method === "POST") {
		const name = path.basename(url.searchParams.get("name") || "saved.zip");
		const chunks = [];
		req.on("data", c => chunks.push(c));
		req.on("end", () => {
			const buf = Buffer.concat(chunks);
			fs.appendFileSync(path.join(SINK, name), buf);
			send(res, 200, String(buf.length), { "Content-Type": "text/plain" });
		});
		return;
	}

	if (p === "/__sink" && req.method === "PUT") {
		const name = path.basename(url.searchParams.get("name") || "saved.zip");
		const dest = path.join(SINK, name);
		let bytes = 0;
		req.on("data", (c) => { bytes += c.length; });
		const out = fs.createWriteStream(dest);
		req.pipe(out);
		out.on("finish", () => send(res, 200, JSON.stringify({ name, bytes }), { "Content-Type": "application/json" }));
		out.on("error", () => send(res, 500, "write failed"));
		return;
	}

	if (p.startsWith(`/admin/kit/${TAG}/`)) {
		const rel = decodeURIComponent(p.slice(`/admin/kit/${TAG}/`.length));
		const file = path.join(KIT, rel);
		if (!file.startsWith(KIT)) return send(res, 403, "no");
		return serve_file(res, file, req.method);
	}

	if (p.startsWith("/admin/")) {
		let rel = decodeURIComponent(p.slice("/admin/".length));
		if (rel === "" || rel.endsWith("/")) rel += "index.html";
		const file = path.join(DIST, rel);
		if (!file.startsWith(DIST)) return send(res, 403, "no");
		if (p.endsWith("/sw.js") || rel === "sw.js") {
			const sw = fs.existsSync(file) ? file : path.join(DIST, "sw.js");
			if (fs.existsSync(sw)) {
				res.setHeader("Service-Worker-Allowed", "/admin/");
				return serve_file(res, sw, req.method);
			}
		}
		if (!fs.existsSync(file) && p === "/admin/") {
			return serve_file(res, path.join(DIST, "index.html"), req.method);
		}
		return serve_file(res, file, req.method);
	}

	if (p === "/api/users") {
		return json(res, {
			"id":     "00000000-0000-0000-0000-000000000001",
			"email":  "tester@localhost",
			"role":   "root",
			"circles": [],
			"envs":   [],
		});
	}

	if (p === "/api/geographies") {
		const id = url.searchParams.get("id");
		if (id === `eq.${geography.id}` && url.searchParams.get("select") === "*") {
			return json(res, geography);
		}
		if (url.searchParams.get("adm") === "eq.0" && url.searchParams.get("id")?.startsWith("in.(")) {
			return json(res, all);
		}
		if (url.searchParams.get("parent_id")) return json(res, []);
		return json(res, [{
			"id":                 geography.id,
			"name":               geography.name,
			"adm":                0,
			"deployment":         ["public"],
			"flagged":            false,
			"configuration":      geography.configuration,
			"has_subgeographies": false,
			"circles":            [],
		}]);
	}

	if (p === "/api/datasets") {
		const gid = url.searchParams.get("geography_id");
		const id = url.searchParams.get("id");
		if (gid === `eq.${geography.id}` && url.searchParams.get("select") === "id") {
			return json(res, collection
				.filter(d => ["boundaries", "outline"].includes(d.category?.name))
				.map(d => ({ "id": d.id })));
		}
		if (gid === `eq.${geography.id}`) return json(res, collection);
		if (id?.startsWith("eq.")) {
			const want = id.slice(3);
			const found = collection.find(d => d.id === want);
			return found ? json(res, found) : json(res, { "message": "not found" }, 404);
		}
		return json(res, []);
	}

	if (p.startsWith("/storage/v1/object/public/paver-outputs/EnergyAccess/")) {
		const rel = p.slice("/storage/v1/object/public/paver-outputs/EnergyAccess/".length);
		const base = path.basename(rel);
		return serve_file(res, path.join(FILES, base), req.method);
	}

	if (p === "/world/countries") {
		const name = (url.searchParams.get("name") || "eq.Kenya").replace(/^eq\./, "");
		const flag = path.join(FILES, `${name}-flag.svg`);
		if (!fs.existsSync(flag)) return json(res, { "message": "not found" }, 404);
		const hex = "\\x" + fs.readFileSync(flag).toString("hex");
		return json(res, { "flag": hex });
	}

	return send(res, 404, "not found");
});

server.listen(PORT, "127.0.0.1", () => {
	console.log(`fixture server on http://localhost:${PORT}`);
});
