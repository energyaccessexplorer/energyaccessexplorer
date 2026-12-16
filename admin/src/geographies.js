import modal from '/common/assets/lib/modal.js';

import {
	email_user,
	external_link_base,
} from './extras.js';

import {
	t,
	t_text,
} from './i18n.js';

import {
	and,
	ce,
	human_time,
	maybe,
	or,
	qs,
	remote_tmpl,
	until,
} from '../lib/helpers.js';

import * as paver from './paver.js';

import * as datasets_module from './datasets.js';

import deployment_options from './deployment-options.js';

import { export_entries, make_zip } from './offroad-export.js';

import { is_abort, save_stream } from './offroad-sink.js';

let ADM = 0;

const FLASH = dt.FLASH;

const API = dt.API;

export const base = 'geographies';

export const header = () => t('admin.geographies_ui.header', {}, 'Geographies');

window.email_user = email_user;
window.human_time = human_time;

export async function init() {
	const d = 'body main header .actions-drawer';
	const offroad_tmpl = await remote_tmpl("geographies/offroad-form.html");

	function format_bytes(n) {
		if (n < 1024) return `${n} B`;
		if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
		if (n < 1024 * 1024 * 1024) return `${(n / 1024 / 1024).toFixed(1)} MB`;
		return `${(n / 1024 / 1024 / 1024).toFixed(2)} GB`;
	}

	async function export_offroad(m, form, options) {
		const c = m.content;
		const error = qs('#offroad-error', c);
		const done = qs('#offroad-done', c);
		const progress = qs('#offroad-progress', c);
		const progress_text = qs('#offroad-progress-text', c);
		const bar = qs('#offroad-progress-bar', c);
		const cancel = qs('#offroad-cancel', c);
		const submit = qs('button[type="submit"]', form);

		const ids = options.filter(o => o.selected).map(o => o.value);
		const os = qs('[name="os"]', form).value;
		const depth = +qs('[name="depth"]', form).value;

		error.style.display = 'none';
		done.style.display = 'none';
		progress.style.display = 'none';

		if (!ids.length) {
			error.textContent = t('admin.geographies_ui.offroad_select_geography', {}, 'Select at least one geography.');
			error.style.display = '';
			return;
		}

		const kit = dt.config.offline_kit;
		if (!kit) {
			error.textContent = t('admin.geographies_ui.offroad_kit_unavailable', {}, 'The offline kit is not available in this deployment.');
			error.style.display = '';
			return;
		}

		const controller = new AbortController();
		cancel.style.display = '';
		cancel.onclick = _ => controller.abort();
		submit.disabled = true;

		let render_at = 0;
		const warnings = [];

		function show_progress(p) {
			const now = Date.now();
			if (now - render_at < 100) return;
			render_at = now;

			const total = Math.max(p.total_bytes, p.bytes);
			bar.max = 100;
			bar.value = total ? Math.min(100, Math.round(100 * p.bytes / total)) : 0;
			progress_text.textContent =
				t_text('admin.geographies_ui.offroad_progress', {
					"done":    p.done,
					"planned": Math.max(p.planned, p.done),
					"bytes":   format_bytes(p.bytes),
				}, '{{done}}/{{planned}} files · {{bytes}}') +
				(total > p.bytes ? t_text('admin.geographies_ui.offroad_progress_total', { "total": format_bytes(total) }, ' of {{total}}') : '') +
				(p.file ? ` — ${p.file}` : '');
		}

		try {
			progress.style.display = '';
			progress_text.textContent = t_text('admin.geographies_ui.offroad_loading_kit', {}, 'Loading the offline kit…');
			bar.value = 0;

			const manifest_response = await fetch(`${kit}/manifest.json`, { "signal": controller.signal });
			if (!manifest_response.ok)
				throw new Error(t_text('admin.geographies_ui.offroad_kit_load_failed', { "status": manifest_response.status }, 'Could not load the offline kit ({{status}})'));
			const manifest = await manifest_response.json();

			const entries = export_entries({
				"api":       dt.config.api,
				"storage":   dt.config.offroad_storage,
				"world":     dt.config.world,
				"token":     localStorage.getItem('token'),
				"apikey":    dt.config.supabase_anon_key,
				ids,
				// The select ids are adm 0 unless the list was narrowed; descendants
				// extend them down to the requested ADM level.
				"depth":     Number.isFinite(depth) ? depth : 0,
				os,
				"kit_base":  kit,
				manifest,
				"signal":    controller.signal,
				"progress":  show_progress,
				"warn":      w => warnings.push(w),
			});

			const filename = `energyaccessexplorer-${os}.zip`;
			const sink = await save_stream(make_zip(entries), filename, {
				"base":   dt.config.base,
				"signal": controller.signal,
			});

			progress.style.display = 'none';
			const saved = [
				sink === 'service-worker' ?
					t_text('admin.geographies_ui.offroad_saved_streamed', { "filename": filename }, 'Saved {{filename}} (streamed download).') :
					t_text('admin.geographies_ui.offroad_saved', { "filename": filename }, 'Saved {{filename}}.'),
			];
			saved.push(t_text('admin.geographies_ui.offroad_unzip', {}, 'Unzip it and run runme from the unzipped folder.'));
			if (warnings.length)
				saved.push(t_text('admin.geographies_ui.offroad_warning', { "warnings": warnings.join('; ') }, 'Warning: {{warnings}}'));
			done.textContent = saved.join(' ');
			done.style.display = '';
		} catch (e) {
			progress.style.display = 'none';
			error.textContent = is_abort(e) || e?.name === 'AbortError' ?
				t_text('admin.geographies_ui.offroad_export_cancelled', {}, 'Export cancelled.') :
				t_text('admin.geographies_ui.offroad_export_failed', { "message": e?.message || e }, 'Export failed: {{message}}');
			error.style.display = '';
		} finally {
			submit.disabled = false;
			cancel.style.display = 'none';
		}
	}

	function offroad() {
		const content = offroad_tmpl.cloneNode(true);
		const form = qs('form', content);

		const arr = dt.collections.geographies.objects.slice(0)
			.sort((a,b) => a.data.name > b.data.name ? 1 : -1)
			.map(g => ce('option', g.data.name, { "value": g.data.id }));

		qs('select[name="ids"]', form).append(...arr);

		const depth = qs('[name="depth"]', form);
		depth.value = ADM;
		depth.setAttribute('min', ADM);

		const os = qs('[name="os"]', form);
		const ua = navigator.userAgent || "";
		os.value = ua.match(/Windows/) ? "windows" : ua.match(/Mac/) ? "darwin" : "linux";

		const m = new modal({
			"header": ce('h3', t('admin.geographies_ui.offroad_export', {}, 'Offroad export')),
			content,
		});

		form.onsubmit = function(e) {
			e.preventDefault();
			export_offroad(m, form, arr);
		};

		m.show();
	};

	until(_ => typeof (ADM = maybe(dt.collections, 'geographies', 'objects', 0, 'data', 'adm')) === 'number')
		.then(function() {
			const a = ce('button', ce('i', null, { "class": 'bi-signpost-split-fill', "title": t('admin.geographies_ui.offroad_build', {}, 'Offroad Build') }));

			a.onclick = offroad;

			qs(d).append(a);
		});

	return true;
};

