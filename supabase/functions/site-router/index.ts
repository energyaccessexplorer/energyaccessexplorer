// Feature-branch preview router for website/tool/admin, served out of
// Supabase Storage. URL shape: /<branch>/<project?>/<...path>.

// SUPABASE_URL is auto-injected by the platform; SUPABASE_* is a reserved
// prefix so the bucket name is set as a plain custom secret instead.
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const BUCKET = Deno.env.get("STAGING_BUCKET")!;

// tool/admin are SPAs and need unknown paths falling back to index.html.
const SPA_PROJECTS = new Set(["tool", "admin"]);

const CONTENT_TYPES: Record<string, string> = {
  html: "text/html; charset=utf-8",
  js: "application/javascript",
  css: "text/css",
  json: "application/json",
  svg: "image/svg+xml",
  png: "image/png",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  ico: "image/x-icon",
  woff: "font/woff",
  woff2: "font/woff2",
  ttf: "font/ttf",
};

function contentTypeFor(path: string): string {
  const ext = path.split(".").pop()?.toLowerCase() ?? "";
  return CONTENT_TYPES[ext] ?? "application/octet-stream";
}

function storageObjectUrl(objectPath: string): string {
  return `${SUPABASE_URL}/storage/v1/object/public/${BUCKET}/${objectPath}`;
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  // The gateway strips /functions/v1/ before invoking us, leaving
  // /site-router/<branch>/<project?>/<...rest>.
  const segments = url.pathname
    .replace(/^\/site-router\/?/, "")
    .split("/")
    .filter(Boolean);

  if (segments.length < 1) {
    return new Response("Not found: missing branch in path", { status: 404 });
  }

  const branch = segments[0];

  // Missing/unrecognized project segment -> website, served from branch root.
  const isProjectPreview = segments[1] === "tool" || segments[1] === "admin";
  const project = isProjectPreview ? segments[1] : "website";
  const rest = segments.slice(isProjectPreview ? 2 : 1);

  let objectPath = [branch, project, ...rest].join("/");

  if (objectPath.endsWith("/") || rest.length === 0) {
    objectPath = objectPath.replace(/\/$/, "") + "/index.html";
  }

  let upstream = await fetch(storageObjectUrl(objectPath));

  // Directory-style URLs (/about/, /password-reset/) serve their index document.
  if (!upstream.ok && !rest.at(-1)?.includes(".")) {
    upstream = await fetch(storageObjectUrl(`${objectPath}/index.html`));
  }

  // SPA fallback: unknown extensionless path in tool/admin -> index.html.
  if (!upstream.ok && SPA_PROJECTS.has(project) && !rest.at(-1)?.includes(".")) {
    const fallbackPath = `${branch}/${project}/index.html`;
    upstream = await fetch(storageObjectUrl(fallbackPath));
  }

  if (!upstream.ok) {
    return new Response("Not found", { status: 404 });
  }

  return new Response(upstream.body, {
    status: 200,
    headers: { "content-type": contentTypeFor(objectPath) },
  });
});
