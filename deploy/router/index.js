// Routes every request to the Worker that owns its path prefix. The apps are
// built for these prefixes, so nothing is rewritten on the way through.
export default {
  async fetch(request, env) {
    const { pathname } = new URL(request.url);

    if (pathname === "/common" || pathname.startsWith("/common/")) {
      return env.COMMON.fetch(request);
    }

    if (pathname === "/tool" || pathname.startsWith("/tool/")) {
      return env.TOOL.fetch(request);
    }

    if (pathname === "/admin" || pathname.startsWith("/admin/")) {
      return env.ADMIN.fetch(request);
    }

    return env.WEBSITE.fetch(request);
  },
};