function configuration_validate(newdata, data) {
	return and(
		configuration_sort_datasets_validate(newdata, data),
	);
};

async function configuration_sort_datasets_validate(newdata, data) {
	const datasets = await dt.API.get('datasets', {
		"geography_id": `eq.${data.id}`,
		"select":       ["name", "category_name"],
	});

	const arr = maybe(newdata, 'configuration', 'sort_datasets');

	if (!maybe(arr, 'length')) return true;

	if (!arr.every(name => datasets.find(d => or(d.name === name, d.category_name === name)))) {
		FLASH.clear();

		const e = arr.find(name => !datasets.find(d => or(d.name === name, d.category_name === name)));
		FLASH.push({
			"type":    'error',
			"title":   t('admin.geographies_ui.sort_datasets_configuration', {}, 'Configuration -> sort_datasets'),
			"message": t('admin.geographies_ui.sort_datasets_not_found', { "value": e }, "'{{value}}' not found"),
		});

		return false;
	}

	return true;
};

function envelope_validate(newdata) {
	if (!maybe(newdata, 'envelope', 'length')) return true;

	const e = newdata['envelope'];

	return and(e[0] >= -180,
	           e[2] <=  180,
	           e[0] <  e[2],
	           e[1] >=  -90,
	           e[3] <=   90,
	           e[1] <  e[3]);
};

