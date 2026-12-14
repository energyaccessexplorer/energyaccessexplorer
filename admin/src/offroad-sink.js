// Where a streamed export is written: the File System Access API when the
// browser has it, a service-worker download otherwise. Both consume the zip
// stream chunk by chunk, so the archive is never held in memory.

export function abort_error(message = "Export cancelled") {
	return new DOMException(message, "AbortError");
}

export function is_abort(e) {
	return e?.name === "AbortError";
}

// Writes every chunk of the stream before pulling the next one.
export async function pump_to_writable(stream, writable, { signal } = {}) {
	const reader = stream.getReader();

	const onAbort = () => {
		reader.cancel(abort_error()).catch(() => {});
	};
	signal?.addEventListener("abort", onAbort, { "once": true });

	try {
		if (signal?.aborted) throw abort_error();

		while (true) {
			const { value, done } = await reader.read();
			if (signal?.aborted) throw abort_error();
			if (done) break;
			await writable.write(value);
		}

		await writable.close();
	} catch (e) {
		try { await writable.abort(); } catch (_) { /* nothing left to abort */ }
		try { await reader.cancel(); } catch (_) { /* already closed */ }
		throw e;
	} finally {
		signal?.removeEventListener("abort", onAbort);
	}
}

// Feeds the chunks the service worker pulls, one at a time, over a port.
export function transfer_to_service_worker({ stream, port, signal }) {
	return new Promise((resolve, reject) => {
		const reader = stream.getReader();
		let settled = false;
		let reading = false;

		const finish = (fn, arg) => {
			if (settled) return;
			settled = true;
			signal?.removeEventListener("abort", on_abort);
			port.removeEventListener("message", on_message);
			port.close?.();
			fn(arg);
		};

		const on_abort = () => {
			port.postMessage({ "type": "error", "message": "Export cancelled" });
			reader.cancel(abort_error()).catch(() => {});
			finish(reject, abort_error());
		};

		const on_message = async ({ data }) => {
			switch (data?.type) {
			case "pull": {
				if (reading) return;
				reading = true;
				try {
					const { value, done } = await reader.read();
					reading = false;
					if (settled) return;
					if (done) {
						port.postMessage({ "type": "end" });
						return;
					}
					const copy = value.buffer.slice(value.byteOffset, value.byteOffset + value.byteLength);
					port.postMessage({ "type": "chunk", "buffer": copy }, [copy]);
				} catch (e) {
					reading = false;
					if (settled) return;
					port.postMessage({ "type": "error", "message": e?.message || String(e) });
					finish(reject, e);
				}
				return;
			}
			case "done":
				finish(resolve);
				return;
			case "error":
				finish(reject, new Error(data.message || "The download failed"));
				return;
			case "cancel":
				reader.cancel(abort_error()).catch(() => {});
				finish(reject, abort_error());
				return;
			}
		};

		port.addEventListener("message", on_message);
		port.start?.();
		signal?.addEventListener("abort", on_abort, { "once": true });

		if (signal?.aborted) on_abort();
	});
}

export async function save_with_file_picker(stream, filename, { signal } = {}) {
	const handle = await window.showSaveFilePicker({
		"suggestedName": filename,
		"types":         [{
			"description": "Zip archive",
			"accept":      { "application/zip": [".zip"] },
		}],
	});

	const writable = await handle.createWritable();
	return pump_to_writable(stream, writable, { signal });
}

function wait_registered(port, timeout = 15000) {
	return new Promise((resolve, reject) => {
		const timer = setTimeout(() => {
			port.removeEventListener("message", on_message);
			reject(new Error("The download service worker did not answer"));
		}, timeout);

		const on_message = ({ data }) => {
			if (data?.type === "registered") {
				clearTimeout(timer);
				port.removeEventListener("message", on_message);
				resolve();
			} else if (data?.type === "error") {
				clearTimeout(timer);
				port.removeEventListener("message", on_message);
				reject(new Error(data.message || "The download service worker refused"));
			}
		};

		port.addEventListener("message", on_message);
		port.start?.();
	});
}

export async function save_with_service_worker(stream, filename, { base, signal, sw_url, timeout } = {}) {
	if (!("serviceWorker" in navigator))
		throw new Error("This browser cannot stream a download without File System Access; use a Chromium browser");

	const url = sw_url || `${base}/sw.js`;
	const registration = await navigator.serviceWorker.register(url, { "scope": `${base}/` });
	await navigator.serviceWorker.ready;

	if (!navigator.serviceWorker.controller) {
		await new Promise((resolve, reject) => {
			const timer = setTimeout(() => reject(new Error(
				"The download service worker is not active on this page yet; reload and try again",
			)), timeout || 10000);
			navigator.serviceWorker.addEventListener("controllerchange", () => {
				clearTimeout(timer);
				resolve();
			}, { "once": true });
		});
	}

	const controller = navigator.serviceWorker.controller || registration.active;
	if (!controller) throw new Error("The download service worker is not running");

	const id = crypto.randomUUID();
	const channel = new MessageChannel();
	const port = channel.port1;

	controller.postMessage({ "type": "offroad-open", id, filename }, [channel.port2]);
	await wait_registered(port, timeout);

	const iframe = document.createElement("iframe");
	iframe.hidden = true;
	iframe.src = `${base}/_offroad_download/${encodeURIComponent(id)}`;
	document.body.append(iframe);

	try {
		await transfer_to_service_worker({ stream, port, signal });
		// The browser keeps draining the response after the stream closes; removing
		// the frame now can cancel a download that is still being written.
		setTimeout(() => iframe.remove(), 30000);
	} catch (e) {
		iframe.remove();
		throw e;
	}
}

// Picks the best sink the browser offers. Returns the sink's name.
export async function save_stream(stream, filename, opts) {
	if (typeof window.showSaveFilePicker === "function") {
		await save_with_file_picker(stream, filename, opts);
		return "file-picker";
	}

	await save_with_service_worker(stream, filename, opts);
	return "service-worker";
}
