import { test } from "node:test";
import assert from "node:assert/strict";
import { MessageChannel } from "node:worker_threads";

const listeners = {};
const fake_self = {
	addEventListener(type, fn) {
		(listeners[type] ||= []).push(fn);
	},
	"registration": { "scope": "https://site/admin/" },
	"skipWaiting": () => {},
	"clients":      { "claim": () => Promise.resolve() },
};
globalThis.self = fake_self;

await import("../src/sw.js");

function open_download(id, filename) {
	const channel = new MessageChannel();
	const { port1, port2 } = channel;
	listeners.message[0]({
		"data": { "type": "offroad-open", id, filename },
		"ports": [port2],
	});
	return port1;
}

test("the service worker answers a download with a pulled stream", async () => {
	const port = open_download("abc", 'my "export".zip');
	const registered = new Promise(resolve => port.addEventListener("message", ({ data }) => {
		if (data.type === "registered") resolve();
	}));
	port.start();
	await registered;

	let response;
	listeners.fetch[0]({
		"request":    new Request("https://site/admin/_offroad_download/abc"),
		"respondWith": r => { response = r; },
	});
	assert.equal(response.status, 200);
	assert.equal(response.headers.get("content-type"), "application/zip");
	assert.match(response.headers.get("content-disposition"), /attachment; filename="my _export_.zip"/);

	const chunks = [new TextEncoder().encode("hello ").buffer, new TextEncoder().encode("world").buffer];
	let next = 0;
	const pulls = [];

	port.addEventListener("message", ({ data }) => {
		if (data.type === "pull") {
			pulls.push(data);
			if (next < chunks.length) {
				port.postMessage({ "type": "chunk", "buffer": chunks[next++] }, [chunks[next - 1]]);
			} else {
				port.postMessage({ "type": "end" });
			}
		}
	});

	const reader = response.body.getReader();
	const parts = [];
	for (;;) {
		const { value, done } = await reader.read();
		if (done) break;
		parts.push(value);
	}
	assert.equal(new TextDecoder().decode(Buffer.concat(parts)), "hello world");
	assert.equal(pulls.length, 3, "one pull per chunk plus one for the end");
	port.close();
});

test("cancelling the browser download tells the page", async () => {
	const port = open_download("def", "x.zip");
	await new Promise(resolve => {
		port.addEventListener("message", ({ data }) => {
			if (data.type === "registered") resolve();
		});
		port.start();
	});

	let response;
	listeners.fetch[0]({
		"request":     new Request("https://site/admin/_offroad_download/def"),
		"respondWith": r => { response = r; },
	});

	let cancelled = false;
	port.addEventListener("message", ({ data }) => {
		if (data.type === "pull") return;
		if (data.type === "cancel") cancelled = true;
	});

	await response.body.cancel();
	await new Promise(res => setTimeout(res, 10));
	assert.equal(cancelled, true);
	port.close();
});

test("an unknown download is a 404", () => {
	let response;
	listeners.fetch[0]({
		"request":     new Request("https://site/admin/_offroad_download/missing"),
		"respondWith": r => { response = r; },
	});
	assert.equal(response.status, 404);
});

test("version.json is always fetched from the network", async () => {
	const previous = globalThis.fetch;
	let init;
	globalThis.fetch = async (_request, options) => {
		init = options;
		return new Response('{"tag":"next"}', { "status": 200 });
	};
	try {
		let response;
		listeners.fetch[0]({
			"request":     new Request("https://site/admin/version.json"),
			"respondWith": r => { response = r; },
		});
		assert.equal((await response).status, 200);
		assert.deepEqual(init, { "cache": "no-store" });
	} finally {
		globalThis.fetch = previous;
	}
});
