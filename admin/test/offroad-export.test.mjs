import { test } from "node:test";
import assert from "node:assert/strict";

import {
	DATASET_SELECT,
	KIT_MAX_ATTEMPTS,
	auth_headers,
	binary_name,
	endpoint_basename,
	export_entries,
	flag_bytes,
	join_url,
	rest_url,
	rewrite_dataset,
	zip_path,
	zip_segment,
} from "../src/offroad-export.js";

async function read_entry(entry) {
	const input = await entry.input;
	if (typeof input === "string") return new TextEncoder().encode(input);
	if (input instanceof Uint8Array) return input;
	const reader = input.getReader();
	const chunks = [];
	let size = 0;
	for (;;) {
		const { value, done } = await reader.read();
		if (done) break;
		chunks.push(value);
		size += value.byteLength;
	}
	const out = new Uint8Array(size);
	let at = 0;
	for (const c of chunks) {
		out.set(c, at);
		at += c.byteLength;
	}
	return out;
}

const decoder = new TextDecoder();

test("urls join without doubled slashes", () => {
	assert.equal(join_url("https://x/api/", "/geographies"), "https://x/api/geographies");
	assert.equal(join_url("https://x/api", "geographies"), "https://x/api/geographies");
	assert.equal(join_url("/admin/kit/abc/", "/build/index.html"), "/admin/kit/abc/build/index.html");
});

test("rest_url encodes query values and keeps parameter order", () => {
	const url = rest_url("https://ref.supabase.co/rest/v1/", "datasets", {
		"select":       DATASET_SELECT,
		"geography_id": "eq.1234",
	});
	assert.equal(url,
		"https://ref.supabase.co/rest/v1/datasets?select=*%2Ctype%2Ccategory%3Acategories%28*%29&geography_id=eq.1234");
});

test("auth_headers carries the user token and publishable key", () => {
	assert.deepEqual(auth_headers({ "token": "abc", "apikey": "anon" }), {
		"Authorization": "Bearer abc",
		"apikey":        "anon",
	});
	assert.deepEqual(auth_headers({}), {});
});

test("endpoint_basename strips directories and query strings", () => {
	assert.equal(endpoint_basename("https://s3/x/KEN/boundaries/KEN%20A.geojson?x=1"), "KEN%20A.geojson");
	assert.equal(endpoint_basename("https://s3/x/uuid"), "uuid");
});

test("zip_segment rejects unsafe remote-derived names", () => {
	for (const bad of [
		"", ".", "..", "../x", "a/b", "/x", "a\\b", "a\u0000b", "a\nb", "a\u007fb", 42, null,
	]) {
		assert.throws(() => zip_segment(bad), /Unsafe zip/);
	}
	assert.equal(zip_segment("Costa Rica"), "Costa Rica");
	assert.equal(zip_segment("KEN%20A.geojson"), "KEN%20A.geojson");
});

test("zip_path accepts only relative normalized paths", () => {
	for (const bad of [
		"", "/abs", "C:/abs", "C:\\abs", "a\\b", "../x", "a/../b", "a/./b",
		"./a", "a//b", "a/", "a\u0000b", 42, null,
	]) {
		assert.throws(() => zip_path(bad), /Unsafe zip/);
	}
	assert.equal(zip_path("build/tool/a/main.js"), "build/tool/a/main.js");
	assert.equal(zip_path("build/index.html"), "build/index.html");
});

test("endpoint_basename rejects unsafe and malformed endpoints", () => {
	for (const bad of [
		"", "https://x/", "https://x/..", "https://x/.", "https://x/a\\b",
		"https://x/a\u0000b", "/etc/passwd", "C:\\x", "https://x/%2e%2e",
		"https://x/%2fetc", "https://x/%5c", "https://x/%00", "https://x/%zz",
	]) {
		assert.throws(() => endpoint_basename(bad), /Unsafe zip/);
	}
});

