/*eslint no-fallthrough: ["error", { "commentPattern": "break[\\s\\w]*omitted" }]*/

import {
	csvParse,
} from '../lib/ds-dsv.js';

import {
	listen as socket_listen,
} from './socket.js';

import {
	t,
	t_text,
} from './i18n.js';

import {
	and,
	ce,
	maybe,
	qs,
	remote_tmpl,
	uuid,
} from '../lib/helpers.js';

import bind from '../lib/bind.js';

import modal from '/common/assets/lib/modal.js';

import {
	bucket_for_root,
} from './buckets.js';

import * as datasets_module from './datasets.js';

const FLASH = dt.FLASH;
const API = dt.API;

// the routine and the parameters a paver result was produced with, keyed onto
// the result so it travels to ds_patch()
const PAVER_CALL = Symbol('paver_call');

const PAVER_PARAMS = ['fields', 'dissolve', 'simplify', 'lnglat', 'attr', 'config', 'resolution'];

export function server_check() {
	return fetch(`${dt.config.paver_endpoint}/check`, {
		"method":  'OPTIONS',
		"headers": {
			"Authorization": `Bearer ${localStorage.getItem('token')}`,
		},
	}).then(r => {
		if (!r.ok) {
			FLASH.push({
				"title":   t('admin.paver.could_not_connect', {}, 'Could not connect to Paver'),
				"type":    "error",
				"message": t('admin.paver.status_code', { status: r.status }, 'Status code {{status}}'),
				"timeout": 0,
			});
		}

		return r.ok;
	});
};

// The field names a dataset's source offers: a CSV's header, or the
// properties of a GeoJSON's first feature.
export async function available_properties(d) {
	const csv = ['points', 'raster'].includes(d.type) && maybe(d.source_files?.find(f => f.func === 'csv'), 'endpoint');

	if (csv)
		return fetch(csv)
			.then(r => r.text())
			.then(t => t.split(/(\r\n|\n)/)[0].split(','));

	const vectors = maybe(d.source_files?.find(f => f.func === 'vectors'), 'endpoint');

	if (!vectors) return [];

	return fetch(vectors)
		.then(r => r.json())
		.then(r => Object.keys(r.features[0]['properties']))
		.catch(e => {
			console.warn("Could not read the fields of", vectors, "(a zip file?)", e);
			return [];
		});
};

function select_attributes($, payload) {
	const arr = $._available_properties.map(a => {
		const o = ce('option', a, { "value": a });
		if (payload.fields.includes(a)) o.setAttribute('selected', '');

		return o;
	});

	const s = ce('select', arr, { "multiple": "", "name": "fields" });

	s.style = `
width: 200px;
height: 10rem;
`;

	s.onchange = _ => payload.fields = Array.from(s.selectedOptions).map(o => o.value);

	return ce('div', s, { "class": "input-group" });
};

async function payload_fill($, payload, datasets_func) {
	payload.dataseturl = maybe($.source_files.find(x => x.func === datasets_func), 'endpoint');

	if (!payload.dataseturl) {
		alert(t('admin.paver.missing_source_endpoint', { func: datasets_func }, 'Could not get endpoint for the {{func}} source file. Check that...'));
		return false;
	}

	const r = await API.get('geographies', {
		"id":     `eq.${payload.geographyid}`,
		"select": ["id", "name", "configuration", "resolution"],
	}, { "one": true });

	const rid = maybe(r, 'configuration', 'divisions', 0, 'dataset_id');

	if (!rid) {
		alert(t_text('admin.paver.missing_configuration_dataset', { name: r.name }, 'MISSING: {{name}} -> configuration -> divisions -> 0 -> dataset_id'));
		return false;
	}

	const refs = await API.get(
		'datasets',
		{
			"id":     `eq.${rid}`,
			"select": ["processed_files"],
		},
		{ "one": true });

	payload.referenceurl = maybe(refs.processed_files.find(x => x.func === 'vectors'), 'endpoint');
	payload.baseurl = maybe(refs.processed_files.find(x => x.func === 'raster'), 'endpoint');

	const cat = $.category = await API.get('categories', {
		"id":     `eq.${$.category_id}`,
		"select": [
			"raster",
			"vectors",
		],
	}, { "one": true });

	if (and($.type.match('raster'), !maybe(cat, 'raster', 'paver'))) {
		const msg = t('admin.paver.raster_config_missing', { category: $.category_name }, "'{{category}}' category raster->paver configuration is not setup!");

		FLASH.push({
			"type":    'error',
			"title":   t('admin.paver.configuration_error', {}, 'Configuration error'),
			"message": msg,
		});

		console.error(msg);

		return false;
	}

	payload.config = maybe(cat, 'raster', 'paver');

	payload.resolution = r.resolution;

	return true;
};

export async function root_geography_id(geography_id) {
	const tree = await API.get('geographies_tree_up', { "id": `eq.${geography_id}` }, { "one": true });

	return maybe(tree, 'path', 0) || geography_id;
};

