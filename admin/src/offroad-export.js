// Everything the browser export asks for and in what order, ported from
// offroad/fetch.sh. It runs in Node tests as well as the browser, so nothing
// here touches the DOM or dt.

import { makeZip } from './vendor/client-zip.js';

export const DATASET_SELECT = "*,type,category:categories(*)";

export const KIT_BINARIES = {
	"linux":   "runme-linux",
	"windows": "runme-windows.exe",
	"darwin":  "runme-darwin",
};

export const KIT_MAX_ATTEMPTS = 4;
export const KIT_RETRY_BASE_DELAY_MS = 100;

export function binary_name(os) {
	return os === "windows" ? "runme.exe" : "runme";
}

export function join_url(base, path) {
	return `${String(base).replace(/\/+$/, "")}/${String(path).replace(/^\/+/, "")}`;
}

export function rest_url(api, table, params = {}) {
	const url = new URL(join_url(api, table));
	for (const [k, v] of Object.entries(params)) {
		if (v === undefined || v === null) continue;
		url.searchParams.append(k, String(v));
	}
	return url.toString();
}

export function auth_headers({ token, apikey } = {}) {
	const h = {};
	if (token) h["Authorization"] = `Bearer ${token}`;
	if (apikey) h["apikey"] = apikey;
	return h;
}

const ZIP_CONTROL = /[\u0000-\u001f\u007f]/;

function unsafe_zip(what, value, reason) {
	return new Error(`Unsafe zip ${what} ${JSON.stringify(value)}: ${reason}`);
}

export function zip_segment(value, what = "entry name") {
	if (typeof value !== "string") throw unsafe_zip(what, value, "not a string");
	if (!value) throw unsafe_zip(what, value, "empty name");
	if (value === "." || value === "..") throw unsafe_zip(what, value, "traversal");
	if (value.includes("/") || value.includes("\\"))
		throw unsafe_zip(what, value, "path separator");
	if (ZIP_CONTROL.test(value)) throw unsafe_zip(what, value, "control character");
	return value;
}

export function zip_path(value, what = "entry path") {
	if (typeof value !== "string") throw unsafe_zip(what, value, "not a string");
	if (!value) throw unsafe_zip(what, value, "empty path");
	if (value.startsWith("/") || /^[A-Za-z]:/.test(value))
		throw unsafe_zip(what, value, "absolute path");
	if (value.includes("\\")) throw unsafe_zip(what, value, "backslash");
	if (ZIP_CONTROL.test(value)) throw unsafe_zip(what, value, "control character");

	for (const part of value.split("/")) {
		if (!part) throw unsafe_zip(what, value, "empty path segment");
		if (part === "." || part === "..") throw unsafe_zip(what, value, "traversal");
	}
	return value;
}