test("rewrite_dataset rewrites legacy S3 and CSV endpoints to local basenames", () => {
	const storage = "https://p.supabase.co/storage/v1/object/public/paver-outputs/EnergyAccess/";
	const outline = "https://wri-public-data.s3.amazonaws.com/EnergyAccess/paver-outputs/389b1cbe-8b15-4dae-a38b-1780a87c6382";
	const collection = [
		{
			"id":              "outline",
			"processed_files": [
				{ "func": "vectors", "endpoint": outline },
				{ "func": "raster", "endpoint": `${storage}ras-uuid` },
				{ "func": "csv", "endpoint": "null" },
			],
			"source_files": [
				{ "func": "csv", "endpoint": "https://wri-public-data.s3.amazonaws.com/EnergyAccess/paver-outputs/KEN/data.csv?x=1#y" },
				{ "func": "raster", "endpoint": "https://wri-public-data.s3.amazonaws.com/EnergyAccess/KEN/raw.tif" },
				{ "func": "vectors", "endpoint": "https://wri-public-data.s3.amazonaws.com/EnergyAccess/KEN/raw.geojson" },
			],
			"legacy":          `${storage}legacy/file`,
		},
		{
			"id":              "duplicate-basename",
			"processed_files": [
				{ "func": "vectors", "endpoint": "https://other.example/paver-outputs/389b1cbe-8b15-4dae-a38b-1780a87c6382" },
			],
			"source_files":    [],
		},
	];

	const out = rewrite_dataset(collection, storage);
	assert.equal(Array.isArray(out), true);
	assert.equal(out[0].processed_files[0].endpoint, "389b1cbe-8b15-4dae-a38b-1780a87c6382");
	assert.equal(out[0].processed_files[1].endpoint, "ras-uuid");
	assert.equal(out[0].processed_files[2].endpoint, "null");
	assert.equal(out[1].processed_files[0].endpoint, "389b1cbe-8b15-4dae-a38b-1780a87c6382");
	assert.equal(out[0].source_files[0].endpoint, "data.csv");
	assert.equal(out[0].source_files[1].endpoint,
		"https://wri-public-data.s3.amazonaws.com/EnergyAccess/KEN/raw.tif");
	assert.equal(out[0].source_files[2].endpoint,
		"https://wri-public-data.s3.amazonaws.com/EnergyAccess/KEN/raw.geojson");
	assert.equal(out[0].legacy, "legacy/file");

	assert.equal(collection[0].processed_files[0].endpoint, outline);
	assert.equal(collection[0].source_files[0].endpoint,
		"https://wri-public-data.s3.amazonaws.com/EnergyAccess/paver-outputs/KEN/data.csv?x=1#y");
});

test("rewrite_dataset handles Supabase endpoints and single division datasets", () => {
	const storage = "https://p.supabase.co/storage/v1/object/public/paver-outputs/EnergyAccess/";
	const division = {
		"id":              "div-outline",
		"processed_files": [
			{ "func": "vectors", "endpoint": `${storage}abc` },
			{ "func": "raster", "endpoint": "https://s3.example/EnergyAccess/paver-outputs/def" },
		],
		"source_files": [
			{ "func": "csv", "endpoint": `${storage}sub/rows.csv` },
			{ "func": "raster", "endpoint": `${storage}KEN/raw.tif` },
		],
	};

	const out = rewrite_dataset(division, storage);
	assert.equal(Array.isArray(out), false);
	assert.equal(out.processed_files[0].endpoint, "abc");
	assert.equal(out.processed_files[1].endpoint, "def");
	assert.equal(out.source_files[0].endpoint, "rows.csv");
	assert.equal(out.source_files[1].endpoint, `${storage}KEN/raw.tif`);
	assert.equal(division.processed_files[0].endpoint, `${storage}abc`);
});

test("rewrite_dataset rejects unsafe downloaded basenames", () => {
	for (const bad of [
		"https://x/", "https://x/..", "https://x/.", "https://x/a\\b",
		"https://x/a\u0000b", "/etc/passwd", "C:\\x", "https://x/%2e%2e",
		"https://x/%2fetc", "https://x/%5c", "https://x/%00", "https://x/%zz",
	]) {
		assert.throws(() => rewrite_dataset({
			"processed_files": [{ "func": "vectors", "endpoint": bad }],
		}, STORAGE), /Unsafe zip/);
		assert.throws(() => rewrite_dataset({
			"source_files": [{ "func": "csv", "endpoint": bad }],
		}, STORAGE), /Unsafe zip/);
		assert.throws(() => rewrite_dataset([{
			"processed_files": [{ "func": "raster", "endpoint": bad }],
		}], STORAGE), /Unsafe zip/);
	}

	const out = rewrite_dataset({
		"source_files": [{ "func": "raster", "endpoint": "https://x/%2e%2e" }],
	}, STORAGE);
	assert.equal(out.source_files[0].endpoint, "https://x/%2e%2e");
});