export async function bucket_for_geography(geography_id) {
	return bucket_for_root(await root_geography_id(geography_id), dt.config);
};

export async function routine(obj, { edit_modal, pre }) {
	if (!await server_check()) return;

	const data = obj.data;

	const payload = {
		"geographyid":  data.geography_id,
		"datasetid":    data.id,
		"dataseturl":   undefined,
		"referenceurl": undefined,
		"baseurl":      undefined,
		"attr":         undefined,
		"fields":       [],
		"lnglat":       [],
		"config":       undefined,
		"resolution":   undefined,
		"simplify":     undefined,
		"s3bucket":     await bucket_for_geography(data.geography_id),
	};

	let fn;
	let datasets_func;
	let template;
	let header;

	switch (data.type) {
	case 'points':
		if (data.source_files.find(f => f.func === 'csv')) {
			fn = csv_points;
			datasets_func = 'csv';
			template = 'datasets/paver-csv-points.html';
			header = t('admin.paver.header_csv_points', {}, 'CSV -> points');

			break;
		}
		//
		// break omitted, go to lines/polygons.

	case 'lines':
	case 'polygons': {
		fn = clip_proximity;
		datasets_func = 'vectors';
		template = 'datasets/paver-clip-proximity.html';
		header = t('admin.paver.header_clip_proximity', {}, 'Clip Proximity');
		break;
	}

	case 'polygons-timeline': {
		fn = simplify;
		datasets_func = 'vectors';
		template = 'datasets/paver-simplify.html';
		header = t('admin.paver.header_simplify', {}, 'Simplify');
		break;
	}

	case 'polygons-boundaries': {
		datasets_func = 'vectors';
		template = 'datasets/paver-boundaries.html';

		if (data.category_name === 'boundaries') {
			header = t('admin.paver.header_admin_boundaries', {}, 'Admin Boundaries');
			fn = admin_boundaries;
		}
		else if (data.category_name === 'outline') {
			header = t('admin.paver.header_outline', {}, 'Outline');
			fn = outline;
		}
		break;
	}

	case 'raster-valued': {
		datasets_func = 'raster';
		template = 'datasets/paver-crop-raster.html';
		fn = crop_raster;
		header = t('admin.paver.header_crop_raster', {}, 'Crop Raster');
		break;
	}

	case 'raster': {
		// a csv source next to a raster one is its class legend, not the data
		if (data.source_files.find(f => f.func === 'csv') && !data.source_files.find(f => f.func === 'raster')) {
			fn = csv_raster;
			datasets_func = 'csv';
			template = 'datasets/paver-csv-raster.html';
			header = t('admin.paver.header_csv_raster', {}, 'CSV -> raster');

			break;
		}

		datasets_func = 'raster';
		template = 'datasets/paver-crop-raster.html';
		fn = crop_raster;
		header = t('admin.paver.header_crop_raster', {}, 'Crop Raster');
		break;
	}

	default:
		break;
	}

	// A type that matched no case above (e.g. mutant types slipping through)
	// must not crash at fn.name/fn(...) below — report it as an error object
	// like any other routine failure.
	if (!fn) {
		const msg = t('admin.paver.no_routine_for_type', { type: data.type }, "No paver routine for dataset type '{{type}}'.");

		console.error(msg, data);

		return {
			"error":   msg,
			"routine": null,
			payload,
		};
	}

	await obj.fetch();

	const ok = await payload_fill(data, payload, datasets_func);

	if (!ok) {
		flag(data.id);

		return {
			"error":   t('admin.paver.config_failed', {}, 'Failed. Looks like a configuration error.'),
			"routine": fn.name,
			payload,
		};
	}

	if (!edit_modal)
		return (await fn(data, payload, { pre }));

	// The editor starts reading these without waiting; on a large source a
	// quick click gets here first.
	if (!data._available_properties)
		data._available_properties = await available_properties(data);

	const formid = "form-" + uuid();
	const paver_modal = new modal({
		header,
		"content": await remote_tmpl(template),
		"footer":  await remote_tmpl('datasets/paver-footer.html'),
	});

	paver_modal.content.querySelector('form').setAttribute('id', formid);
	paver_modal.footer.querySelector('button').setAttribute('form', formid);

	const c = paver_modal.content;
	const f = c.querySelector('form');
	const p = ce('pre', null, { "id": "infopre" });
	const b = qs('[type="submit"]', paver_modal.footer);

	paver_modal.footer.append(p);

	const go = await fn(data, payload, { paver_modal });

	f.onsubmit = async function(e) {
		e.preventDefault();

		p.innerText = "";
		b.innerText = t('admin.paver.paving', {}, 'Paving...');
		b.setAttribute('disabled', '');

		try {
			const r = await go();

			// a failed pave leaves nothing to pass on to the subgeographies
			if (!r) return;

			const patched = await ds_patch(data.id, r);

			const changes = Object.keys(patched)
				.filter(k => JSON.stringify(data[k]) !== JSON.stringify(patched[k]));

			const form = qs('form', edit_modal.content);

			if (data.flagged) {
				await flag(data.id, false);

				// dt.edit_update sets .value, which a checkbox ignores: left
				// checked, saving the form would flag the dataset again.
				const c = qs('[name="flagged"]', form);
				if (c) c.checked = false;
			}

			obj.fetch()
				.then(_ => dt.edit_update(form, changes, obj));

			const tree = await API.get('geographies_tree_down', { "id": `eq.${data.geography_id}` });

			if (tree.length <= 1) return;

			if (!confirm(t('admin.paver.inherit_confirm', { count: tree.length - 1 }, 'Inherit to {{count}} subgeographies?'))) return;

			const errors = await inherit_to_subgeographies(data.id, tree, { "pre": p });

			p.innerText += "\n\n" + t_text('admin.paver.done', {}, "Done.");

			inheritance_report(errors, e => e.where);
		} catch (err) {
			console.error(err);

			FLASH.push({
				"type":    'error',
				"title":   t('admin.paver.paving_failed', {}, "Paving failed"),
				"message": err.message,
				"timeout": 0,
			});
		} finally {
			b.removeAttribute('disabled');
			b.innerText = t('admin.paver.pave_it', {}, 'Pave it!');
		}
	};

	paver_modal.show();
};

