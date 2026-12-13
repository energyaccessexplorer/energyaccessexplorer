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

const owns = (pathname, prefix) => pathname === prefix || pathname.startsWith(prefix + "/");

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const { pathname } = url;

    const moved = MOVED[pathname.replace(/\/$/, "")];
    if (moved && pathname !== moved) {
      return Response.redirect(new URL(moved + url.search, url), 301);
    }

    if (owns(pathname, "/common")) return env.COMMON.fetch(request);
    if (owns(pathname, "/login")) return env.LOGIN.fetch(request);
    if (owns(pathname, "/tool")) return env.TOOL.fetch(request);
    if (owns(pathname, "/admin")) return env.ADMIN.fetch(request);

    return env.WEBSITE.fetch(request);
  },
};
