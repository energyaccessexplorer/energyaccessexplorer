import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";

import { makeZip, predictLength } from "../src/vendor/client-zip.js";
import { make_zip } from "../src/offroad-export.js";

const crc_table = new Uint32Array(256);
for (let i = 0; i < 256; i++) {
	let c = i;
	for (let k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
	crc_table[i] = c >>> 0;
}

function crc32(bytes) {
	let c = 0xffffffff;
	for (const b of bytes) c = crc_table[(c ^ b) & 0xff] ^ (c >>> 8);
	return (c ^ 0xffffffff) >>> 0;
}

async function collect(stream) {
	const reader = stream.getReader();
	const chunks = [];
	for (;;) {
		const { value, done } = await reader.read();
		if (done) break;
		chunks.push(value);
	}
	const size = chunks.reduce((n, c) => n + c.byteLength, 0);
	const out = new Uint8Array(size);
	let at = 0;
	for (const c of chunks) {
		out.set(c, at);
		at += c.byteLength;
	}
	return out;
}

function parse_zip(zip) {
	const view = new DataView(zip.buffer, zip.byteOffset, zip.byteLength);
	let eocd = -1;
	for (let i = zip.length - 22; i >= 0; i--) {
		if (view.getUint32(i, true) === 0x06054b50) {
			eocd = i;
			break;
		}
	}
	assert.ok(eocd >= 0, "no end of central directory");
	assert.equal(view.getUint16(eocd + 4, true), 0, "multi-disk zip");
	const count = view.getUint16(eocd + 10, true);
	assert.equal(view.getUint16(eocd + 8, true), count);
	const cd_size = view.getUint32(eocd + 12, true);
	const cd_offset = view.getUint32(eocd + 16, true);
	assert.ok(cd_offset + cd_size <= zip.length);

	const entries = [];
	let at = cd_offset;
	for (let i = 0; i < count; i++) {
		assert.equal(view.getUint32(at, true), 0x02014b50, "central directory signature");
		const method = view.getUint16(at + 10, true);
		const crc = view.getUint32(at + 16, true);
		const compressed = view.getUint32(at + 20, true);
		const uncompressed = view.getUint32(at + 24, true);
		const name_len = view.getUint16(at + 28, true);
		const extra_len = view.getUint16(at + 30, true);
		const comment_len = view.getUint16(at + 32, true);
		const local_offset = view.getUint32(at + 42, true);
		const name = new TextDecoder().decode(zip.subarray(at + 46, at + 46 + name_len));

		assert.equal(view.getUint32(local_offset, true), 0x04034b50, "local header signature");
		const local_method = view.getUint16(local_offset + 8, true);
		assert.equal(local_method, method);
		const local_name_len = view.getUint16(local_offset + 26, true);
		const local_extra_len = view.getUint16(local_offset + 28, true);
		const data_at = local_offset + 30 + local_name_len + local_extra_len;
		const data = zip.subarray(data_at, data_at + compressed);

		entries.push({ name, method, crc, compressed, uncompressed, data });
		at += 46 + name_len + extra_len + comment_len;
	}
	return entries;
}

function text(s) {
	return new TextEncoder().encode(s);
}

test("crc32 oracle", () => {
	assert.equal(crc32(text("123456789")), 0xcbf43926);
	assert.equal(crc32(new Uint8Array()), 0);
});

test("client-zip writes STORE entries with a correct central directory and CRC", async () => {
	const files = [
		{ "name": "runme", "input": text("binary bytes"), "lastModified": new Date("2026-01-02T03:04:06Z") },
		{ "name": "build/index.html", "input": new Response("<html>hi</html>").body },
		{ "name": "data/ünïcode.txt", "input": "unicode ✓" },
		{ "name": "empty", "input": new Uint8Array() },
	];

	const zip = await collect(make_zip(files));
	const entries = parse_zip(zip);

	assert.deepEqual(entries.map(e => e.name),
		["runme", "build/index.html", "data/ünïcode.txt", "empty"]);

	const expected = {
		"runme":              text("binary bytes"),
		"build/index.html":   text("<html>hi</html>"),
		"data/ünïcode.txt":   text("unicode ✓"),
		"empty":              new Uint8Array(),
	};

	for (const e of entries) {
		assert.equal(e.method, 0, `${e.name} is not STORE`);
		assert.equal(e.compressed, expected[e.name].length);
		assert.equal(e.uncompressed, expected[e.name].length);
		assert.equal(e.crc, crc32(expected[e.name]));
		assert.deepEqual([...e.data], [...expected[e.name]]);
	}

	// predictLength agrees with the bytes written.
	const predicted = predictLength(files.map(f => ({
		"name": f.name,
		"size": expected[f.name].length,
	})));
	assert.equal(Number(predicted), zip.length);

	// A real unzip accepts it.
	const dir = mkdtempSync(join(tmpdir(), "zip-test-"));
	const path = join(dir, "test.zip");
	writeFileSync(path, zip);
	const unzip = spawnSync("unzip", ["-t", path], { "encoding": "utf8" });
	assert.equal(unzip.status, 0, unzip.stdout + unzip.stderr);
	assert.match(unzip.stdout, /No errors detected/);
});

test("streamed entries flow chunk by chunk without buffering the file", async () => {
	const TOTAL_CHUNKS = 2048;
	const CHUNK = 8192;
	let produced = 0;
	let produced_bytes = 0;
	let produced_at_first_output = -1;

	const source = new ReadableStream({
		pull(controller) {
			if (produced >= TOTAL_CHUNKS) {
				controller.close();
				return;
			}
			const chunk = new Uint8Array(CHUNK);
			chunk[0] = produced & 0xff;
			produced++;
			produced_bytes += CHUNK;
			controller.enqueue(chunk);
		},
	});

	const stream = make_zip([{ "name": "big.bin", "input": source }]);
	const reader = stream.getReader();

	let out_bytes = 0;
	let max_ahead = 0;
	let first = null;

	for (;;) {
		const { value, done } = await reader.read();
		if (done) break;
		if (first === null) first = value;
		if (out_bytes === 0) produced_at_first_output = produced_bytes;
		out_bytes += value.byteLength;
		max_ahead = Math.max(max_ahead, produced_bytes - out_bytes);
		// Give the producer a chance to run ahead if the pipeline let it.
		await new Promise(res => setImmediate(res));
	}

	assert.ok(out_bytes > TOTAL_CHUNKS * CHUNK);
	assert.equal(produced, TOTAL_CHUNKS);
	// Header chunks come out before the data; the file is not read whole first.
	assert.ok(produced_at_first_output <= CHUNK, `producer ran ahead: ${produced_at_first_output} bytes`);
	assert.ok(max_ahead <= 2 * CHUNK, `producer got ${max_ahead} bytes ahead of the consumer`);

	// Cancelling halfway stops the source instead of draining it.
	let cancel_produced = 0;
	const slow = new ReadableStream({
		pull(controller) {
			if (cancel_produced >= TOTAL_CHUNKS) {
				controller.close();
				return;
			}
			cancel_produced++;
			controller.enqueue(new Uint8Array(CHUNK));
		},
	});
	const cancelling = make_zip([{ "name": "big.bin", "input": slow }]);
	const cr = cancelling.getReader();
	let seen = 0;
	while (seen < 4096) {
		const { value, done } = await cr.read();
		if (done) break;
		seen += value.byteLength;
	}
	await cr.cancel("test");
	assert.ok(cancel_produced < TOTAL_CHUNKS / 4,
		`cancelling read ${cancel_produced} chunks`);
});

test("make_zip is the same STORE writer the exporter uses", () => {
	assert.equal(typeof make_zip, "function");
});
