// worker.js is Worker ESM; node loads it from a data URL so it parses as a
// module here.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

const source = readFileSync(new URL("./worker.js", import.meta.url), "utf8");
const { default: worker } = await import("data:text/javascript," + encodeURIComponent(source));

const LEGACY = "https://www.energyaccessexplorer.org";
const PATH = "/common/assets/javascripts/nav.js";

const env = (origins) => ({
  CORS_ORIGINS: origins,
  ASSETS: {
    fetch: async (request) =>
      new Response("asset:" + new URL(request.url).pathname, {
        status: 200,
        headers: {
          "Content-Type": "text/javascript",
          "Cache-Control": "max-age=60",
          Vary: "Accept-Encoding",
        },
      }),
  },
});

const call = (headers, origins = [LEGACY]) =>
  worker.fetch(new Request("https://eae.example" + PATH, { headers }), env(origins));

test("allowlisted origin gets ACAO and Vary and keeps the asset intact", async () => {
  const response = await call({ Origin: LEGACY });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("access-control-allow-origin"), LEGACY);
  assert.equal(response.headers.get("vary"), "Accept-Encoding, Origin");
  assert.equal(response.headers.get("cache-control"), "max-age=60");
  assert.equal(await response.text(), "asset:" + PATH);
});

test("non-allowlisted origin gets neither header", async () => {
  const response = await call({ Origin: "https://elsewhere.example" });
  assert.equal(response.headers.get("access-control-allow-origin"), null);
  assert.equal(response.headers.get("vary"), "Accept-Encoding");
});

test("absent Origin gets neither header", async () => {
  const response = await call({});
  assert.equal(response.headers.get("access-control-allow-origin"), null);
  assert.equal(response.headers.get("vary"), "Accept-Encoding");
});

test("the default allowlist is only the legacy origin", async () => {
  const response = await worker.fetch(new Request("https://eae.example" + PATH), {
    ...env(undefined),
    CORS_ORIGINS: undefined,
  });
  assert.equal(response.headers.get("access-control-allow-origin"), null);

  const legacy = await worker.fetch(
    new Request("https://eae.example" + PATH, { headers: { Origin: LEGACY } }),
    { ...env(undefined), CORS_ORIGINS: undefined },
  );
  assert.equal(legacy.headers.get("access-control-allow-origin"), LEGACY);
});
