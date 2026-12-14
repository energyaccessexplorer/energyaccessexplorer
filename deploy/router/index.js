// Routes every request to the Worker that owns its path prefix. The apps are
// built for these prefixes, so nothing is rewritten on the way through.

// The account pages' former website paths, still named by bookmarks and by
// emails already sent; browsers keep the #token_hash fragment across the 301.
const MOVED = {
  "/login": "/login/",
  "/subscribe": "/login/signup/",
  "/password-reset": "/login/password-reset/",
  "/email-confirmation": "/login/email-confirmation/",
};

// paver and departer run on Fly, a different origin, and nothing there answers
// CORS. The router is the site's only origin, so it carries them.
const PROXIED = ["/paver", "/departer"];

const owns = (pathname, prefix) => pathname === prefix || pathname.startsWith(prefix + "/");

// Streaming both ways, so an upload or a zip download is never buffered; the
// Origin header stays as the browser sent it, which is what paver checks a
// WebSocket's origin against.
const proxy = (request, origin) => {
  const url = new URL(request.url);
  const forwarded = new Request(origin + url.pathname + url.search, request);
  forwarded.headers.delete("host");
  return fetch(forwarded);
};

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const { pathname } = url;

    const moved = MOVED[pathname.replace(/\/$/, "")];
    if (moved && pathname !== moved) {
      return Response.redirect(new URL(moved + url.search, url), 301);
    }

    if (PROXIED.some((prefix) => owns(pathname, prefix))) {
      return proxy(request, env.WORKERS_ORIGIN);
    }

    if (owns(pathname, "/common")) return env.COMMON.fetch(request);
    if (owns(pathname, "/login")) return env.LOGIN.fetch(request);
    if (owns(pathname, "/tool")) return env.TOOL.fetch(request);
    if (owns(pathname, "/admin")) return env.ADMIN.fetch(request);

    return env.WEBSITE.fetch(request);
  },
};
