// Talks to Supabase Auth's recovery flow. The emailed link carries a
// token_hash in the URL fragment (#token_hash=...&type=recovery), which is
// what decides between asking for an email and asking for a new password.
import { recover } from './supabase.js';

import {
	type,
	session,
	reset_password_form,
	status,
} from './password-form.js';

function request(error) {
	const url = new URL(location);
	const email = url.searchParams.get('email');

	document.querySelector('#reset-password').remove();
	document.querySelector('#reset-password-request').style.display = 'block';
	document.querySelector('#reset-password-request form').onsubmit = function(e) {
		e.preventDefault();

		const ei = this.querySelector('[name=email]');
		ei.setAttribute('disabled', '');

		const bi = this.querySelector('[type=submit]');
		bi.setAttribute('disabled', '');

		recover(ei.value).then(r => status.call(this, r));
	};

	if (error)
		document.querySelector('#message').innerText = `${error}. Enter your email to get a new link`;

	if (email) {
		document.querySelector('[name=email]').value = email;

		document.querySelector('#message').innerText = "We will send you an email to reset your password";
		document.querySelector('#reset-password-request').querySelector('input').setAttribute('disabled', '');
	}
};

const { token, error } = await session();

if (token && type === 'recovery') reset_password_form(token);
else request(error);