function flag(id, flagged = true) {
	return API.patch(
		'datasets',
		{ "id": `eq.${id}` },
		{ "payload": { flagged } },
	);
};

// the payload paver decodes, minus the inputs that name where its data comes from
function paver_params(payload) {
	const params = {};

	for (const k of PAVER_PARAMS) {
		if (payload[k] !== undefined) params[k] = payload[k];
	}

	// paver decodes lnglat as a pair of column names, the form gives "lng,lat"
	if (typeof params.lnglat === 'string') params.lnglat = params.lnglat.split(',');

	return params;
};

async function submit(routine, dataset_id, payload, { paver_modal, pre }) {
	const infopre = pre || (paver_modal?.footer || document).querySelector('#infopre');

	const socket_id = uuid();

	const log = m => infopre ? infopre.innerText += "\n" + m : console.log(m);

	const listener = socket_listen(socket_id, log);

	await listener.ready;

	const url = `${dt.config.paver_endpoint}/routines?routine=${routine}&socket_id=${socket_id}&async=1`;

	const opts = {
		"method":  'POST',
		"headers": {
			"Content-Type":  'application/json',
			"Authorization": `Bearer ${localStorage.getItem('token')}`,
		},
		"body": JSON.stringify(payload),
	};

	const sleep = ms => new Promise(r => setTimeout(r, ms));

	// The server answers 202 while the job runs and 200 with the result
	// when it is done. Re-POSTing the same payload re-attaches to the same
	// job (idempotency key), so polling doubles as recovery: a dropped
	// connection — or a server that never got the memo — just tries again.
	// Tolerates a ~5 minute outage before giving up with an error.
	let failures = 0;

	const fail = r => {
		if (!r?.error) return r;

		flag(dataset_id);

		FLASH.push({
			"type":    'error',
			"title":   t('admin.paver.routine_failed', { routine }, '{{routine}} failed'),
			"message": t('admin.paver.inspect_error_messages', {}, 'Inspect the error messages'),
		});

		return null;
	};

	try {
		while (true) {
			let r;

			try {
				r = await fetch(url, opts);
			} catch (err) {
				if (++failures > 60) {
					log(t_text('admin.paver.paver_unreachable_message', { message: err.message }, 'PAVER UNREACHABLE: {{message}}'));

					return fail({ "error": t('admin.paver.unreachable_message', { message: err.message }, 'Paver unreachable: {{message}}') });
				}

				log(t_text('admin.paver.connection_dropped', { message: err.message }, 'Connection dropped ({{message}}). Re-attaching...'));

				await sleep(5000);
				continue;
			}

			if (r.status === 202) {
				failures = 0;
				await sleep(5000);
				continue;
			}

			// gateway errors mean the proxy cannot reach paver (down or
			// restarting): retry like a dropped connection
			if (r.status === 502 || r.status === 504) {
				if (++failures > 60) {
					log(t_text('admin.paver.paver_unreachable_status', { status: r.status }, 'PAVER UNREACHABLE: {{status}}'));

					return fail({ "error": t('admin.paver.unreachable_status', { status: r.status }, 'Paver unreachable: {{status}}') });
				}

				log(t_text('admin.paver.paver_unreachable_retry', { status: r.status }, 'Paver unreachable ({{status}}). Re-attaching...'));

				await sleep(5000);
				continue;
			}

			if (!r.ok) {
				const msg = await r.text();

				if (!infopre)
					console.error(msg);
				else
					infopre.innerText += `

${r.status} - ${r.statusText}

${msg}`;

				return fail({ "error": msg });
			}

			const result = fail(await r.json());

			if (result) result[PAVER_CALL] = {
				"routine": routine,
				"params":  paver_params(payload),
			};

			return result;
		}
	} finally {
		listener.close();
	}
};