test("flag_bytes decodes PostgREST bytea hex", () => {
	const svg = "<svg></svg>";
	const hex = [...new TextEncoder().encode(svg)].map(b => b.toString(16).padStart(2, "0")).join("");
	const wrapped = `\\x${hex}`;
	assert.equal(decoder.decode(flag_bytes(wrapped)), svg);
	assert.equal(decoder.decode(flag_bytes(`"${hex}"`)), svg);
	assert.throws(() => flag_bytes("xyz"));
});

test("binary names follow the os", () => {
	assert.equal(binary_name("linux"), "runme");
	assert.equal(binary_name("darwin"), "runme");
	assert.equal(binary_name("windows"), "runme.exe");
});

const API = "https://ref.supabase.co/rest/v1";
const STORAGE = "https://ref.supabase.co/storage/v1/object/public/paver-outputs/EnergyAccess/";
const WORLD = "https://world.example";
const KIT = "https://site/admin/kit/tag123";

function fake_fetcher({
	root_children = [],
	root: root_overrides = {},
	processed_endpoints,
} = {}) {
	const calls = [];
	const json = (body, status = 200) => new Response(JSON.stringify(body), {
		"status":  status,
		"headers": { "content-type": "application/json" },
	});
	const bin = (text) => new Response(text, {
		"status":  200,
		"headers": { "content-length": String(new TextEncoder().encode(text).byteLength) },
	});

	const root = {
		"id":     "11111111-1111-1111-1111-111111111111",
		"name":   "Costa Rica",
		"adm":    0,
		"config": { "divisions": [{ "name": "Outline", "dataset_id": "div-outline" }] },
		...root_overrides,
	};
	const endpoints = processed_endpoints ??
		[`${STORAGE}vec-uuid`, `${STORAGE}ras-uuid`];
	const child = {
		"id":        "22222222-2222-2222-2222-222222222222",
		"name":      "Provincia",
		"adm":       1,
		"parent_id": root.id,
	};

	const collection = [
		{
			"id":       "ds-outline",
			"category": { "name": "outline" },
			"processed_files": endpoints.map((endpoint, i) => ({
				"func":     i === 0 ? "vectors" : "raster",
				endpoint,
			})),
			"source_files": [
				{ "func": "csv", "endpoint": "https://files.example/EnergyAccess/paver-outputs/KEN/data.csv" },
				{ "func": "raster", "endpoint": "null" },
				{ "func": "raster", "endpoint": "https://files.example/EnergyAccess/paver-outputs/KEN/raw.tif" },
			],
		},
		{
			"id":       "ds-dup",
			"category": { "name": "windspeed" },
			"processed_files": [
				{ "func": "raster", "endpoint": `${STORAGE}vec-uuid` },
			],
			"source_files": [],
		},
	];
	const division = collection[0];
	const child_collection = [{
		"id":              "ds-child",
		"category":        { "name": "windspeed" },
		"processed_files": [],
		"source_files":    [],
	}];

	const fetcher = async (url, init = {}) => {
		calls.push({ url, "headers": init.headers || {}, "signal": init.signal });
		const u = new URL(url);

		if (url === `${KIT}/runme-linux`) return bin("RUNME");
		if (url === `${KIT}/runme-windows.exe`) return bin("RUNMEEXE");
		if (url === `${KIT}/build/index.html`) return bin("<html>");
		if (url === `${KIT}/build/tool/a/main.js`) return bin("main");

		if (u.pathname.endsWith("/geographies")) {
			if (u.searchParams.get("id") === `eq.${root.id}` && u.searchParams.get("select") === "*")
				return json(root);
			if (u.searchParams.get("id") === `eq.${child.id}` && u.searchParams.get("select") === "*")
				return json(child);
			if (u.searchParams.get("id") === `in.(${root.id})`)
				return json([root]);
			if (u.searchParams.get("parent_id") === `eq.${root.id}`)
				return json(root_children);
			if (u.searchParams.get("parent_id") === `eq.${child.id}`)
				return json([]);
		}

		if (u.pathname.endsWith("/datasets")) {
			const gid = u.searchParams.get("geography_id");
			if (u.searchParams.get("select") === "id" && gid === `eq.${root.id}`)
				return json([{ "id": "div-outline" }]);
			if (u.searchParams.get("select") === "id" && gid === `eq.${child.id}`)
				return json([]);
			if (u.searchParams.get("id") === "eq.div-outline")
				return json(division);
			if (gid === `eq.${root.id}`)
				return json(collection);
			if (gid === `eq.${child.id}`)
				return json(child_collection);
		}

		if (url === STORAGE + "presets.csv") return bin("preset_index\n0\n");
		if (url.startsWith(STORAGE)) return bin("FILE:" + endpoint_basename(url));
		if (url === "https://files.example/EnergyAccess/paver-outputs/KEN/data.csv") return bin("csv-data");
		if (u.pathname === "/countries" && u.searchParams.get("select") === "flag")
			return json({ "flag": `\\x${[...new TextEncoder().encode("<svg/>")].map(b => b.toString(16).padStart(2, "0")).join("")}` });

		throw new Error(`unexpected request ${url}`);
	};

	return { fetcher, calls, root, child };
}

