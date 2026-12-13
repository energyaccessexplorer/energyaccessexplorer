// Supabase Auth over REST. There is no npm dependency graph here, so this
// module is the only place that knows GoTrue's endpoint shapes and the
// localStorage keys the tool reads the session back from.

const BASE = window.SUPABASE.url;
const KEY = window.SUPABASE.key;

export const ACCESS_KEY = 'token';
export const REFRESH_KEY = 'refresh_token';

let pending = null;

export function headers(token) {
	const h = {
		"apikey":       KEY,
		"Content-Type": 'application/json',
	};

	if (token) h['Authorization'] = `Bearer ${token}`;

	return h;
};

export function call(path, options = {}) {
	const {method = 'POST', body, token} = options;

	return fetch(`${BASE}/auth/v1${path}`, {
		"method":  method,
		"headers": headers(token),
		"body":    (body === undefined) ? undefined : JSON.stringify(body),
	})
		.then(async r => ({
			"ok":     r.ok,
			"status": r.status,
			"body":   await r.json().catch(_ => ({})),
		}))
		.catch(err => ({
			"ok":     false,
			"status": 0,
			"body":   { "message": String(err) },
		}));
};

export function error_message(r) {
	const b = r.body || {};

	return b.msg || b.error_description || b.message || b.error || `Status code: ${r.status}`;
};

export function store(session) {
	if (session.access_token) localStorage.setItem(ACCESS_KEY, session.access_token);
	if (session.refresh_token) localStorage.setItem(REFRESH_KEY, session.refresh_token);
};

export function clear() {
	localStorage.removeItem(ACCESS_KEY);
	localStorage.removeItem(REFRESH_KEY);
	window.dispatchEvent(new Event('session-cleared'));
};

// Auth writes its emails in user_metadata.locale, so the account follows the
// language the site is read in.
function locale_data() {
	return window.LOCALE ? { "locale": window.LOCALE } : {};
};

function remember_locale(session) {
	const data = locale_data();

	if (!data.locale || session.user?.user_metadata?.locale === data.locale)
		return Promise.resolve(null);

	return save_locale(data.locale);
};

export function signin(email, password) {
	return call('/token?grant_type=password', { "body": { email, password } })
		.then(async r => {
			if (r.ok) {
				store(r.body);
				await remember_locale(r.body);
			}

			return r;
		});
};

// GoTrue rotates the refresh token on use, so concurrent grants have to share
// one request: the second would present a token the first already spent.
export function renew() {
	const rt = localStorage.getItem(REFRESH_KEY);

	if (!rt) return Promise.resolve({ "ok": false, "status": 0, "body": {} });

	if (!pending)
		pending = call('/token?grant_type=refresh_token', { "body": { "refresh_token": rt } })
			.then(r => {
				if (r.ok) store(r.body);
				else clear();

				return r;
			})
			.finally(_ => { pending = null; });

	return pending;
};

export function save_locale(locale) {
	const token = localStorage.getItem(ACCESS_KEY);

	if (!token) return Promise.resolve(null);

	const put = t => call('/user', { "method": 'PUT', "body": { "data": { locale } }, "token": t });

	// Auth answers an expired token with 403 bad_jwt.
	return put(token)
		.then(r => r.body.error_code !== 'bad_jwt' ? r : renew().then(n => n.ok ? put(n.body.access_token) : n));
};

export function signout() {
	const t = localStorage.getItem(ACCESS_KEY);

	clear();

	if (!t) return Promise.resolve(null);

	return call('/logout', { "token": t });
};

export function signup(email, password, data) {
	const to = encodeURIComponent(location.origin + '/login/email-confirmation/');

	return call(`/signup?redirect_to=${to}`, { "body": { email, password, "data": { ...data, ...locale_data() } } });
};

export function recover(email) {
	const to = encodeURIComponent(location.href.split(/[?#]/)[0]);

	return call(`/recover?redirect_to=${to}`, { "body": { email } });
};

export function verify(type, token_hash) {
	return call('/verify', { "body": { type, token_hash } });
};

export function set_password(token, password) {
	return call('/user', { "method": 'PUT', "body": { password, "data": locale_data() }, token });
};
