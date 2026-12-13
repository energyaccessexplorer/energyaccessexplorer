import { set_password, verify, error_message, store } from './supabase.js';

// Emailed links land here with a token_hash. A GoTrue /verify redirect
// (older emails) lands with the session itself, or with error_description.
const hash = new URLSearchParams(location.hash.slice(1));

export const type = hash.get('type');

function fail(form, message) {
	const p = form.parentElement.querySelector('p.error');
	p.innerText = message;
	p.style.display = '';

	form.querySelectorAll('[disabled]').forEach(e => e.removeAttribute('disabled'));
};

// Resolves to { token } or { error }, or {} when the page has no link.
// Mail scanners (Outlook's Safe Links) open links on delivery, so the
// one-time token is spent only by a click on #verify-link, which they never make.
export function session() {
	const access_token = hash.get('access_token');
	const token_hash = hash.get('token_hash');
	const error = hash.get('error_description');

	if (access_token) {
		store({
			access_token,
			"refresh_token": hash.get('refresh_token'),
		});
		return Promise.resolve({ "token": access_token });
	}
	if (error) return Promise.resolve({ error });
	if (!token_hash) return Promise.resolve({});

	const section = document.querySelector('#verify-link');
	section.style.display = 'block';

	return new Promise(resolve => {
		section.querySelector('form').onsubmit = async function(e) {
			e.preventDefault();

			this.querySelector('[type=submit]').setAttribute('disabled', '');

			const r = await verify(type, token_hash);

			history.replaceState(null, '', location.pathname + location.search);
			section.remove();

			if (r.ok) store(r.body);
			resolve(r.ok ? { "token": r.body.access_token } : { "error": error_message(r) });
		};
	});
};

export function status(r) {
	if (!r.ok) return fail(this, error_message(r));

	this.parentElement.querySelector('p.error').style.display = 'none';
	this.parentElement.querySelector('p.status').style.display = '';
	this.remove();
};

export function reset_password_form(token) {
	document.querySelector('#reset-password-request')?.remove();

	const section = document.querySelector('#reset-password');
	section.style.display = 'block';

	section.querySelector('form').onsubmit = async function(e) {
		e.preventDefault();

		const pi = this.querySelector('[name=password]');
		const ci = this.querySelector('[name=password_confirmation]');

		if (pi.value !== ci.value) return fail(this, "Passwords do not match");

		pi.setAttribute('disabled', '');
		ci.setAttribute('disabled', '');
		this.querySelector('[type=submit]').setAttribute('disabled', '');

		status.call(this, await set_password(token, pi.value));
	};
};