test("export_entries assembles the same requests and files as fetch.sh", async () => {
	const { fetcher, calls, root } = fake_fetcher();
	const progress = [];

	const entries = [];
	for await (const e of export_entries({
		"api":       API,
		"storage":   STORAGE,
		"world":     WORLD,
		"token":     "user-token",
		"apikey":    "anon-key",
		ids: [root.id],
		"depth":     0,
		"os":        "linux",
		"kit_base":  KIT,
		"manifest":  {
			"binaries": { "linux": "runme-linux", "windows": "runme-windows.exe", "darwin": "runme-darwin" },
			"files":    [{ "path": "build/index.html" }, { "path": "build/tool/a/main.js" }],
			"size":     12,
		},
		fetcher,
		"progress": p => progress.push(p),
	})) {
		entries.push({ "name": e.name, "bytes": await read_entry(e), "size": e.size });
	}

	const names = entries.map(e => e.name);
	assert.deepEqual(names, [
		"runme",
		"build/index.html",
		"build/tool/a/main.js",
		"data/geographies/all.json",
		"data/files/presets.csv",
		`data/geographies/${root.id}`,
		`data/datasets/${root.id}`,
		"data/datasets/div-outline",
		"data/files/vec-uuid",
		"data/files/ras-uuid",
		"data/files/data.csv",
		"data/files/Costa Rica-flag.svg",
	]);

	const by_name = Object.fromEntries(entries.map(e => [e.name, e]));
	assert.equal(decoder.decode(by_name["runme"].bytes), "RUNME");
	assert.equal(decoder.decode(by_name[`data/geographies/all.json`].bytes),
		JSON.stringify([root]));
	assert.equal(decoder.decode(by_name[`data/geographies/${root.id}`].bytes).includes("subgeographies"), false);

	const collection = JSON.parse(decoder.decode(by_name[`data/datasets/${root.id}`].bytes));
	assert.equal(collection[0].processed_files[0].endpoint, "vec-uuid");
	assert.equal(collection[0].processed_files[1].endpoint, "ras-uuid");
	assert.equal(collection[0].source_files[0].endpoint, "data.csv");
	assert.equal(collection[0].source_files[1].endpoint, "null");
	assert.equal(collection[0].source_files[2].endpoint,
		"https://files.example/EnergyAccess/paver-outputs/KEN/raw.tif");
	assert.equal(collection[1].processed_files[0].endpoint, "vec-uuid");

	const division = JSON.parse(decoder.decode(by_name["data/datasets/div-outline"].bytes));
	assert.equal(division.processed_files[1].endpoint, "ras-uuid");
	assert.equal(division.source_files[0].endpoint, "data.csv");
	assert.equal(decoder.decode(by_name["data/files/Costa Rica-flag.svg"].bytes), "<svg/>");

	const urls = calls.map(c => c.url);
	assert.equal(urls.filter(u => u.endsWith("/vec-uuid")).length, 1, "duplicate basenames fetched once");

	// all.json is the fetch.sh query verbatim.
	assert.ok(urls.includes(`${API}/geographies?adm=eq.0&id=in.(${root.id})&select=*`));
	assert.ok(urls.includes(STStorage(STORAGE, "presets.csv")));

	// Dataset requests carry the user's token and publishable key.
	const ds_call = calls.find(c => c.url.includes("/datasets?select=") && c.url.includes(`geography_id=eq.${root.id}`));
	assert.equal(ds_call.headers["Authorization"], "Bearer user-token");
	assert.equal(ds_call.headers["apikey"], "anon-key");

	// Geography object requests ask PostgREST for one object.
	const geo_call = calls.find(c => c.url.includes(`id=eq.${root.id}&select=*`));
	assert.equal(geo_call.headers["Accept"], "application/vnd.pgrst.object+json");

	// Files and presets are public: no token is sent to media hosts.
	const file_call = calls.find(c => c.url.endsWith("/vec-uuid"));
	assert.equal(file_call.headers["Authorization"], undefined);

	assert.ok(progress.length > 0);
	assert.equal(progress[progress.length - 1].done, names.length);
	assert.equal(progress[progress.length - 1].bytes,
		entries.reduce((n, e) => n + e.bytes.byteLength, 0));
});

