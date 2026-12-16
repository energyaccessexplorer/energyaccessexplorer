import { translations } from '../translations.js';

export const LOCALES = { "en": "English", "fr": "Français", "zh": "中文" };

let current_locale;
const warned = new Set();

function esc(value) {
	return String(value)
		.replace(/&/g, '&amp;')
		.replace(/</g, '&lt;')
		.replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;')
		.replace(/'/g, '&#x27;');
}

function interpolate(template, vars, escape) {
	return String(template).replace(/\{\{(\w+)\}\}/g, (_, name) => {
		const value = vars[name];
		if (value == null) return `{{${name}}}`;
		return escape ? esc(value) : String(value);
	});
}

export function locale() {
	if (current_locale) return current_locale;
	if (typeof location === 'undefined') return 'en';

	const requested = new URLSearchParams(location.search).get('lang');
	if (LOCALES[requested]) localStorage.setItem('locale', requested);

	current_locale = [
		requested,
		localStorage.getItem('locale'),
		navigator.language?.split('-')[0],
	].find(code => LOCALES[code]) ?? 'en';

	return current_locale;
}

function translate(key, vars, fallback, escape) {
	const entry = translations[key];
	const code = locale();
	let value = entry?.[code];

	if (value === undefined) {
		if (!warned.has(key)) {
			console.warn(!entry ? `Missing translation key: "${key}"` : `Missing "${code}" translation for key: "${key}"`);
			warned.add(key);
		}
		value = fallback ?? entry?.en ?? key;
	}

	return interpolate(value, vars, escape);
}

export function t(key, vars = {}, fallback) {
	return translate(key, vars, fallback, true);
}

// For plain-text targets (textContent, confirm(), alert()), which show entities verbatim.
export function t_text(key, vars = {}, fallback) {
	return translate(key, vars, fallback, false);
}

function select_all(root, selector) {
	const self = root.matches?.(selector) ? [root] : [];
	return [...self, ...root.querySelectorAll(selector)];
}

export function translate_node(root = document) {
	const code = locale();

	for (const el of select_all(root, '[data-t]'))
		el.textContent = t_text(el.dataset.t);

	for (const el of select_all(root, '[data-t-placeholder]'))
		el.placeholder = t_text(el.dataset.tPlaceholder);

	for (const el of select_all(root, '[data-t-title]'))
		el.setAttribute('title', t_text(el.dataset.tTitle));

	for (const el of select_all(root, '[data-t-html]'))
		el.innerHTML = t(el.dataset.tHtml);

	if (root === document) document.documentElement.lang = code;
}

function copy_schema(value) {
	if (Array.isArray(value)) return value.map(copy_schema);
	if (!value || typeof value !== 'object') return value;

	const copy = {};
	for (const [key, child] of Object.entries(value)) copy[key] = copy_schema(child);
	return copy;
}

function localize_properties(model_name, properties, path = []) {
	for (const [name, property] of Object.entries(properties)) {
		if (!property || typeof property !== 'object') continue;

		const property_path = [...path, name];
		const prefix = `admin.${model_name}.${property_path.join('.')}`;

		if (typeof property.label === 'string')
			property.label = t(`${prefix}.label`, {}, property.label);
		else if (property.label === undefined)
			property.label = t(`${prefix}.label`, {}, name);

		for (const attribute of ['hint', 'placeholder'])
			if (typeof property[attribute] === 'string')
				property[attribute] = t(`${prefix}.${attribute}`, {}, property[attribute]);

		if (!property.schema || typeof property.schema !== 'object') continue;

		if (property.type === 'array')
			localize_array_item(model_name, property.schema, [...property_path, '*']);
		else
			localize_properties(model_name, property.schema, property_path);
	}
}

function localize_array_item(model_name, item, path) {
	if (item.type === 'object' && item.schema)
		localize_properties(model_name, item.schema, path);
	else if (item.type === 'array' && item.schema)
		localize_array_item(model_name, item.schema, [...path, '*']);
}

export function localize_schema(model_name, schema) {
	const copy = copy_schema(schema);
	localize_properties(model_name, copy);
	return copy;
}

function has_unsaved_changes() {
	return Boolean(document.querySelector('input.changed, select.changed, textarea.changed'));
}

async function save_locale(code) {
	const config = window.dt?.config;
	if (!config?.supabase_url || !localStorage.getItem('token')) return;

	const put = token => fetch(`${config.supabase_url}/auth/v1/user`, {
		"method":  'PUT',
		"headers": {
			"Content-Type":  'application/json',
			"apikey":        config.supabase_anon_key,
			"Authorization": `Bearer ${token}`,
		},
		"body":      JSON.stringify({ "data": { "locale": code } }),
		"keepalive": true,
	});

	const response = await put(localStorage.getItem('token'));
	const body = await response.json().catch(_ => ({}));
	if (body.error_code !== 'bad_jwt') return;

	const refresh_token = localStorage.getItem('refresh_token');
	if (!refresh_token) return;

	const refreshed = await fetch(`${config.supabase_url}/auth/v1/token?grant_type=refresh_token`, {
		"method":  'POST',
		"headers": {
			"Content-Type": 'application/json',
			"apikey":       config.supabase_anon_key,
		},
		"body": JSON.stringify({ refresh_token }),
	}).then(r => r.ok ? r.json() : null);

	if (!refreshed) return;
	if (refreshed.access_token) localStorage.setItem('token', refreshed.access_token);
	if (refreshed.refresh_token) localStorage.setItem('refresh_token', refreshed.refresh_token);
	if (refreshed.access_token) await put(refreshed.access_token);
}

// A ?lang= left in the URL would win over the new choice on reload.
function reload_in(code) {
	const url = new URL(location.href);
	if (!url.searchParams.has('lang')) return location.reload();

	url.searchParams.set('lang', code);
	location.replace(url);
}

export function set_locale(code) {
	if (!LOCALES[code] || code === locale()) return false;
	if (has_unsaved_changes() && !window.confirm(t('admin.locale.unsaved_confirm'))) return false;

	localStorage.setItem('locale', code);
	current_locale = code;

	// A token refresh cut short by the reload would leave a rotated refresh token behind.
	const saved = save_locale(code).catch(error => console.warn('Could not save locale', error));
	const capped = new Promise(resolve => setTimeout(resolve, 3000));
	Promise.race([saved, capped]).then(_ => reload_in(code));

	return true;
}

export function init_locale_picker() {
	const picker = document.querySelector('#locale-picker');
	if (!picker) return;

	picker.querySelector('#locale-current').textContent = locale().toUpperCase();
	const dropdown = picker.querySelector('#locale-dropdown');
	dropdown.replaceChildren();

	for (const [code, label] of Object.entries(LOCALES)) {
		const item = document.createElement('a');
		item.href = '#';
		item.textContent = label;
		item.dataset.locale = code;
		if (code === locale()) item.classList.add('active');
		item.onclick = event => {
			event.preventDefault();
			set_locale(code);
		};
		dropdown.append(item);
	}
}

if (typeof window !== 'undefined') window.addEventListener('storage', event => {
	if (event.key !== 'locale' || !LOCALES[event.newValue] || event.newValue === locale()) return;
	if (has_unsaved_changes()) return;

	current_locale = event.newValue;
	reload_in(current_locale);
});