async function outline($, payload, { paver_modal }) {
	if (paver_modal) {
		bind(paver_modal.content, {
			"_available_properties": $._available_properties.map(v => ({ v })),
		});
	}

	return function() {
		// no modal in the headless subgeographies flow
		payload.attr = paver_modal
			? paver_modal.content.querySelector('form [name=attr]').value
			: maybe($, 'vectors_configuration', 'vectors_id');

		return submit('admin-boundaries', $.id, payload, { paver_modal })
			.then(r => {
				if (!r) return null;

				const {Left, Bottom, Right, Top} = r.info.bounds;

				API.patch('geographies', { "id": `eq.${$.geography_id}` }, {
					"payload": {
						"envelope": [Left, Bottom, Right, Top],
					},
				});

				return r;
			});
	};
};

async function admin_boundaries($, payload, { paver_modal }) {
	if (paver_modal) {
		bind(paver_modal.content, {
			"_available_properties": $._available_properties.map(v => ({ v })),
			"attr":                  maybe($, 'vectors_configuration', 'vectors_id'),
		});
	}

	return function() {
		payload.attr = paver_modal.content.querySelector('form [name=attr]').value;

		return submit('admin-boundaries', $.id, payload, { paver_modal });
	};
};

async function clip_proximity($, payload, { paver_modal }) {
	let f;
	if (f = maybe($, 'vectors_configuration', 'vectors_id'))
		payload.fields.push('vectors_id');

	if (f = maybe($, 'vectors_configuration', 'attributes_map'))
		payload.fields = payload.fields.concat(f.map(x => x['dataset']));

	if (f = maybe($, 'vectors_configuration', 'features_specs'))
		payload.fields = payload.fields.concat(f.map(x => x['key']));

	if (f = maybe($, 'vectors_configuration', 'properties_search'))
		payload.fields = payload.fields.concat(f);

	payload.fields = Array.from(new Set(payload.fields)).sort();

	const points = $.type.match(/points/);
	const simplify_default = maybe($.category, 'vectors', 'paver', 'simplify') || 0;

	if (paver_modal) {
		bind(paver_modal.content, {
			"points":     points,
			"simplify":   simplify_default,
			"selectable": select_attributes($, payload),
		});
	}

	return function() {
		// no modal in the headless clip_datasets flow
		payload.dissolve = points ? false : paver_modal ? paver_modal.content.querySelector('form input[name=dissolve]').checked : false;
		payload.simplify = points ?   0   : paver_modal ? +paver_modal.content.querySelector('form input[name=simplify]').value : simplify_default;

		return submit('clip-proximity', $.id, payload, { paver_modal });
	};
};

async function csv_points($, payload, { paver_modal }) {
	let f;
	if (f = maybe($, 'vectors_configuration', 'attributes_map'))
		payload.fields = payload.fields.concat(f.map(x => x['dataset']));

	if (f = maybe($, 'vectors_configuration', 'features_specs'))
		payload.fields = payload.fields.concat(f.map(x => x['key']));

	if (f = maybe($, 'vectors_configuration', 'properties_search'))
		payload.fields = payload.fields.concat(f);

	payload.fields = Array.from(new Set(payload.fields)).sort();

	if (paver_modal) {
		bind(paver_modal.content, {
			"selectable": select_attributes($, payload),
		});
	}

	return function() {
		payload.lnglat = paver_modal.content.querySelector('form input[name=lnglat]').value;

		for (const p of payload.lnglat.split(',')) {
			if ($._available_properties.indexOf(p) < 0) {
				FLASH.push({
					"type":    'error',
					"title":   t('admin.paver.incorrect_lnglat_selection', {}, 'Incorrect long/lat Selection'),
					"message": t('admin.paver.attribute_missing', { attribute: p }, "Attribute '{{attribute}}' does not exist."),
				});

				qs('[type="submit"]', paver_modal.footer).removeAttribute('disabled');

				throw new Error(`Attribute '${p}' does not exist`);
			}
		}

		for (const p of payload.fields.split(',').filter(field => field !== "")) {
			if ($._available_properties.indexOf(p) < 0) {
				FLASH.push({
					"type":    'error',
					"title":   t('admin.paver.incorrect_fields_selection', {}, 'Incorrect Fields Selection'),
					"message": t('admin.paver.attribute_missing', { attribute: p }, "Attribute '{{attribute}}' does not exist."),
				});

				qs('[type="submit"]', paver_modal.footer).removeAttribute('disabled');

				throw new Error("Attribute '${p}' does not exist");
			}
		}

		return submit('csv-points', $.id, payload, { paver_modal });
	};
};

