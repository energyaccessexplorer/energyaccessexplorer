// Exercises the router the way the runtime calls it: the app Workers are stub
// service bindings, a stub global fetch stands in for the Fly origin, and the
// requests are the shapes a browser sends. Runs against a copy of index.js
// named router.mjs, which is what makes node parse it as a module.
import assert from "node:assert/strict";
import router from "./router.mjs";

const FLY = "https://eae-staging-workers.fly.dev";
const SITE = "https://eae-staging.energyaccessexplorer.workers.dev";

const service = (name) => ({
  fetch: async () => new Response(name, { status: 200 }),
});

const env = {
  WORKERS_ORIGIN: FLY,
  COMMON: service("common"),
  LOGIN: service("login"),
  TOOL: service("tool"),
  ADMIN: service("admin"),
  WEBSITE: service("website"),
};

const forwarded = [];
globalThis.fetch = async (request) => {
  forwarded.push(request);
  return new Response("fly", { status: 207, headers: { "x-fly": "1" } });
};

const call = (path, init) => router.fetch(new Request(SITE + path, init), env);
const source = async (path, init) => (await call(path, init)).text();
const proxyTo = async (path, init) => {
  forwarded.length = 0;
  const response = await call(path, init);
  assert.equal(forwarded.length, 1, path + " was not forwarded");
  return { request: forwarded[0], response };
};

// Both prefixes, with the path and query intact and the Fly host in front.
for (const path of ["/paver", "/paver/check?x=1", "/paver/socket?id=1", "/departer", "/departer/status/x", "/departer/builds/1.zip"]) {
  const { request } = await proxyTo(path);
  assert.equal(request.url, FLY + path, path + " went to " + request.url);
  assert.equal(new URL(request.url).host, new URL(FLY).host);
}

// A prefix is a whole path segment: the neighbours are the website's.
for (const path of ["/paverx", "/paverx/check", "/departer-foo", "/departer-foo/status"]) {
  forwarded.length = 0;
  assert.equal(await source(path), "website", path + " is not the website's");
  assert.equal(forwarded.length, 0, path + " was forwarded to Fly");
}

// Method, body, Authorization and the browser's Origin survive; the site's
// Host does not, or the Fly app would answer for the wrong host.
{
  const { request, response } = await proxyTo("/paver/check?x=1", {
    method: "POST",
    body: '{"routine":1}',
    headers: { Authorization: "Bearer token", Origin: SITE, Host: new URL(SITE).host, "Content-Type": "application/json" },
  });
  assert.equal(request.method, "POST");
  assert.equal(await new Response(request.body).text(), '{"routine":1}');
  assert.equal(request.headers.get("authorization"), "Bearer token");
  assert.equal(request.headers.get("origin"), SITE);
  assert.equal(request.headers.get("host"), null);
  assert.equal(request.headers.get("content-type"), "application/json");
  assert.equal(typeof request.body?.getReader, "function", "the body was buffered");

  // Status, headers and body come back as the Fly app sent them.
  assert.equal(response.status, 207);
  assert.equal(response.headers.get("x-fly"), "1");
  assert.equal(await response.text(), "fly");
}

// Paver's progress socket: the upgrade request is forwarded as such.
{
  const { request } = await proxyTo("/paver/socket?id=abc", {
    headers: { Upgrade: "websocket", Connection: "Upgrade" },
  });
  assert.equal(request.headers.get("upgrade"), "websocket");
  assert.equal(request.url, FLY + "/paver/socket?id=abc");
}

// Everything else routes where it did.
assert.equal((await call("/password-reset")).status, 301);
assert.equal((await call("/password-reset?token=abc")).headers.get("location"), SITE + "/login/password-reset/?token=abc");
assert.equal((await call("/login")).headers.get("location"), SITE + "/login/");
assert.equal((await call("/subscribe")).headers.get("location"), SITE + "/login/signup/");
assert.equal((await call("/email-confirmation")).headers.get("location"), SITE + "/login/email-confirmation/");

for (const [path, worker] of [
  ["/common", "common"],
  ["/common/manifest.json", "common"],
  ["/login/", "login"],
  ["/login/signup/", "login"],
  ["/tool", "tool"],
  ["/tool/s/", "tool"],
  ["/admin", "admin"],
  ["/admin/", "admin"],
  ["/", "website"],
  ["/about", "website"],
]) {
  assert.equal(await source(path), worker, path + " is not " + worker);
}

console.log("router: ok");
