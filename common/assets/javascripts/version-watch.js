// Watches the app's version.json and offers a reload when the deployed build
// changes, or reloads at once when the deployed build asks to. Missing or
// unreadable version files leave the watch inert.

export const BANNER_ID = "version-watch-banner";
export const MIN_CHECK_INTERVAL = 60_000;
export const CHECK_INTERVAL = 10 * 60_000;

const STRINGS = {
	"en": {
		"message": "A new version of Energy Access Explorer is available.",
		"reload": "Reload",
		"dismiss": "Dismiss",
	},
	"fr": {
		"message": "Une nouvelle version d'Energy Access Explorer est disponible.",
		"reload": "Recharger",
		"dismiss": "Fermer",
	},
	"zh": {
		"message": "Energy Access Explorer 有新版本可用。",
		"reload": "重新加载",
		"dismiss": "关闭",
	},
};

export function version_info(value) {
	if (!value || typeof value !== "object") return null;
	const tag = value.tag;
	if (typeof tag !== "string" || tag.length === 0) return null;
	return { "tag": tag, "force": value.force === true };
}

export function should_check(last_check, now, interval = MIN_CHECK_INTERVAL) {
	return last_check == null || now - last_check >= interval;
}

export function banner_action(baseline, current) {
	if (baseline == null || current == null) return "ignore";
	if (current.tag === baseline.tag) return "hide";
	return current.force ? "reload" : "show";
}

export function banner_locale(stored, browser) {
	return normalize_locale(stored) || normalize_locale(browser) || "en";
}

export function banner_strings(stored, browser) {
	return STRINGS[banner_locale(stored, browser)];
}

function normalize_locale(code) {
	if (!code) return null;
	const base = String(code).toLowerCase().split("-")[0].split("_")[0];
	return Object.hasOwn(STRINGS, base) ? base : null;
}

export async function fetch_version(fetch_fn, url) {
	try {
		const response = await fetch_fn(url, { "cache": "no-store" });
		if (!response.ok) return null;
		return version_info(await response.json());
	} catch (_) {
		return null;
	}
}

function stored_locale() {
	try {
		return localStorage.getItem("locale");
	} catch (_) {
		return null;
	}
}

function create_banner() {
	const strings = banner_strings(stored_locale(), navigator.language);
	const banner = document.createElement("div");
	banner.id = BANNER_ID;
	banner.setAttribute("role", "status");

	const message = document.createElement("span");
	message.textContent = strings.message;

	const reload = document.createElement("button");
	reload.type = "button";
	reload.className = "version-watch-reload";
	reload.textContent = strings.reload;
	reload.addEventListener("click", () => location.reload());

	const dismiss = document.createElement("button");
	dismiss.type = "button";
	dismiss.className = "version-watch-dismiss";
	dismiss.setAttribute("aria-label", strings.dismiss);
	dismiss.textContent = "\u00d7";
	dismiss.addEventListener("click", () => banner.remove());

	banner.append(message, reload, dismiss);
	return banner;
}

async function start() {
	const script = document.querySelector("script[data-version-url]");
	const url = script?.dataset.versionUrl;
	if (!url) return;

	const baseline = await fetch_version(fetch, url);
	if (baseline === null) return;

	let last_check = Date.now();
	let checking = false;

	const show = () => {
		if (!document.getElementById(BANNER_ID))
			document.body.append(create_banner());
	};
	const hide = () => {
		document.getElementById(BANNER_ID)?.remove();
	};

	const check = async () => {
		const now = Date.now();
		if (checking || !should_check(last_check, now)) return;
		last_check = now;
		checking = true;
		try {
			const version = await fetch_version(fetch, url);
			const action = banner_action(baseline, version);
			if (action === "reload") location.reload();
			else if (action === "show") show();
			else if (action === "hide") hide();
		} finally {
			checking = false;
		}
	};

	document.addEventListener("visibilitychange", () => {
		if (document.visibilityState === "visible") check();
	});
	window.addEventListener("focus", check);
	setInterval(check, CHECK_INTERVAL);
}

if (typeof document !== "undefined") start();