function subgeography_divisions(data) {
	return (maybe(data, 'configuration', 'divisions') || [])
		.map((d, level) => ({ ...d, level }))
		.filter(d => d.level > 0 && d.dataset_id);
};

async function generate_subgeographies() {
	const divisions = subgeography_divisions(this);
	if (!divisions.length)
		throw new Error("buah!");

	paver.subgeographies(this, { divisions });
};

function inherit_datasets() {
	API.get('datasets', {
		"select":        "*,category_name",
		"geography_id":  'eq.' + this.data.parent_id,
		"category_name": 'not.in.(indicator,timeline-indicator,boundaries,admin-tiers,outline)',
		"type":          'not.in.(raster-mutant)',
	}).then(async datasets => {
		const content = await remote_tmpl("geographies/paver-inherit-datasets.html");

		const m = new modal({
			content,
		});

		m.show();

		const errors = [];

		for (const d of datasets) {
			const infopre = content.querySelector('pre') || document.querySelector('pre');
			infopre.innerText = "";

			const o = new dt.object({
				"module": datasets_module,
				"data":   d,
			});

			const n = await o.clone({
				"deployment":      ['protected'],
				"processed_files": [],
				"geography_id":    this.data.id,
				"source_files":    d.source_files,
				"name":            d.name,
			});

			await n.fetch();

			const routine = await paver.routine(n, { "pre": infopre });

			if (typeof routine !== 'function') {
				errors.push(Object.assign(routine,n));
				continue;
			}

			const x = await routine();
			if (x.error) errors.push(Object.assign(x,n));
		}

		for (const e of errors)
			dt.FLASH.push({
				"type":    "error",
				"title":   maybe(e, 'data', 'category_name'),
				"message": t('admin.geographies_ui.inherit_routine_error', {
					"routine": maybe(e, 'routine') ?? '',
					"error":   maybe(e, 'error') ?? '',
				}, 'Routine: {{routine}} - {{error}}'),
			});

		dt.FLASH.push({
			"type":    "error",
			"title":   t('admin.geographies_ui.inherit_errors_title', {}, 'Inheritance errors'),
			"message": t('admin.geographies_ui.inherit_errors_message', {}, 'The following datasets were created and flagged.'),
		});

		console.error(errors);
	});
};

function external_link(object, form) {
	dt.external_link(object, form, m => `${external_link_base(m)}/a/?id=${m.id}&inputs=boundaries`);
};

function subgeographies_button(object, _, edit_modal) {
	if (!and(!object.data.has_subgeographies, subgeography_divisions(object.data).length)) return;

	const p = ce('button', ce('i', null, { "class": 'bi-filter', "title": t('admin.geographies_ui.subgeographies', {}, 'Subgeographies') }));
	p.onclick = _ => generate_subgeographies.call(object.data);

	qs('.actions-drawer', edit_modal.dialog).append(p);
};

function inherit_button(object, _, edit_modal) {
	if (!object.data.parent_id) return;

	const p = ce('button', ce('i', null, { "class": 'bi-box-arrow-in-up-right', "title": t('admin.geographies_ui.inherit', {}, 'Inherit') }));
	p.onclick = _ => inherit_datasets.call(object);

	qs('.actions-drawer', edit_modal.dialog).append(p);
};

