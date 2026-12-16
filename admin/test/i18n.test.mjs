import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';

const source = fs.readFileSync(new URL('../src/i18n.js', import.meta.url), 'utf8');
let module_id = 0;

async function load_i18n({ locale = 'en', search = '', entries = {} } = {}) {
	const store = new Map([['locale', locale]]);
	globalThis.localStorage = {
		"getItem": key => store.get(key) ?? null,
		"setItem": (key, value) => store.set(key, String(value)),
	};
	globalThis.location = new URL(`http://eae.localhost/admin/${search}`);
	Object.defineProperty(globalThis, 'navigator', { "value": { "language": locale }, "configurable": true });
	globalThis.window = { "addEventListener": _ => {} };

	const data = `data:text/javascript;base64,${Buffer.from(`export const translations = ${JSON.stringify(entries)};`).toString('base64')}`;
	const module_source = source.replace("'../translations.js'", `'${data}'`);
	return import(`data:text/javascript;base64,${Buffer.from(module_source).toString('base64')}#${++module_id}`);
}

test('locale resolves query, storage, and navigator language', async () => {
	const query = await load_i18n({ "locale": 'fr', "search": '?lang=zh' });
	assert.equal(query.locale(), 'zh');
	assert.equal(globalThis.localStorage.getItem('locale'), 'zh');

	const browser = await load_i18n({ "locale": 'fr-FR' });
	globalThis.localStorage.setItem('locale', 'invalid');
	assert.equal(browser.locale(), 'fr');
});

test('t interpolates escaped values and falls back', async () => {
	const warnings = [];
	const original_warn = console.warn;
	console.warn = message => warnings.push(message);
	try {
		const { t } = await load_i18n({
			"locale": 'fr',
			"entries": {
				"admin.greeting": { "en": 'Hello {{name}}', "fr": 'Bonjour {{name}}' },
				"admin.english": { "en": 'English {{name}}' },
			},
		});

		assert.equal(t('admin.greeting', { "name": '<Admin>&' }), 'Bonjour &lt;Admin&gt;&amp;');
		assert.equal(t('admin.english', { "name": '"Name"' }), 'English &quot;Name&quot;');
		assert.equal(t('admin.missing', {}, 'Fallback'), 'Fallback');
		assert.equal(t('admin.missing', {}, 'Fallback'), 'Fallback');
		assert.equal(t('admin.unknown'), 'admin.unknown');
		assert.equal(warnings.filter(message => message.includes('admin.missing')).length, 1);
	} finally {
		console.warn = original_warn;
	}
});

test('t_text interpolates values verbatim for plain-text targets', async () => {
	const { t, t_text } = await load_i18n({
		"locale": 'fr',
		"entries": { "admin.confirm": { "en": 'Update {{name}}?', "fr": 'Mettre à jour {{name}} ?' } },
	});

	assert.equal(t_text('admin.confirm', { "name": "Côte d'Ivoire & <Sahel>" }), "Mettre à jour Côte d'Ivoire & <Sahel> ?");
	assert.equal(t('admin.confirm', { "name": "Côte d'Ivoire" }), 'Mettre à jour Côte d&#x27;Ivoire ?');
});

test('localize_schema keys nested properties and array items', async () => {
	const original_warn = console.warn;
	console.warn = _ => {};
	try {
		const { localize_schema } = await load_i18n({
			"locale": 'fr',
			"entries": {
				"admin.datasets.name.label": { "en": 'Name', "fr": 'Nom' },
				"admin.datasets.source_files.*.func.label": { "en": 'Function', "fr": 'Fonction' },
			},
		});
		const label_function = _ => 'Computed';
		const schema = {
			"name": { "type": 'string', "label": 'Name', "placeholder": 'Short name' },
			"flagged": { "type": 'boolean', "hint": 'Needs review' },
			"source_files": {
				"type": 'array',
				"schema": {
					"type": 'object',
					"hint": 'Item hint',
					"schema": {
						"func": { "type": 'select', "label": 'Function', "options": ['vectors'] },
						"endpoint": { "type": 'string' },
					},
				},
			},
			"domain": { "type": 'object', "schema": { "min": { "type": 'number', "hint": 'Minimum' } } },
			"computed": { "type": 'string', "label": label_function },
		};

		const localized = localize_schema('datasets', schema);
		assert.equal(localized.name.label, 'Nom');
		assert.equal(localized.name.placeholder, 'Short name');
		assert.equal(localized.flagged.label, 'flagged');
		assert.equal(localized.flagged.hint, 'Needs review');
		assert.equal(localized.source_files.schema.hint, 'Item hint');
		assert.equal('label' in localized.source_files.schema, false);
		assert.equal(localized.source_files.schema.schema.func.label, 'Fonction');
		assert.equal(localized.source_files.schema.schema.endpoint.label, 'endpoint');
		assert.equal(localized.domain.schema.min.hint, 'Minimum');
		assert.equal(localized.computed.label, label_function);
		assert.deepEqual(localized.source_files.schema.schema.func.options, ['vectors']);
		assert.equal(schema.name.label, 'Name');
		assert.equal('label' in schema.flagged, false);
		assert.notEqual(localized.source_files.schema.schema.func.options, schema.source_files.schema.schema.func.options);
	} finally {
		console.warn = original_warn;
	}
});