async function csv_raster($, payload, { paver_modal }) {
	if (paver_modal) {
		bind(paver_modal.content, {
			"_available_properties": $._available_properties.map(v => ({ v })),
			"attr":                  payload.attr,
		});
	}

	return function() {
		payload.lnglat = paver_modal.content.querySelector('form input[name=lnglat]').value;
		payload.attr = paver_modal.content.querySelector('form input[name=attr]').value;

		for (const p of payload.lnglat.split(',')) {
			if ($._available_properties.indexOf(p) < 0) {
				FLASH.push({
					"type":    'error',
					"title":   t('admin.paver.incorrect_lnglat_selection', {}, 'Incorrect long/lat Selection'),
					"message": t('admin.paver.attribute_missing', { attribute: p }, "Attribute '{{attribute}}' does not exist."),
				});

				qs('[type="submit"]', paver_modal.footer).removeAttribute('disabled');

				throw new Error("Attribute '${p}' does not exist");
			}
		}

		return submit('csv-raster', $.id, payload, { paver_modal });
	};
};

async function crop_raster($, payload, { paver_modal }) {
	return function() {
		return submit('crop-raster', $.id, payload, { paver_modal });
	};
};

async function simplify($, payload, { paver_modal }) {
	return function() {
		payload.attr = maybe($, 'vectors_configuration', 'vectors_id');

		return submit('simplify', $.id, payload, { paver_modal });
	};
};

async function subgeography(row, { results, cid, vectors, csv, obj, resolution, level }) {
	const output = results[row[csv.id]];
	if (!output) throw new Error(`no paver output for ${row[csv.column]}`);

	const g = new dt.object({
		"module": dt.modules['geographies'],
		"data":   {
			"name":       row[csv.column],
			"parent_id":  obj.id,
			"adm":        obj.adm + level,
			"resolution": parseInt(resolution),
			"circle":     obj.circle,
			"deployment": obj.deployment,
		},
	});

	let gid, did;
	await g.create().then(created => gid = created.id);

	if (!gid) throw new Error(`BU ${gid}`);

	const source_files = [{
		"func":     "vectors",
		"endpoint": output,
	}];

	const d = new dt.object({
		"module": datasets_module,
		"data":   {
			"category_id":           cid,
			"geography_id":          gid,
			"vectors_configuration": {
				"vectors_id": vectors.id,
			},
			source_files,
		},
	});
	await d.create().then(r => did = r.id);

	// routine() branches on type/category_name, which create() does not return
	await d.fetch();

	// dt.object.patch() refuses 'public' for a dataset with no content_date,
	// which a freshly paven outline does not have.
	await API.patch('datasets', { "id": `eq.${did}` }, {
		"payload": { "deployment": obj.deployment },
		"one":     true,
	});

	await g.patch({
		"configuration": {
			"divisions": [{
				"name":       "Outline",
				"dataset_id": did,
			}],
		},
	});

	await d.fetch()
		.then(_ => routine(d, {}))
		.then(e => e())
		.then(r => r ? ds_patch(did, r) : null);

	const errors = await clip_datasets(obj.id, gid, { "deployment": obj.deployment });

	return { gid, errors };
};

// DS.id in tool/src/ds.js: `name` falling back to the category name.
const ds_key = d => d.name || d.category_name;

export async function clip_datasets(parent_id, geography_id, { pre, deployment } = {}) {
	// Whitelist pavable types instead of blacklisting: mutant types
	// (raster-mutant, raster-valued-mutant, ...) have no routine and would
	// crash the whole loop below. Mutants are handled separately at the end.
	const datasets = await API.get('datasets', {
		"select":        "*,category_name",
		"geography_id":  'eq.' + parent_id,
		"category_name": 'not.in.(indicator,timeline-indicator,boundaries,admin-tiers,outline)',
		"type":          'in.(points,lines,polygons,polygons-timeline,raster,raster-valued)',
	});

	// What the target geography already holds. A row with no processed_files
	// is an unfinished clone left by an interrupted or failed run: it gets
	// re-paved in place, rather than skipped (which would make the failure
	// permanent) or cloned again (which would duplicate it). That makes
	// re-running the inheritance both idempotent and a way to resume.
	const existing = new Map();
	const paved = new Set();

	for (const e of await API.get('datasets', {
		"select":       "*,category_name",
		"geography_id": 'eq.' + geography_id,
	})) {
		existing.set(ds_key(e), e);

		if ((e.processed_files || []).length) paved.add(ds_key(e));
	}

	const errors = [];

	for (const d of datasets) {
		const key = ds_key(d);

		// One bad dataset must not abort the clipping of all the others.
		try {
			if (paved.has(key)) {
				errors.push({
					"data":    d,
					"routine": null,
					"error":   t('admin.paver.clip_already_present', {}, "Already present in this geography, skipped."),
					"skipped": true,
				});
				continue;
			}

			if (!(d.source_files || []).length) {
				errors.push({
					"data":    d,
					"routine": null,
					"error":   t('admin.paver.clip_no_source_files', {}, "No source files to clip from, skipped."),
					"skipped": true,
				});
				continue;
			}

			if (d.source_files.find(f => f.func === 'csv')) {
				errors.push({
					"data":    d,
					"routine": null,
					"error":   t('admin.paver.clip_csv_source', {}, "CSV-sourced dataset: column mapping must be redone by hand, skipped."),
					"skipped": true,
				});
				continue;
			}

			const { n, error } = await clip_dataset(d, geography_id, existing.get(key), { pre, deployment });

			existing.set(key, n.data);

			if (error) {
				errors.push(error);
				continue;
			}

			paved.add(key);
		} catch (err) {
			console.error(err);
			errors.push({ "data": d, "error": err.message });
		}
	}

	return errors.concat(await clip_mutants(parent_id, geography_id, existing, paved, deployment));
};

