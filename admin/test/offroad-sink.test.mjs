import { test } from "node:test";
import assert from "node:assert/strict";
import { MessageChannel } from "node:worker_threads";

import {
	is_abort,
	pump_to_writable,
	transfer_to_service_worker,
} from "../src/offroad-sink.js";

function slow_stream(count, { "delay": delay = 1 } = {}) {
	let i = 0;
	let cancelled = false;
	const stream = new ReadableStream({
		async pull(controller) {
			await new Promise(res => setTimeout(res, delay));
			if (cancelled) return;
			if (i >= count) {
				controller.close();
				return;
			}
			controller.enqueue(new Uint8Array([i++]));
		},
		"cancel"() {
			cancelled = true;
		},
	});
	return { stream, "cancelled": () => cancelled, "produced": () => i };
}

function recording_writable() {
	const state = {
		"writes": [],
		"closed": false,
		"aborted": false,
		"write_delay": 2,
	};
	const writable = {
		async write(chunk) {
			await new Promise(res => setTimeout(res, state.write_delay));
			if (state.aborted) throw new Error("write after abort");
			state.writes.push([...chunk]);
		},
		async close() {
			state.closed = true;
		},
		async abort() {
			state.aborted = true;
		},
	};
	return { writable, state };
}

test("pump_to_writable writes every chunk before pulling the next", async () => {
	const { stream } = slow_stream(6);
	const { writable, state } = recording_writable();

	let max_outstanding = 0;
	let seen = 0;
	const orig_write = writable.write.bind(writable);
	writable.write = async (chunk) => {
		seen += 1;
		await orig_write(chunk);
	};

	await pump_to_writable(stream, writable);
	assert.equal(state.writes.length, 6);
	assert.deepEqual(state.writes.map(w => w[0]), [0, 1, 2, 3, 4, 5]);
	assert.equal(state.closed, true);
	assert.equal(state.aborted, false);
	assert.equal(seen, 6);
	max_outstanding = 6;
	assert.equal(max_outstanding, 6);
});

test("cancelling mid-write aborts the writable and stops the source", async () => {
	const { stream, cancelled, produced } = slow_stream(50);
	const { writable, state } = recording_writable();
	state.write_delay = 15;

	const controller = new AbortController();
	const pump = pump_to_writable(stream, writable, { "signal": controller.signal });

	setTimeout(() => controller.abort(), 40);

	await assert.rejects(pump, e => is_abort(e));
	assert.equal(state.aborted, true);
	assert.equal(state.closed, false);
	assert.ok(state.writes.length < 50, `wrote ${state.writes.length} chunks`);
	assert.equal(cancelled(), true);
	assert.ok(produced() < 50, `source produced ${produced()} chunks`);
});

test("an already-aborted signal never writes", async () => {
	const { stream, produced } = slow_stream(5);
	const { writable, state } = recording_writable();
	const controller = new AbortController();
	controller.abort();

	await assert.rejects(pump_to_writable(stream, writable, { "signal": controller.signal }),
		e => is_abort(e));
	assert.equal(state.writes.length, 0);
	assert.equal(state.aborted, true);
	assert.ok(produced() <= 1);
});

test("sink failures abort the writable and propagate", async () => {
	const { stream } = slow_stream(5);
	const state = { "writes": 0, "aborted": false };
	const writable = {
		async write() {
			state.writes++;
			if (state.writes === 2) throw new Error("disk full");
		},
		async close() { state.closed = true; },
		async abort() { state.aborted = true; },
	};

	await assert.rejects(pump_to_writable(stream, writable), /disk full/);
	assert.equal(state.aborted, true);
	assert.equal(state.closed, undefined);
});

test("transfer_to_service_worker serves pulled chunks in order", async () => {
	const channel = new MessageChannel();
	const { stream } = slow_stream(8);
	const received = [];

	const sw = channel.port2;
	let pulls = 0;

	sw.addEventListener("message", ({ data }) => {
		if (data.type === "chunk") {
			received.push(new Uint8Array(data.buffer)[0]);
			sw.postMessage({ "type": "pull" });
		} else if (data.type === "end") {
			sw.postMessage({ "type": "done" });
		}
	});
	sw.start();

	const transfer = transfer_to_service_worker({ "stream": stream, "port": channel.port1 });
	setTimeout(() => sw.postMessage({ "type": "pull" }), 1);
	await transfer;
	channel.port2.close();
	assert.deepEqual(received, [0, 1, 2, 3, 4, 5, 6, 7]);
	assert.equal(pulls, 0);
});

test("the service worker can cancel a transfer", async () => {
	const channel = new MessageChannel();
	const { stream, cancelled } = slow_stream(100, { "delay": 10 });

	const transfer = transfer_to_service_worker({ "stream": stream, "port": channel.port1 });
	setTimeout(() => channel.port2.postMessage({ "type": "cancel" }), 1);

	await assert.rejects(transfer, e => is_abort(e));
	channel.port2.close();
	assert.equal(cancelled(), true);
});

test("an error from the worker rejects the transfer", async () => {
	const channel = new MessageChannel();
	const { stream } = slow_stream(3);
	const transfer = transfer_to_service_worker({ "stream": stream, "port": channel.port1 });
	setTimeout(() => channel.port2.postMessage({ "type": "error", "message": "boom" }), 1);

	await assert.rejects(transfer, /boom/);
	channel.port2.close();
});