export function endpoint_basename(endpoint) {
	if (typeof endpoint !== "string" || !endpoint)
		throw unsafe_zip("entry name from endpoint", endpoint, "empty endpoint");

	const clean = endpoint.split(/[?#]/)[0];
	if (!clean) throw unsafe_zip("entry name from endpoint", endpoint, "empty path");
	if (clean.startsWith("/") || clean.startsWith("\\") || /^[A-Za-z]:[\\/]/.test(clean))
		throw unsafe_zip("entry name from endpoint", endpoint, "absolute path");
	if (clean.includes("\\"))
		throw unsafe_zip("entry name from endpoint", endpoint, "backslash");

	const parts = clean.split("/");
	const name = zip_segment(parts[parts.length - 1],
		`entry name from endpoint ${JSON.stringify(endpoint)}`);

	let decoded = name;
	try {
		decoded = decodeURIComponent(name);
	} catch (_) {
		throw unsafe_zip("entry name from endpoint", endpoint, "malformed percent encoding");
	}
	if (decoded === "." || decoded === ".." ||
		decoded.includes("/") || decoded.includes("\\") || ZIP_CONTROL.test(decoded))
		throw unsafe_zip("entry name from endpoint", endpoint, "unsafe decoded name");
	return name;
}

// Downloaded files are written as data/files/<basename> and the offline API
// serves them by that basename, so their dataset endpoints must be the same
// sanitized basename. Non-downloaded source files keep their remote endpoints.
function rewrite_file_entry(entry) {
	if (!entry || typeof entry !== "object" || Array.isArray(entry))
		return entry;
	if (!entry.endpoint || entry.endpoint === "null") return entry;
	return { ...entry, "endpoint": endpoint_basename(entry.endpoint) };
}

function strip_storage_prefix(value, storage_url) {
	if (!storage_url) return value;
	if (typeof value === "string") return value.replaceAll(storage_url, "");
	if (Array.isArray(value))
		return value.map(v => strip_storage_prefix(v, storage_url));
	if (value && typeof value === "object") {
		const out = {};
		for (const [key, item] of Object.entries(value))
			out[key] = strip_storage_prefix(item, storage_url);
		return out;
	}
	return value;
}

function rewrite_dataset_one(dataset, storage_url) {
	if (!dataset || typeof dataset !== "object" || Array.isArray(dataset))
		return strip_storage_prefix(dataset, storage_url);

	const out = {};
	for (const [key, value] of Object.entries(dataset)) {
		if (key === "processed_files" && Array.isArray(value)) {
			out[key] = value.map(entry => rewrite_file_entry(entry));
		} else if (key === "source_files" && Array.isArray(value)) {
			out[key] = value.map(entry =>
				entry && entry.func === "csv" ? rewrite_file_entry(entry) : entry);
		} else {
			out[key] = strip_storage_prefix(value, storage_url);
		}
	}
	return out;
}

export function rewrite_dataset(dataset, storage_url) {
	if (Array.isArray(dataset))
		return dataset.map(d => rewrite_dataset_one(d, storage_url));
	return rewrite_dataset_one(dataset, storage_url);
}

// countries.flag is bytea: hex digits, occasionally led by \x.
export function flag_bytes(flag) {
	const hex = String(flag).replace(/[^0-9a-fA-F]/g, "");
	if (!hex || hex.length % 2) throw new Error("The country flag is not hex data");

	const bytes = new Uint8Array(hex.length / 2);
	for (let i = 0; i < bytes.length; i++)
		bytes[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
	return bytes;
}

export function counted_stream(body, onBytes) {
	const reader = body.getReader();
	return new ReadableStream({
		async pull(controller) {
			const { value, done } = await reader.read();
			if (done) {
				controller.close();
				return;
			}
			onBytes(value.byteLength);
			controller.enqueue(value);
		},
		"cancel": reason => reader.cancel(reason),
	});
}

async function http_error(res, url, attempts = 1) {
	let detail = "";
	try {
		const text = await res.text();
		try {
			const j = JSON.parse(text);
			detail = [j.message, j.hint].filter(Boolean).join(": ");
		} catch (_) {
			detail = text.slice(0, 300);
		}
	} catch (_) {
		// The body is not readable; the status is still the error.
	}

	const hint = res.status === 401 || res.status === 403 ?
		" (your session may have expired, or the data is restricted)" :
		res.status === 404 ? " (not found)" : "";
	const tries = attempts > 1 ? ` (after ${attempts} attempts)` : "";

	return new Error(`${res.status} ${res.statusText}${hint}: ${url}${tries}${detail ? ` — ${detail}` : ""}`);
}

function kit_retryable(status) {
	return status === 429 || (status >= 500 && status <= 599);
}

let kit_cache_bust_seq = 0;

function cache_busted_url(url, attempt) {
	const hash_at = url.indexOf("#");
	const hash = hash_at === -1 ? "" : url.slice(hash_at);
	const base = hash_at === -1 ? url : url.slice(0, hash_at);
	const sep = base.includes("?") ? "&" : "?";
	const bust = `${Date.now().toString(36)}-${attempt}-${++kit_cache_bust_seq}`;
	return `${base}${sep}_kit_retry=${bust}${hash}`;
}

function abort_reason(signal) {
	return signal?.reason !== undefined ? signal.reason :
		new DOMException("The operation was aborted.", "AbortError");
}

function delay(ms, signal) {
	if (signal?.aborted) return Promise.reject(abort_reason(signal));
	return new Promise((resolve, reject) => {
		const on_abort = () => {
			clearTimeout(timer);
			reject(abort_reason(signal));
		};
		const timer = setTimeout(() => {
			signal?.removeEventListener("abort", on_abort);
			resolve();
		}, ms);
		signal?.addEventListener("abort", on_abort, { "once": true });
	});
}

// Yields zip entries in the shape client-zip takes, fetching each file only
// when the zip writer pulls it. Nothing is accumulated in memory.
export async function* export_entries({
	api,
	storage,
	world,
	token,
	apikey,
	ids,
	depth = 0,
	os = "linux",
	kit_base,
	manifest,
	fetcher = globalThis.fetch,
	signal,
	progress = () => {},
	warn = () => {},
}) {
	const seen = new Set();
	const encoder = new TextEncoder();

	let files_planned = 0;
	let files_done = 0;
	let bytes_done = 0;
	let bytes_total = 0;

	const report = (file) => progress({
		"file":        file,
		"done":        files_done,
		"planned":     files_planned,
		"bytes":       bytes_done,
		"total_bytes": bytes_total,
	});

	const reserve = (name) => {
		if (seen.has(name)) return false;
		seen.add(name);
		files_planned++;
		return true;
	};

	const claim = (name, size) => {
		if (!reserve(name)) return false;
		if (size) bytes_total += size;
		return true;
	};

	const file_headers = object => object ? { "Accept": "application/vnd.pgrst.object+json" } : {};

	const get = async (url, { headers = {}, object = false, auth = false, retry = false } = {}) => {
		const h = {
			...(auth ? auth_headers({ token, apikey }) : {}),
			...file_headers(object),
			...headers,
		};
		const attempts = retry ? KIT_MAX_ATTEMPTS : 1;
		for (let attempt = 1; ; attempt++) {
			if (signal?.aborted) throw abort_reason(signal);
			const request_url = attempt === 1 ? url : cache_busted_url(url, attempt);
			const res = await fetcher(request_url, { "headers": h, signal });
			if (res.ok) return res;
			if (retry && kit_retryable(res.status) && attempt < attempts) {
				try {
					await res.body?.cancel?.();
				} catch (_) {
					// The body is not cancellable; the retry still moves on.
				}
				await delay(KIT_RETRY_BASE_DELAY_MS * (2 ** (attempt - 1)), signal);
				continue;
			}
			throw await http_error(res, request_url, attempt);
		}
	};

	const get_json = async (url, opts = {}) => (await get(url, opts)).json();

	const yield_file = async function* (url, name, { auth = false, headers = {}, retry = false } = {}) {
		if (seen.has(name)) return;
		const res = await get(url, { auth, headers, retry });
		if (typeof res.body?.getReader !== "function") {
			const bytes = new Uint8Array(await res.arrayBuffer());
			if (!claim(name, bytes.byteLength)) return;
			bytes_done += bytes.byteLength;
			bytes_total = Math.max(bytes_total, bytes_done);
			report(name);
			yield { name, "input": bytes, "size": bytes.byteLength };
			files_done++;
			report(name);
			return;
		}

		const size = Number(res.headers.get("content-length")) || undefined;
		if (!claim(name, size)) {
			await res.body.cancel?.();
			return;
		}
		report(name);
		yield {
			name,
			"input": counted_stream(res.body, (n) => {
				bytes_done += n;
				bytes_total = Math.max(bytes_total, bytes_done);
				report(name);
			}),
			size,
		};
		files_done++;
		report(name);
	};

	const yield_bytes = function* (name, data, { size } = {}) {
		const bytes = typeof data === "string" ? encoder.encode(data) : data;
		if (!claim(name, size ?? bytes.byteLength)) return;
		bytes_done += bytes.byteLength;
		bytes_total = Math.max(bytes_total, bytes_done);
		report(name);
		yield { name, "input": bytes, "size": bytes.byteLength };
		files_done++;
		report(name);
	};

	if (!manifest || !manifest.binaries || !manifest.binaries[os])
		throw new Error(`The offline kit has no runme for '${os}'`);

	for (const [name, path] of Object.entries(manifest.binaries))
		zip_path(path, `kit binary path '${name}'`);
	const bin = manifest.binaries[os];

	if (!Array.isArray(manifest.files))
		throw new Error("The offline kit manifest has no files list");
	const manifest_files = manifest.files.map(f => {
		if (!f || typeof f !== "object")
			throw unsafe_zip("kit manifest path", f, "not an object");
		return { ...f, "path": zip_path(f.path, "kit manifest path") };
	});

	report("runme");

	for await (const e of yield_file(join_url(kit_base, bin), binary_name(os), { "retry": true }))
		yield e;

	for (const f of manifest_files) {
		for await (const e of yield_file(join_url(kit_base, f.path), f.path, { "retry": true }))
			yield e;
	}

	// The countries list and presets, as fetch.sh writes them.
	const all_url = `${join_url(api, "geographies")}?adm=eq.0&id=in.(${ids.join(",")})&select=*`;
	const all = await get_json(all_url, { "auth": true });
	for (const e of yield_bytes("data/geographies/all.json", JSON.stringify(all)))
		yield e;

	const presets_url = join_url(storage, "presets.csv");
	for await (const e of yield_file(presets_url, "data/files/presets.csv"))
		yield e;

	// Selected geographies, plus descendants down to the requested ADM level.
	const order = [];
	const rows = new Map();
	const children = new Map();
	const queue = [];

	for (const id of ids) {
		const row = await get_json(rest_url(api, "geographies", {
			"id":     `eq.${id}`,
			"select": "*",
		}), { "auth": true, "object": true });

		const row_id = zip_segment(row.id, "geography id");
		row.id = row_id;
		rows.set(row_id, row);
		order.push(row);
		if ((row.adm ?? 0) < depth) queue.push(row);
	}

	while (queue.length) {
		const parent = queue.shift();
		const kids = await get_json(rest_url(api, "geographies", {
			"parent_id": `eq.${parent.id}`,
			"adm":       `lte.${depth}`,
			"select":    "*",
		}), { "auth": true });

		if (!Array.isArray(kids) || !kids.length) continue;

		children.set(parent.id, kids);
		for (const kid of kids) {
			const kid_id = zip_segment(kid.id, "geography id");
			kid.id = kid_id;
			if (rows.has(kid_id)) continue;
			rows.set(kid_id, kid);
			order.push(kid);
			if ((kid.adm ?? 0) < depth) queue.push(kid);
		}
	}

	for (let i = order.length - 1; i >= 0; i--) {
		const row = order[i];
		const kids = children.get(row.id);
		if (kids?.length) row.subgeographies = kids;
	}

	for (const row of order) {
		for (const e of yield_bytes(`data/geographies/${row.id}`, JSON.stringify(row)))
			yield e;

		const collection_url = `${join_url(api, "datasets")}?select=${DATASET_SELECT}&geography_id=eq.${row.id}`;
		const collection = await get_json(collection_url, { "auth": true });
		if (!Array.isArray(collection))
			throw new Error(`Datasets for ${row.name} were not a list`);

		const division_url = rest_url(api, "datasets", {
			"select":        "id",
			"geography_id":  `eq.${row.id}`,
			"category_name": "in.(boundaries,outline)",
		});
		const divisions = await get_json(division_url, { "auth": true });

		for (const e of yield_bytes(`data/datasets/${row.id}`,
			JSON.stringify(rewrite_dataset(collection, storage))))
			yield e;

		for (const d of divisions) {
			const d_id = zip_segment(d.id, "dataset id");
			const d_url = `${join_url(api, "datasets")}?select=${DATASET_SELECT}&id=eq.${d_id}`;
			const division = await get_json(d_url, { "auth": true, "object": true });
			for (const e of yield_bytes(`data/datasets/${d_id}`,
				JSON.stringify(rewrite_dataset(division, storage))))
				yield e;
		}

		for (const d of collection) {
			for (const f of d.processed_files || []) {
				const endpoint = f.endpoint;
				if (!endpoint || endpoint === "null") continue;
				for await (const e of yield_file(endpoint, `data/files/${endpoint_basename(endpoint)}`))
					yield e;
			}
		}

		for (const d of collection) {
			for (const f of d.source_files || []) {
				if (f.func !== "csv" || !f.endpoint || f.endpoint === "null") continue;
				for await (const e of yield_file(f.endpoint, `data/files/${endpoint_basename(f.endpoint)}`))
					yield e;
			}
		}

		if (row.adm === 0) {
			const country = zip_segment(row.name, "country name");
			const flag_url = `${join_url(world, "countries")}?select=flag&name=eq.${encodeURIComponent(row.name)}`;
			const json = await get_json(flag_url, { "object": true });
			for (const e of yield_bytes(`data/files/${country}-flag.svg`, flag_bytes(json.flag)))
				yield e;
		}
	}

	if (files_planned !== files_done)
		warn(`planned ${files_planned} files, wrote ${files_done}`);
}

export function make_zip(entries) {
	return makeZip(entries);
}