// Paves `d` into a geography: into `copy`, the row it already has there, or
// else into a fresh clone. The outcome is recorded on that row —
// processed_files on success, 'flagged' on failure.
async function clip_dataset(d, geography_id, copy, { pre, deployment }) {
	const n = copy
		? new dt.object({ "module": datasets_module, "data": copy })
		: await (new dt.object({ "module": datasets_module, "data": d })).clone({
			"deployment":      deployment,
			"processed_files": [],
			"geography_id":    geography_id,
			"source_files":    d.source_files,
			"name":            d.name,
		});

	await n.fetch();

	const run_routine = await routine(n, { pre });

	if (typeof run_routine !== 'function') {
		await flag(n.data.id);
		return { n, "error": Object.assign({}, run_routine, { "data": n.data }) };
	}

	const x = await run_routine();

	if (!x) {
		await flag(n.data.id);
		return { n, "error": { "data": n.data, "error": t('admin.paver.clip_routine_failed', {}, "Routine failed, see FLASH/console.") } };
	}

	await ds_patch(n.data.id, x);

	if (n.data.flagged) await flag(n.data.id, false);

	return { n, "error": null };
};

const source_endpoints = d => (d.source_files || []).map(f => `${f.func} ${f.endpoint}`).sort().join("\n");

// Pushes a freshly paved dataset down to every geography below its own.
// Unlike clip_datasets, a copy that is already paved is re-paved, taking the
// parent's configuration first. A copy whose source differs from the parent's
// is left alone: an own source is indistinguishable from an outdated one, and
// discarding a deliberate choice is the worse mistake.
async function inherit_to_subgeographies(id, tree, { pre }) {
	const d = await API.get('datasets', { "id": `eq.${id}`, "select": "*,category_name" }, { "one": true });
	const key = ds_key(d);

	const leaves = tree
		.map(b => b['path'])
		.filter(path => path.length > 1)
		.map(path => path[path.length - 1]);

	const errors = [];

	for (const [i, leaf] of leaves.entries()) {
		const g = await API.get('geographies', {
			"id":     `eq.${leaf}`,
			"select": ["id", "name", "deployment", "configuration"],
		}, { "one": true });

		pre.innerText = t_text('admin.paver.pavering_progress', { name: g.name, count: i + 1, total: leaves.length }, 'Pavering {{name}} ({{count}}/{{total}})') + '\n';

		const fail = (error, skipped = false, kept = false) => errors.push({ "data": d, "where": g.name, error, skipped, kept });

		try {
			if (!maybe(g, 'configuration', 'divisions', 0, 'dataset_id')) {
				fail(t('admin.paver.inherit_no_outline', {}, "No outline configured, skipped."), true);
				continue;
			}

			const copies = (await API.get('datasets', {
				"select":       "*,category_name",
				"geography_id": `eq.${g.id}`,
			})).filter(e => ds_key(e) === key);

			if (copies.length > 1) {
				fail(t('admin.paver.inherit_multiple_copies', { count: copies.length }, '{{count}} copies of this layer here: remove the extra ones and retry.'));
				continue;
			}

			const [copy] = copies;

			if (copy && source_endpoints(copy) !== source_endpoints(d)) {
				fail(t('admin.paver.inherit_own_source_kept', {}, "has a source file of its own, kept as it is."), true, true);
				continue;
			}

			if (copy) {
				await API.patch('datasets', { "id": `eq.${copy.id}` }, {
					"payload": {
						"vectors_configuration": d.vectors_configuration,
					},
					"one": true,
				});
			}

			const { error } = await clip_dataset(d, g.id, copy, { pre, "deployment": g.deployment });

			if (error) fail(error.error);
		} catch (err) {
			console.error(err);
			fail(err.message);
		}
	}

	return errors;
};

