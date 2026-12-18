import { test } from "node:test";
import assert from "node:assert/strict";

import {
	MIN_CHECK_INTERVAL,
	banner_action,
	banner_locale,
	banner_strings,
	fetch_version,
	should_check,
	version_info,
} from "../../common/assets/javascripts/version-watch.js";

test("version_info reads a non-empty string tag and a boolean force", () => {
	assert.deepEqual(version_info({ "tag": "abc123" }), { "tag": "abc123", "force": false });
	assert.deepEqual(version_info({ "tag": "abc123", "force": true }), { "tag": "abc123", "force": true });
	assert.deepEqual(version_info({ "tag": "abc123", "force": "true" }), { "tag": "abc123", "force": false });
	assert.equal(version_info({ "tag": "" }), null);
	assert.equal(version_info({ "tag": 42 }), null);
	assert.equal(version_info({}), null);
	assert.equal(version_info(null), null);
	assert.equal(version_info("abc123"), null);
});

test("should_check throttles checks to one per minute", () => {
	assert.equal(should_check(null, 1000), true);
	assert.equal(should_check(1000, 1000 + MIN_CHECK_INTERVAL - 1), false);
	assert.equal(should_check(1000, 1000 + MIN_CHECK_INTERVAL), true);
	assert.equal(should_check(1000, 1000 + MIN_CHECK_INTERVAL * 2), true);
});

test("banner_action ignores failures, hides unchanged tags and reloads only when forced", () => {
	const one = { "tag": "one", "force": false };
	const two = { "tag": "two", "force": false };
	const forced = { "tag": "two", "force": true };
	assert.equal(banner_action(one, one), "hide");
	assert.equal(banner_action(one, { "tag": "one", "force": true }), "hide");
	assert.equal(banner_action(one, two), "show");
	assert.equal(banner_action(one, forced), "reload");
	assert.equal(banner_action(one, null), "ignore");
	assert.equal(banner_action(null, two), "ignore");
});

test("banner_locale prefers the stored locale then the browser language", () => {
	assert.equal(banner_locale("fr-FR", "en-US"), "fr");
	assert.equal(banner_locale("ZH_cn", "en-US"), "zh");
	assert.equal(banner_locale(null, "zh-CN"), "zh");
	assert.equal(banner_locale("de-DE", "fr-CA"), "fr");
	assert.equal(banner_locale("de-DE", "ru"), "en");
	assert.equal(banner_locale(null, undefined), "en");
});

test("banner_strings carries the message, reload and dismiss labels", () => {
	assert.deepEqual(banner_strings("en", "fr"), {
		"message": "A new version of Energy Access Explorer is available.",
		"reload": "Reload",
		"dismiss": "Dismiss",
	});
	assert.deepEqual(banner_strings("fr-CA", "en"), {
		"message": "Une nouvelle version d'Energy Access Explorer est disponible.",
		"reload": "Recharger",
		"dismiss": "Fermer",
	});
	assert.deepEqual(banner_strings(null, "zh-CN"), {
		"message": "Energy Access Explorer 有新版本可用。",
		"reload": "重新加载",
		"dismiss": "关闭",
	});
});

test("fetch_version requests with no-store and ignores failures", async () => {
	let init;
	const version = await fetch_version(async (_url, options) => {
		init = options;
		return Response.json({ "tag": "fresh", "force": true });
	}, "/tool/version.json");
	assert.deepEqual(version, { "tag": "fresh", "force": true });
	assert.deepEqual(init, { "cache": "no-store" });

	assert.equal(await fetch_version(async () => new Response("missing", { "status": 404 }), "/x"), null);
	assert.equal(await fetch_version(async () => new Response("not json"), "/x"), null);
	assert.equal(await fetch_version(async () => Response.json({}), "/x"), null);
	assert.equal(await fetch_version(async () => { throw new TypeError("offline"); }, "/x"), null);
});
