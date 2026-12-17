// Serves the static common assets and adds CORS headers only for the
// allowlisted origins, so a page on another origin can import modules and load
// fonts from here. No wildcard: any other origin gets the asset response as is.

const DEFAULT_ORIGINS = ["https://www.energyaccessexplorer.org"];

const allowedOrigins = (env) => {
  const value = env?.CORS_ORIGINS;
  if (Array.isArray(value)) return value;
  if (typeof value === "string") {
    try {
      const parsed = JSON.parse(value);
      return Array.isArray(parsed) ? parsed : [];
    } catch {
      return [];
    }
  }
  return DEFAULT_ORIGINS;
};

const addVary = (headers) => {
  const vary = headers.get("Vary");
  if (!vary) headers.set("Vary", "Origin");
  else if (!vary.split(",").some((value) => value.trim().toLowerCase() === "origin")) {
    headers.append("Vary", "Origin");
  }
};

export default {
  async fetch(request, env) {
    const response = await env.ASSETS.fetch(request);
    const origin = request.headers.get("Origin");
    if (!origin || !allowedOrigins(env).includes(origin)) return response;
    const headers = new Headers(response.headers);
    headers.set("Access-Control-Allow-Origin", origin);
    addVary(headers);
    return new Response(response.body, {
      status: response.status,
      statusText: response.statusText,
      headers,
    });
  },
};