function STStorage(storage, path) {
	return `${storage}${path}`;
}

test("rewritten endpoints resolve through tool storage_url and offroad /files/", () => {
	const dataset = rewrite_dataset([{
		"processed_files": [
			{ "func": "vectors", "endpoint": "https://wri-public-data.s3.amazonaws.com/EnergyAccess/paver-outputs/389b1cbe-8b15-4dae-a38b-1780a87c6382" },
		],
		"source_files": [
			{ "func": "csv", "endpoint": "https://wri-public-data.s3.amazonaws.com/EnergyAccess/paver-outputs/KEN/79685f2e.csv" },
		],
	}], STORAGE)[0];

	// tool/src/parse.js storage_url prefixes relative endpoints.
	const storage_prefix = "http://localhost:6789/files/";
	const resolve = (endpoint) => {
		const requested = endpoint.match(/^(blob:)?http/) ? endpoint : storage_prefix + endpoint;
		// offroad/api.go files() drops everything before the basename and send()
		// opens data/files/<basename>.
		const parts = requested.split("/");
		return requested.startsWith(storage_prefix) ?
			`data/files/${parts[parts.length - 1]}` :
			requested;
	};

	assert.equal(resolve(dataset.processed_files[0].endpoint),
		"data/files/389b1cbe-8b15-4dae-a38b-1780a87c6382");
	assert.equal(resolve(dataset.source_files[0].endpoint),
		"data/files/79685f2e.csv");
});

test("descendants extend the export down to depth and embed subgeographies", async () => {
	const child = {
		"id":        "22222222-2222-2222-2222-222222222222",
		"name":      "Provincia",
		"adm":       1,
		"parent_id": "11111111-1111-1111-1111-111111111111",
	};
	const root = { "id": child.parent_id, "name": "Costa Rica", "adm": 0 };
	const { fetcher, calls } = fake_fetcher({ "root_children": [child] });

	const entries = {};
	for await (const e of export_entries({
		"api":      API,
		"storage":  STORAGE,
		"world":    WORLD,
		"token":    "t",
		"apikey":   "k",
		ids: [root.id],
		"depth":    1,
		"os":       "windows",
		"kit_base": KIT,
		"manifest": { "binaries": { "windows": "runme-windows.exe" }, "files": [] },
		fetcher,
		"progress": () => {},
	})) {
		entries[e.name] = await read_entry(e);
	}

	assert.ok(entries["runme.exe"]);
	assert.ok(entries[`data/geographies/${child.id}`]);
	const root_json = JSON.parse(decoder.decode(entries[`data/geographies/${root.id}`]));
	assert.equal(root_json.subgeographies[0].id, child.id);
	assert.ok(calls.some(c => c.url.includes(`parent_id=eq.${root.id}`)));
});