// One flash per entry buries the screen under toasts on any reasonably sized
// geography, and a deliberate skip is not an error.
export function inheritance_report(errors, label = e => maybe(e, 'data', 'category_name') || '?') {
	const line = e => `${label(e)}: ${maybe(e, 'error')}`;

	const kept = errors.filter(e => e.kept);
	const skipped = errors.filter(e => e.skipped && !e.kept);
	const failed = errors.filter(e => !e.skipped);

	// Persistent: each of these is a decision left to the admin.
	if (kept.length)
		FLASH.push({
			"type":    "warn",
			"title":   t('admin.paver.inherit_own_source_title', { count: kept.length }, '{{count}} copy(ies) with their own source were not updated'),
			"message": kept.map(line).join("\n") + "\n\n" +
				t('admin.paver.inherit_own_source_message', {}, "To replace one with this layer, set its source file to this layer's (or delete it) and inherit again."),
			"timeout": 0,
		});

	if (skipped.length)
		FLASH.push({
			"type":    "info",
			"title":   t('admin.geographies_ui.inherit_layers_skipped', { count: skipped.length }, '{{count}} layer(s) skipped'),
			"message": skipped.map(line).join("\n"),
		});

	// Persistent: a run can take long enough that a self-dismissing flash is
	// gone before anyone looks at it.
	if (failed.length)
		FLASH.push({
			"type":    "error",
			"title":   t('admin.geographies_ui.inherit_layers_failed', { count: failed.length }, '{{count}} layer(s) could not be cloned/paved'),
			"message": failed.map(line).join("\n"),
			"timeout": 0,
		});

	if (errors.length) console.error(errors);
};

// Mutants hold no data of their own: tool/src/ds.js `mutate()` borrows the
// raster/vectors/colorscale of whichever host is selected, resolved by name
// within the geography being viewed. So there is nothing to pave — the row
// just needs to exist, and its hosts need to have been paved in the child.
async function clip_mutants(parent_id, geography_id, existing, paved, deployment) {
	const mutants = await API.get('datasets', {
		"select":               "*,category_name",
		"geography_id":         'eq.' + parent_id,
		"category_name":        'not.in.(indicator,timeline-indicator,boundaries,admin-tiers,outline)',
		"mutant_configuration": 'not.is.null',
	});

	const errors = [];

	for (const m of mutants) {
		try {
			if (existing.has(ds_key(m))) continue;

			const missing = (maybe(m, 'mutant_configuration', 'hosts') || [])
				.filter(h => !paved.has(h));

			if (missing.length) {
				errors.push({
					"data":    m,
					"routine": null,
					"error":   t('admin.paver.clip_mutant_hosts_missing', { hosts: missing.join(', ') }, "Mutant skipped, hosts missing from this geography: {{hosts}}."),
					"skipped": true,
				});
				continue;
			}

			const o = new dt.object({
				"module": datasets_module,
				"data":   m,
			});

			const n = await o.clone({
				"deployment":      deployment,
				"processed_files": [],
				"geography_id":    geography_id,
				"name":            m.name,
			});

			existing.set(ds_key(m), n.data);
		} catch (err) {
			console.error(err);
			errors.push({ "data": m, "error": err.message });
		}
	}

	return errors;
};

async function load_division(division) {
	const ds = await API.get('datasets', { "id": 'eq.' + division.dataset_id }, { "one": true });

	const csv = {
		"column":   maybe(ds, 'vectors_configuration', 'csv_column'),
		"endpoint": ds.source_files.find(f => f.func === 'csv').endpoint,
	};

	const vectors = {
		"id":       maybe(ds, 'vectors_configuration', 'vectors_id'),
		"endpoint": ds.source_files.find(f => f.func === 'vectors').endpoint,
	};

	const table = await fetch(csv.endpoint).then(r => r.text()).then(r => csvParse(r));
	csv.id = table.columns.includes(vectors.id) ? vectors.id : table.columns[0];

	const shapes = await fetch(vectors.endpoint).then(r => r.json());

	for (const r of table) {
		if (!shapes.features.find(f => +f.properties[vectors.id] === +r[csv.id]))
			throw new Error(`vectors_id ${vectors.id} and csv_id ${csv.id} don't corelate`);
	}

	return { csv, vectors, table };
};

// division CSVs and hand-made geographies disagree on accents and case
// ('Galápagos' vs 'Galapagos'): compare the words, not the bytes
function name_key(s) {
	return (s ?? "")
		.normalize('NFD')
		.replace(/[\u0300-\u036f]/g, "")
		.trim()
		.toLowerCase();
}