export const model = {
	"main": "name",

	"schema": {
		"name": {
			"type":     "string",
			"required": true,
			"label":    "Geography Name",
			"hint":     "The short name of the geography.",
		},

		"parent_id": {
			"type":       "uuid",
			"fkey":       "geographies",
			"label":      "Parent Geography",
			"constraint": "subgeographies:geographies!parent_id",
			"required":   false,
			"editable":   false,
			"columns":    ['id', 'name'],
			"hint":       "The name of the parent geography. This applies to adm. 1, 2, 3 divisions. For instance, for a adm.1 geography, the parent geography is the name of the country.",
		},

		"adm": {
			"type":     "number",
			"required": true,
			"editable": false,
			"label":    "Adm. Level",
			"hint":     "Indicates the level of an administrative boundary",
		},

		"deployment": {
			"type":     "array",
			"hint":     "Select the environments where the geography will be deployed",
			"required": true,
			"nullable": false,
			"schema":   {
				"type":     "select",
				"options":  deployment_options,
				"required": true,
			},
		},

		"envelope": {
			"type":     "array",
			"validate": envelope_validate,
			"hint":     "Geography extent coordinates (4 coordinates values)",
			"schema":   {
				"type":     "number",
				"step":     "any",
				"editable": false,
				"required": true,
			},
		},

		"area": {
			"type":     "number",
			"nullable": true,
			"hint":     "Area of the geography in km<sup>2</sup>",
		},

		"resolution": {
			"type":     "number",
			"required": true,
			"editable": false,
			"hint":     "Raster resolution in meters",
		},

		"flagged": {
			"type": "boolean",
			"hint": "Flagging a geography will automatically remove it from the public environment for revision. Flagged geographies can be reviewed in the protected environment. Unflagging does not add the geography back into the public environment",
		},

		"circles": {
			"type":      "array",
			"nullable":  false,
			"collapsed":  false,
			"schema":    {
				"type":     "string",
				"pattern":  "^[a-z][a-z0-9\\-]+[^\\-]$",
				"required": true,
			},
		},

		"configuration": {
			"type":      "object",
			"label":     "Configuration",
			"collapsed": false,
			"nullable":  true,
			"validate":  configuration_validate,
			"schema":    {
				"timeline": {
					"type":    "boolean",
					"default": false,
				},

				"exclude_sector_presets": {
					"type":    "boolean",
					"default": false,
				},

				"filtered_geographies": {
					"type":    "boolean",
					"default": true,
					"hint":    "Whether to enable the filtered tab on the tool for this geography",
				},

				"introduction": {
					"type":    "text",
					"default": null,
				},

				"divisions": {
					"type":      "array",
					"nullable":  false,
					"sortable":  true,
					"collapsed": false,
					"hint":      "The national/subnational administrative level that corresponds with the geography boundaries.",
					"schema":    {
						"type":   "object",
						"schema": {
							"name": {
								"type":     "string",
								"required": true,
								"hint":     "Provinces/Territories/States? County/Municipality?",
							},
							"dataset_id": {
								"type":     "uuid",
								"nullable": true,
								"fkey":     "datasets",
								"hint":     "Outline or Admin boundaries dataset id",
							},
						},
					},
				},

				"timeline_dates": {
					"type":     "array",
					"nullable": true,
					"enabled":  m => maybe(m.configuration, 'timeline'),
					"hint":     "Configuration of dates for historical timeline component (optional)",
					"schema":   {
						"type":     "date",
						"required": true,
					},
				},

				"flag": {
					"type":     "object",
					"nullable": true,
					"enabled":  m => m.adm === 0,
					"schema":   {
						"x": {
							"type": "number",
						},
						"y": {
							"type": "number",
						},
						"width": {
							"type": "number",
						},
						"height": {
							"type": "number",
						},
						"aspect-ratio": {
							"type":    "string",
							"default": "none",
							"options": ["none", "xMaxYMax", "xMaxYMid", "xMaxYMin", "xMidYMax", "xMidYMid", "xMidYMin", "xMinYMax", "xMinYMid", "xMinYMin" ],
						},
					},
				},

				"sort_branches": {
					"type":     "array",
					"nullable": true,
					"sortable":  true,
					"hint":     "Configuration of dataset branches within the geography",
					"schema":   {
						"type":     "string",
						"required": true,
					},
				},

				"sort_subbranches": {
					"type":     "array",
					"nullable": true,
					"sortable":  true,
					"hint":     "Configuration of dataset sub-branches within the geography",
					"schema":   {
						"type":     "string",
						"required": true,
					},
				},

				"sort_datasets": {
					"type":     "array",
					"nullable": true,
					"sortable":  true,
					"hint":     "Configuration of dataset order within the geography",
					"schema":   {
						"type":     "string",
						"required": true,
					},
				},
			},
		},

		"updated": {
			"type":     "string",
			"label":    "Last update",
			"editable": false,
		},

		"updated_by": {
			"type":     "string",
			"label":    "Last update by",
			"editable": false,
		},

		"created": {
			"type":     "string",
			"label":    "Created",
			"editable": false,
		},

		"created_by": {
			"type":     "string",
			"label":    "Created by",
			"editable": false,
		},
	},

	"edit_modal_jobs": [
		external_link,
		subgeographies_button,
		inherit_button,
	],

	"after_patch": function(m, changes) {
		if (!changes['deployment']) return;

		const [before, after] = changes['deployment'];

		const c = t_text('admin.geographies_ui.deployments_changed_confirm', { "name": m.data.name }, `DEPLOYMENTS CHANGED

Select 'OK' if ALL of {{name}}'s the __datasets__ deployments be updated to match.

Select 'Cancel' if you are unsure or if someone has already customised some datasets to appear in certain deployments but not others.`);

		if (after && (before.length !== after.length) && confirm(c))
			dt.API.patch('datasets', { "geography_id": `eq.${m.data.id}` }, { "payload": { "deployment": after } });

		console.warn(m, changes);
	},

	"parse": function(m) {
		m.inpublic = m.deployment.indexOf("public") > -1;
		m.inprotected = m.deployment.indexOf("protected") > -1;
		m.intest = m.deployment.indexOf("test") > -1;
		m.intraining = m.deployment.indexOf("training") > -1;

		m.deployments = m.deployment.join(',');

		m.ok = !m.flagged;

		return m;
	},
};

export const collection = {
	"filters": ['name'],

	"switches": {
		"deployment": deployment_options,
	},

	"endpoint": function() {
		const select = [
			'id',
			'name',
			'adm',
			'deployment',
			'flagged',
			'configuration',
			'has_subgeographies',
			'created',
			'created_by',
			'updated',
			'updated_by',
		];

		const params = { select };
		const url = new URL(location);
		const geography_id = url.searchParams.get('id');
		const adm = url.searchParams.get('adm');
		const parent_id = url.searchParams.get('parent_id');

		if (geography_id)
			params['id'] = `eq.${geography_id}`;
		else if (parent_id)
			params['parent_id'] = `eq.${parent_id}`;
		else
			params['adm'] = `eq.${adm ?? 0}`;

		if (parent_id)
			model['schema']['parent_id']['required'] = true;

		if (['admin', 'leader', 'manager'].includes(SELF.role))
			params['with_access'] = 'is.true';

		return params;
	},

	"rowevents": {
		"td[bind=name]": ["dblclick", flag],
	},

	"parse": model.parse,
};

async function flag(obj) {
	await obj.fetch();

	const data = Object.assign({}, obj.data);
	data.flagged = !data.flagged;

	obj.patch(data);
};