test("http failures name the URL and the server's message", async () => {
	const fetcher = async (url) => new Response(JSON.stringify({ "message": "permission denied" }), {
		"status": 403,
		"headers": { "content-type": "application/json" },
	});

	await assert.rejects(async () => {
		for await (const _ of export_entries({
			"api":      API,
			"storage":  STORAGE,
			"world":    WORLD,
			"token":    "t",
			"apikey":   "k",
			ids:        ["x"],
			"kit_base": KIT,
			"manifest": { "binaries": { "linux": "runme-linux" }, "files": [] },
			fetcher,
		})) {
			// drain
		}
	}, /403.*permission denied/);

	await assert.rejects(async () => {
		for await (const _ of export_entries({
			"api":      API,
			"storage":  STORAGE,
			"world":    WORLD,
			"token":    "t",
			"apikey":   "k",
			ids:        ["x"],
			"os":       "freebsd",
			"kit_base": KIT,
			"manifest": { "binaries": { "linux": "runme-linux" }, "files": [] },
			fetcher,
		})) {
			// drain
		}
	}, /no runme for 'freebsd'/);
});

async function drain(args) {
	for await (const _ of export_entries(args)) {
		// drain
	}
}

function export_args(fetcher, root, manifest = {
	"binaries": { "linux": "runme-linux" },
	"files":    [],
}) {
	return {
		"api":      API,
		"storage":  STORAGE,
		"world":    WORLD,
		"token":    "t",
		"apikey":   "k",
		ids:        [root.id],
		"depth":    0,
		"os":       "linux",
		"kit_base": KIT,
		manifest,
		fetcher,
	};
}

function with_kit_handler(handler) {
	const base = fake_fetcher();
	const calls = [];
	const fetcher = async (url, init = {}) => {
		if (typeof url === "string" && url.startsWith(`${KIT}/`)) {
			calls.push({ url, "headers": init.headers || {}, "signal": init.signal });
			return handler(url, init, calls.length);
		}
		return base.fetcher(url, init);
	};
	return { fetcher, calls, "root": base.root };
}

test("kit asset fetches retry 5xx and 429 with a cache-busting URL", async () => {
	const failures = new Map([
		["/runme-linux", 500],
		["/build/tool/a/symbols.js", 429],
	]);
	const { fetcher, calls, root } = with_kit_handler((url) => {
		const path = new URL(url).pathname.replace(/^\/admin\/kit\/[^/]+/, "");
		const status = failures.get(path);
		if (status) {
			failures.delete(path);
			return new Response("", { status });
		}
		return new Response("known", { status: 200 });
	});

	const entries = {};
	for await (const e of export_entries(export_args(fetcher, root, {
		"binaries": { "linux": "runme-linux" },
		"files":    [{ "path": "build/tool/a/symbols.js" }],
	}))) {
		entries[e.name] = await read_entry(e);
	}

	assert.equal(decoder.decode(entries.runme), "known");
	assert.equal(decoder.decode(entries["build/tool/a/symbols.js"]), "known");
	assert.equal(calls.length, 4);

	for (const path of ["runme-linux", "build/tool/a/symbols.js"]) {
		const asset_calls = calls.filter(c => new URL(c.url).pathname.endsWith(`/${path}`));
		assert.equal(asset_calls.length, 2);
		assert.equal(asset_calls[0].url, `${KIT}/${path}`);
		assert.equal(new URL(asset_calls[0].url).search, "");
		const retry_url = new URL(asset_calls[1].url);
		assert.equal(retry_url.pathname, `/admin/kit/tag123/${path}`);
		assert.ok([...retry_url.searchParams].length > 0);
		assert.notEqual(asset_calls[1].url, asset_calls[0].url);
	}
});

test("persistent kit asset 500s fail after the exact retry budget", async () => {
	const { fetcher, calls, root } = with_kit_handler(() =>
		new Response("kit down", { "status": 500, "statusText": "Internal Server Error" }));

	await assert.rejects(drain(export_args(fetcher, root)),
		new RegExp(`500.*after ${KIT_MAX_ATTEMPTS} attempts`));
	assert.equal(calls.length, KIT_MAX_ATTEMPTS);
	assert.equal(calls[0].url, `${KIT}/runme-linux`);
	assert.equal(new Set(calls.map(c => c.url)).size, calls.length);
});

