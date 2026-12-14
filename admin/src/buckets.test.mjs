// The bucket routing admin uses: a country the environment routes to a bucket
// of its own goes there, every other geography to the default bucket.
// buckets.js is browser ESM; node loads it from a data URL so it parses as a
// module here.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const source = readFileSync(new URL("./buckets.js", import.meta.url), "utf8");
const { bucket_for_root, country_bucket } = await import("data:text/javascript," + encodeURIComponent(source));

const INDIA = "7d10f6b0-32b1-4803-b202-4c4325cc4d83";
const KENYA = "b1e5fbc0-9a90-4f3e-8b28-6c1a9d0e5f77";

const config = {
	"upload_bucket_default":     "world",
	"upload_bucket_geographies": { [INDIA]: "india" },
};

// The country the environment routes has a bucket of its own.
assert.equal(bucket_for_root(INDIA, config), "india");
assert.equal(country_bucket(INDIA, config), "india");

// Everything else — another country, a subgeography with no root — takes the
// default bucket and no platform of its own.
assert.equal(bucket_for_root(KENYA, config), "world");
assert.equal(bucket_for_root(undefined, config), "world");
assert.equal(country_bucket(KENYA, config), null);
assert.equal(country_bucket(undefined, config), null);

// A checkout with no routing configured sends everything to the default.
const unrouted = { "upload_bucket_default": "world", "upload_bucket_geographies": {} };
assert.equal(bucket_for_root(INDIA, unrouted), "world");
assert.equal(country_bucket(INDIA, unrouted), null);

// The default's name is the environment's to give.
const other = { "upload_bucket_default": "global", "upload_bucket_geographies": {} };
assert.equal(bucket_for_root(KENYA, other), "global");

console.log("buckets.test: ok");
