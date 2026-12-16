import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

// translations.js is generated into dist/ by the build; t() falls back to the key.
registerHooks({
	resolve(specifier, context, next) {
		if (specifier === "../translations.js")
			return { "url": "data:text/javascript,export const translations = {};", "shortCircuit": true };
		return next(specifier, context);
	},
});

const {
	etag_checksum,
	register_upload,
	verify_upload,
} = await import("../src/upload-verify.js");

const URL_PUBLIC = "https://storage.example/storage/v1/object/public/bucket/EnergyAccess/uploads/file.tif";
const PATH_PUBLIC = "/storage/v1/object/public/bucket/EnergyAccess/uploads/file.tif";

function head_response({ status = 200, headers = {} } = {}) {
	return {
		"ok":      status >= 200 && status < 300,
		status,
		"headers": new Headers(headers),
	};
}

function fake_deps({ fetch, storage_track_files = true } = {}) {
	const flash_events = [];
	const posts = [];
	const warnings = [];

	const FLASH = {
		"push": e => {
			flash_events.push(e);
			return FLASH;
		},
		"clear": () => {
			flash_events.push({ "clear": true });
			return FLASH;
		},
	};

	const API = {
		"post": (table, params, options) => {
			posts.push({ table, params, options });
			return Promise.resolve({ "id": "00000000-0000-0000-0000-000000000001" });
		},
	};

	const run = (url = URL_PUBLIC) => register_upload({
		url,
		"id":     "00000000-0000-0000-0000-000000000001",
		"config": { storage_track_files },
		API,
		FLASH,
		fetch,
		"wait":   async () => {},
		"warn":   (...args) => warnings.push(args),
	});

	return { run, flash_events, posts, warnings };
}

test("etag_checksum parses exposed strong and multipart ETags", () => {
	assert.equal(etag_checksum('"0123456789abcdef"'), "0123456789abcdef");
	assert.equal(etag_checksum('"0123456789abcdef-4"'), "0123456789abcdef");
	assert.equal(etag_checksum('W/"0123456789abcdef"'), "0123456789abcdef");
	assert.equal(etag_checksum(null), null);
	assert.equal(etag_checksum(""), null);
	assert.equal(etag_checksum('"not-a-checksum"'), null);
});

test("verify_upload reads an exposed ETag with content type and length", async () => {
	const result = await verify_upload(URL_PUBLIC, {
		"fetch": async (url, options) => {
			assert.equal(url, URL_PUBLIC);
			assert.equal(options.method, "HEAD");
			return head_response({
				"headers": {
					"content-type":   "image/tiff",
					"content-length": "12345",
					"etag":           '"abcdef0123456789-2"',
				},
			});
		},
	});

	assert.equal(result.ok, true);
	assert.equal(result.status, 200);
	assert.equal(result.mimetype, "image/tiff");
	assert.equal(result.checksum, "abcdef0123456789");
	assert.equal(result.size, "12345");
});

test("verify_upload accepts missing ETag as a successful status check", async () => {
	const result = await verify_upload(URL_PUBLIC, {
		"fetch": async () => head_response({
			"headers": {
				"content-type":   "image/tiff",
				"content-length": "12345",
			},
		}),
	});

	assert.equal(result.ok, true);
	assert.equal(result.checksum, null);
	assert.equal(result.mimetype, "image/tiff");
	assert.equal(result.size, "12345");
});

test("HEAD 200 without ETag registers the file with a null checksum", async () => {
	const deps = fake_deps({
		"fetch": async () => head_response({
			"headers": {
				"content-type":   "image/tiff",
				"content-length": "12345",
			},
		}),
	});

	const path = await deps.run();

	assert.equal(path, PATH_PUBLIC);
	assert.equal(deps.warnings.length, 0);
	assert.equal(deps.posts.length, 1);
	assert.equal(deps.posts[0].table, "files");
	assert.deepEqual(deps.posts[0].options.payload, {
		"id":       "00000000-0000-0000-0000-000000000001",
		"mimetype": "image/tiff",
		"checksum": null,
		"size":     "12345",
	});
	assert.deepEqual(deps.flash_events.at(-1), {
		"type":    "success",
		"timeout": 3000,
		"message": "admin.upload.registered",
	});
});

test("register success posts the exposed ETag checksum and returns the public path", async () => {
	const deps = fake_deps({
		"fetch": async () => head_response({
			"headers": {
				"content-type":   "application/geo+json",
				"content-length": "987",
				"etag":           '"0123456789abcdef"',
			},
		}),
	});

	const path = await deps.run(`${URL_PUBLIC}?token=ignored`);

	assert.equal(path, PATH_PUBLIC);
	assert.equal(deps.warnings.length, 0);
	assert.equal(deps.posts.length, 1);
	assert.deepEqual(deps.posts[0].options.payload, {
		"id":       "00000000-0000-0000-0000-000000000001",
		"mimetype": "application/geo+json",
		"checksum": "0123456789abcdef",
		"size":     "987",
	});
	assert.deepEqual(deps.flash_events.at(-1), {
		"type":    "success",
		"timeout": 3000,
		"message": "admin.upload.registered",
	});
});

test("HEAD network error warns, skips registration and keeps the URL", async () => {
	const deps = fake_deps({
		"fetch": async () => {
			throw new TypeError("Failed to fetch");
		},
	});

	const result = await deps.run();

	assert.equal(result.href, URL_PUBLIC);
	assert.equal(deps.posts.length, 0);
	assert.equal(deps.warnings.length, 1);
	assert.deepEqual(deps.flash_events.at(-1), {
		"type":    "warn",
		"title":   "admin.upload.verification_failed_title",
		"message": "admin.upload.verification_unreachable_message",
	});
});

test("HEAD non-200 status warns distinctly and skips registration", async () => {
	const deps = fake_deps({
		"fetch": async () => head_response({ "status": 404 }),
	});

	const result = await deps.run();

	assert.equal(result.href, URL_PUBLIC);
	assert.equal(deps.posts.length, 0);
	assert.equal(deps.warnings.length, 1);
	assert.deepEqual(deps.flash_events.at(-1), {
		"type":    "warn",
		"title":   "admin.upload.verification_failed_title",
		"message": "admin.upload.verification_status_message",
	});
});

test("successful verification without file tracking returns the public path", async () => {
	const deps = fake_deps({
		"storage_track_files": false,
		"fetch":               async () => head_response({
			"headers": { "content-type": "image/tiff" },
		}),
	});

	const path = await deps.run();

	assert.equal(path, PATH_PUBLIC);
	assert.equal(deps.posts.length, 0);
	assert.equal(deps.warnings.length, 0);
	assert.deepEqual(deps.flash_events.at(-1), { "clear": true });
});