test("kit asset 404 is not retried", async () => {
	const { fetcher, calls, root } = with_kit_handler(() =>
		new Response("missing", { "status": 404, "statusText": "Not Found" }));

	await assert.rejects(drain(export_args(fetcher, root)), /404/);
	assert.equal(calls.length, 1);
});

test("kit asset retry backoff honours AbortSignal", async () => {
	const controller = new AbortController();
	let calls = 0;
	const { fetcher, root } = with_kit_handler(() => {
		calls++;
		setTimeout(() => controller.abort(), 10);
		return new Response("", { status: 500 });
	});

	const args = { ...export_args(fetcher, root), "signal": controller.signal };
	await assert.rejects(drain(args), e => e?.name === "AbortError");
	assert.equal(calls, 1);
});

test("kit asset responses still stream lazily", async () => {
	const chunks = ["first", "second", "third"];
	let pulls = 0;
	const encoder = new TextEncoder();
	const stream = new ReadableStream({
		"pull": (controller) => {
			if (pulls < chunks.length) controller.enqueue(encoder.encode(chunks[pulls]));
			else controller.close();
			pulls++;
		},
	}, { "highWaterMark": 0 });
	const { fetcher, root } = with_kit_handler(url => {
		if (new URL(url).pathname.endsWith("/build/stream.js"))
			return { "ok": true, "headers": new Headers(), "body": stream };
		return new Response("RUNME", { status: 200 });
	});

	const it = export_entries(export_args(fetcher, root, {
		"binaries": { "linux": "runme-linux" },
		"files":    [{ "path": "build/stream.js" }],
	}))[Symbol.asyncIterator]();

	const runme = await it.next();
	assert.equal(runme.value.name, "runme");
	assert.equal(decoder.decode(await read_entry(runme.value)), "RUNME");

	const file = await it.next();
	assert.equal(file.value.name, "build/stream.js");
	assert.ok(pulls <= 1, `body was buffered ahead: ${pulls} pulls before consuming`);

	const reader = file.value.input.getReader();
	const got = [];
	for (;;) {
		const { value, done } = await reader.read();
		if (done) break;
		got.push(decoder.decode(value));
		if (got.length === 1)
			assert.ok(pulls < chunks.length, "body was drained ahead of the consumer");
	}
	assert.deepEqual(got, chunks);

	for (;;) {
		const rest = await it.next();
		if (rest.done) break;
		await read_entry(rest.value);
	}
});

test("export_entries rejects unsafe remote-derived names before fetching them", async () => {
	let { fetcher, root } = fake_fetcher({
		"processed_endpoints": [`${STORAGE}..`],
	});
	await assert.rejects(drain(export_args(fetcher, root)),
		/Unsafe zip entry name from endpoint/);

	({ fetcher, root } = fake_fetcher({ "root": { "name": "../evil" } }));
	await assert.rejects(drain(export_args(fetcher, root)),
		/Unsafe zip country name/);

	({ fetcher, root } = fake_fetcher({ "root": { "id": "../evil-id" } }));
	await assert.rejects(drain(export_args(fetcher, root)),
		/Unsafe zip geography id/);
});

test("export_entries rejects unsafe kit manifest paths", async () => {
	const fetcher = async () => {
		throw new Error("manifest validation should run before fetching");
	};
	const bad_paths = [
		"/build/index.html", "../runme", "build/../runme", "build//index.html",
		"build/", "build\\index.html", "build/index\u0000.html", "",
	];
	for (const path of bad_paths) {
		await assert.rejects(drain({
			"api":      API,
			"storage":  STORAGE,
			"world":    WORLD,
			"token":    "t",
			"apikey":   "k",
			ids:        ["x"],
			"kit_base": KIT,
			"manifest": {
				"binaries": { "linux": "runme-linux" },
				"files":    [{ path }],
			},
			fetcher,
		}), /Unsafe zip kit manifest path/);
	}

	await assert.rejects(drain({
		"api":      API,
		"storage":  STORAGE,
		"world":    WORLD,
		"token":    "t",
		"apikey":   "k",
		ids:        ["x"],
		"kit_base": KIT,
		"manifest": {
			"binaries": { "linux": "../runme-linux" },
			"files":    [],
		},
		fetcher,
	}), /Unsafe zip kit binary path/);
});
