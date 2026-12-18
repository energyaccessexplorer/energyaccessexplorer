// Turns a streamed export into a browser download. The page opens a port,
// then requests /admin/_offroad_download/<id>; this worker answers with a
// Response whose body pulls one chunk at a time from the page.

const downloads = new Map();

self.addEventListener("install", (event) => {
	event.waitUntil(self.skipWaiting());
});

self.addEventListener("activate", (event) => {
	event.waitUntil(self.clients.claim());
});

self.addEventListener("message", (event) => {
	const data = event.data || {};
	if (data.type !== "offroad-open") return;

	const port = event.ports[0];
	if (!port) return;

	let waiting = null;
	let buffered = null;
	let closed = false;

	const next_message = () => {
		if (buffered) {
			const m = buffered;
			buffered = null;
			return Promise.resolve(m);
		}
		return new Promise((resolve) => { waiting = resolve; });
	};

	port.addEventListener("message", (event) => {
		const m = event.data || {};
		if (!["chunk", "end", "error"].includes(m.type)) return;
		if (waiting) {
			const resolve = waiting;
			waiting = null;
			resolve(m);
		} else {
			buffered = m;
		}
	});
	port.start();

	const filename = String(data.filename || "export.zip").replace(/[\r\n"\\]/g, "_");

	const stream = new ReadableStream({
		async pull(controller) {
			const pending = next_message();
			port.postMessage({ "type": "pull" });
			const m = await pending;

			if (m.type === "chunk") {
				controller.enqueue(new Uint8Array(m.buffer));
			} else if (m.type === "end") {
				closed = true;
				controller.close();
				downloads.delete(data.id);
				port.postMessage({ "type": "done" });
				port.close();
			} else {
				closed = true;
				const message = m.message || "The export failed";
				controller.error(new Error(message));
				downloads.delete(data.id);
				port.postMessage({ "type": "error", message });
				port.close();
			}
		},
		"cancel"() {
			if (closed) return;
			closed = true;
			downloads.delete(data.id);
			port.postMessage({ "type": "cancel" });
			port.close();
		},
	});

	downloads.set(data.id, { stream, filename });
	port.postMessage({ "type": "registered" });
});

self.addEventListener("fetch", (event) => {
	const url = new URL(event.request.url);
	const scope = new URL(self.registration.scope).pathname;
	const version = `${scope}version.json`;
	const marker = `${scope}_offroad_download/`;

	if (url.pathname === version) {
		event.respondWith(fetch(event.request, { "cache": "no-store" }));
		return;
	}

	if (!url.pathname.startsWith(marker)) return;

	const id = decodeURIComponent(url.pathname.slice(marker.length));
	const state = downloads.get(id);

	if (!state) {
		event.respondWith(new Response("export not found", { "status": 404 }));
		return;
	}

	event.respondWith(new Response(state.stream, {
		"headers": {
			"Content-Type":        "application/zip",
			"Content-Disposition": `attachment; filename="${state.filename}"`,
			"Cache-Control":       "no-store",
		},
	}));
});