export async function subgeographies(obj, { divisions }) {
	const cid = (await API.get('categories', { "name": "eq.outline", 'select': ['id'] }, { "one": true }))['id'];

	const children = await API.get('geographies', {
		"parent_id": `eq.${obj.id}`,
		"select":    ["name", "adm"],
	});

	const paver_modal = new modal({
		"content": await remote_tmpl("geographies/paver-subgeographies.html"),
	});

	const c = paver_modal.content;
	const f = c.querySelector('form');

	const level_select = qs('[name=admlevel]', f);
	const names_select = qs('[name=subgeography_names]', f);

	qs('[name=multiselect_hint]', f).textContent = navigator.platform.startsWith('Mac')
		? t('admin.paver.multiselect_hint_mac', {}, '⌘-click to toggle areas, ⇧-click to select a range')
		: t('admin.paver.multiselect_hint', {}, 'Ctrl-click to toggle areas, Shift-click to select a range');

	level_select.append(...divisions.map(d => ce('option', d.name, { "value": d.level })));

	let current = null;
	let previous = [];

	async function select_level() {
		current = null;
		previous = [];
		names_select.replaceChildren();

		const division = divisions.find(d => d.level === +level_select.value);
		if (!division) return;

		let loaded;
		try {
			loaded = await load_division(division);
		} catch (err) {
			console.error(err);

			FLASH.push({
				"type":    'error',
				"title":   t('admin.paver.could_not_load_division', { name: division.name }, "Could not load division '{{name}}'"),
				"message": err.message,
			});

			return;
		}

		// a child geography named after the division row already exists at
		// this level: paver would recreate it, so it is not on offer
		const taken = new Set(children
			.filter(c => c.adm === obj.adm + division.level)
			.map(c => name_key(c.name)));

		const available = loaded.table
			.filter(row => !taken.has(name_key(row[loaded.csv.column])));

		current = Object.assign({ "level": division.level }, loaded, {
			"available": available,
		});

		names_select.append(
			ce('option', t('admin.paver.all', {}, 'All'), { "value": "" }),
			...available.map(row => ce('option', row[loaded.csv.column], { "value": row[loaded.csv.id] })),
		);

		names_select.options[0].selected = true;
		previous = [names_select.options[0]];
	};

	// "All" is exclusive: picking it clears the rest and vice versa
	names_select.onchange = () => {
		const all = names_select.options[0];
		const selected = [...names_select.selectedOptions];

		if (selected.includes(all) && !previous.includes(all))
			[...names_select.options].forEach(o => o.selected = o === all);
		else if (selected.length > 1)
			all.selected = false;

		previous = [...names_select.selectedOptions];
	};

	level_select.onchange = select_level;
	await select_level();

	paver_modal.show();

	f.onsubmit = async e => {
		e.preventDefault();

		if (!current) return;

		const run = current;

		const { level, csv, vectors, available } = run;

		const resolution = qs('[name=resolution]', f).value;
		const selected = [...names_select.selectedOptions].map(o => o.value).filter(v => v !== "");
		const rows = selected.length ? available.filter(row => selected.includes(row[csv.id])) : available;

		if (!rows.length) {
			FLASH.push({
				"type":    'info',
				"title":   t('admin.paver.nothing_to_create', {}, "Nothing to create"),
				"message": t('admin.paver.nothing_to_create_message', {}, "Every area of this admin level already has a sub-geography."),
			});

			return;
		}

		const payload = {
			"dataseturl": vectors.endpoint,
			"attr":       vectors.id,
			"s3bucket":   await bucket_for_geography(obj.id),
		};

		submit('subgeographies', obj.id, payload, { paver_modal })
			.then(async results => {
				if (!results) return;

				const failed = [];
				const created = [];
				const clip_failed = [];

				for (const row of rows) {
					try {
						const { errors } = await subgeography(row, { obj, results, csv, cid, vectors, resolution, level });

						created.push(row[csv.id]);

						if (errors.length) {
							console.error(`clip errors for ${row[csv.column]}`, errors);
							clip_failed.push(`${row[csv.column]}: ` + errors.map(e => `${maybe(e, 'data', 'category_name') || 'dataset'} — ${e.error}`).join('; '));
						}
					} catch (err) {
						console.error(err);
						failed.push(row[csv.column]);
					}
				}

				// the modal stays open: what was just created is no longer on offer
				if (created.length && run === current) {
					run.available = run.available.filter(row => !created.includes(row[csv.id]));

					for (const o of [...names_select.options])
						if (created.includes(o.value)) o.remove();
				}
				const infopre = c.querySelector('#infopre');
				if (infopre) infopre.innerText += "\n\n" + t_text('admin.paver.done', {}, "Done.");

				if (failed.length)
					FLASH.push({
						"type":    'error',
						"title":   t('admin.paver.could_not_create_some_subgeographies', {}, 'Could not create some subgeographies'),
						"message": failed.join(', '),
					});

				if (clip_failed.length)
					FLASH.push({
						"type":    'error',
						"title":   t('admin.paver.some_layers_not_auto_clipped', {}, "Some layers were not auto-clipped"),
						"message": clip_failed.join(', '),
					});
			})
			.catch(err => {
				console.error(err);

				FLASH.push({
					"type":    'error',
					"title":   t('admin.paver.could_not_create_subgeographies', {}, 'Could not create subgeographies'),
					"message": err.message,
				});
			});
	};
};

function ds_patch(id, results) {
	const processed_files = ['vectors', 'raster', 'csv']
		.filter(func => results[func])
		.map(func => ({
			"func":     func,
			"endpoint": results[func],
		}));

	const payload = { processed_files };

	// paver says what it ran and which build ran it; one that does not is
	// recorded with what was sent, to be checked later
	const paver = results.paver;
	const call = paver ?
		{ "routine": paver.routine, "params": paver.params } :
		results[PAVER_CALL];

	const check = paver ?
		{ "status": "paved", "paver": paver.version || null } :
		{ "status": "unchecked" };

	if (call) payload.paver_params = Object.assign(call, {
		"origin": "admin",
		"check":  check,
		"at":     new Date().toISOString(),
	});

	return API.patch('datasets', { "id": `eq.${id}` }, { "payload": payload, "one": true });
};
