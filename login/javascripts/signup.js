import selectlist from "/common/assets/lib/selectlist.js";

import { signup, error_message } from "./supabase.js";

(async function() {
	const world = window.SUPABASE.world || "https://world.energyaccessexplorer.org";
	const url = new URL(location);

	const fields = [{
		n: "first_name",
		h: "First Name",
		t: "text",
		r: true
	}, {
		n: "last_name",
		h: "Last Name",
		t: "text",
		r: true
	}, {
		n: "email",
		h: "Email",
		t: "email",
		r: true
	}, {
		n: "organization",
		h: "Organization",
		t: "text",
		r: true
	}, {
		n: "job_title",
		h: "Job Title",
		t: "text",
		r: false
	}, {
		n: "areas_of_interest",
		h: "Areas of Interest",
		t: "text",
		o: ["Strategic Energy Planning", "Market Intelligence", "Investment for Impact", "Education", "Health", "Agriculture", "Clean Cooking", "Other"],
		r: true
	}, {
		n: "gender",
		h: "Gender",
		t: "select",
		o: ["Female", "Male", "Other", "Prefer not to answer"],
		r: false
	}, {
		n: "city",
		h: "City",
		t: "text",
		r: false
	}];

	const data = {
		jsondata: {},
	};

	const form = document.createElement('form');

	for (const f of fields) {
		let i;

		switch (f.t) {
		case 'select': {
			i = document.createElement('select')

			const s = document.createElement('option');
			s.setAttribute('disabled', '');
			s.setAttribute('selected', '');
			s.innerText = f.h;
			i.append(s)

			for (const o of f.o) {
				const e = document.createElement('option');
				e.value = o;
				e.innerText = o;

				i.append(e)
			}

			break;
		}

		default:
			i = document.createElement('input');
			i.type = f.t;

			if (f.o?.length) {
				i.setAttribute('list', 'datalist-' + f.n);
				i.setAttribute('autocomplete', 'off');

				const list = document.createElement('datalist');
				list.id = 'datalist-' + f.n;

				for (const o of f.o) {
					const e = document.createElement('option');
					e.value = o;
					e.innerText = o;

					list.append(e)
				}

				document.body.append(list);
			}

			break;
		}

		i.name = f.n;
		i.placeholder = f.h;

		if (f.r) i.setAttribute('required', '');

		if (i.name === 'areas_of_interest') {
			function change(e) {
				let d = "";

				if (this.value === "") {
					if (this.remove_button) this.remove_button.remove();
					this.remove();
					return;
				} else if (this.once) {
					return;
				} else {
					this.once = true;

					d = document.createElement('button');
					d.setAttribute('type', 'button');
					d.innerHTML = "&times;";
					d.className = "remove";
					d.onclick = e => {
						e.preventDefault();

						d.remove();
						this.remove();

						return false;
					};

					this.remove_button = d;
				}

				const x = this.cloneNode();
				x.value = "";
				x.setAttribute('placeholder', i.getAttribute('placeholder') + " (optional)");
				x.removeAttribute('required');
				x.onchange = change;

				this.insertAdjacentElement('afterend', x);
				this.insertAdjacentElement('afterend', d);

				x.focus();
			};

			i.onchange = change;
		}

		form.append(i);
	}

	const typeselect = document.createElement('select');
	typeselect.setAttribute('name', 'subscribe-type');

	const typeoptions = {
		"": "Select a registration type",
		"both": "User account and Mailing list",
		"mailing": "Mailing list",
		"account": "User account",
	};

	const os = Object.keys(typeoptions).map(k => {
		const o = document.createElement('option')
		o.innerText = typeoptions[k];
		o.setAttribute('value', k);

		return o;
	});

	os[0].setAttribute('disabled', '');
	os[0].setAttribute('selected', '');

	typeselect.append(...os);
	typeselect.setAttribute('required', '');

	const sel = url.searchParams.get('select');
	if (typeoptions[sel]) typeselect.value = sel;

	form.prepend(typeselect);

	// Every registration creates a Supabase Auth account, so a password is
	// always part of it; the mailing-list choice travels in the account's
	// metadata, which becomes public.users.about.
	const passwords = ['password', 'password_confirmation'].map(n => {
		const i = document.createElement('input');
		i.type = 'password';
		i.name = n;
		i.placeholder = (n === 'password') ? 'Password' : 'Confirm password';
		i.setAttribute('autocomplete', 'new-password');
		i.setAttribute('required', '');

		form.append(i);

		return i;
	});

	fetch(world + '/countries?select=name', { "headers": { "apikey": window.SUPABASE.key } })
		.then(r => r.json())
		.then(countries => {
			const dict = [];
			for (const c of countries) {
				const n = c['name'];
				dict[n] = n;
			}

			const csl = new selectlist(`countries-select`, dict);
			csl.input.setAttribute('name', 'country');
			csl.input.setAttribute('placeholder', 'Country');
			csl.input.setAttribute('required', '');

			form.append(csl.el);
		})
		.then(_ => {
			const submit = document.createElement('button');
			submit.type = 'submit';
			submit.innerText = "Submit";

			form.append(submit);
		});

	form.onsubmit = async function(e) {
		e.preventDefault();

		if (passwords[0].value !== passwords[1].value) {
			const p = document.createElement('p');
			p.className = 'warn';
			p.innerText = "The two passwords are not the same.";

			document.querySelector('section').append(p);

			return;
		}

		for (const i of form.querySelectorAll('input,button,select'))
			i.setAttribute('disabled', '');

		data['email'] = form.querySelector(`input[name=email]`).value;

		for (const f of fields) {
			if (f.n === 'areas_of_interest') continue;

			const v = form.querySelector(`[name=${f.n}]`).value;

			data['jsondata'][f.n] = v.replace("'", '’');
		}

		data['jsondata']['areas_of_interest'] = (function() {
			const r = [];

			for (const e of form.querySelectorAll(`[name="areas_of_interest"]`))
				if (e.value !== "") r.push(e.value);

			return [...new Set(r)];
		})();

		data['jsondata']['country'] = form.querySelector(`input[name=country]`).value;

		data['jsondata']['account'] = ['both', 'account'].includes(typeselect.value);
		data['jsondata']['mailing'] = ['both', 'mailing'].includes(typeselect.value);

		const r = await signup(data['email'], passwords[0].value, data['jsondata']);

		const p = document.createElement('p');
		p.className = r.ok ? 'status' : 'warn';
		p.innerText = !r.ok ? error_message(r)
			: (r.body.access_token ? "Account created. You can log in now."
			                       : "We sent you an email to confirm your account.");

		document.querySelector('section').append(p);
	};

	document.querySelector('main section').append(form);
})();
