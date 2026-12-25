import {
	vectors_csv as parse_vectors_csv,
	raster_timeline as parse_raster_timeline,
	raster_fetch,
} from './parse.js';

import {
	loading,
	elem_collapse,
	super_error,
	bi_icon,
	self,
	after_paint,
} from './utils.js';

import {
	sentry_set_geography,
	sentry_report_stall,
	sentry_set_snapshot,
	sentry_setup_global_handlers,
	sentry_update_datasets,
} from './sentry.js';

import {
	analysis_dataset_intersect,
} from './complicated.js';

import {
	init as output_widget_init,
	indexes as indexes_list,
	shown as output_shown,
	opacity as output_opacity,
} from './output-widget.js';

import {
	recount as controls_recount,
} from './controls.js';

import {
	init as controlssearch_init,
} from './controls-search.js';

import {
	init as geographiessearch_init,
	exists as division_exists,
	load as geographiessearch_load,
	highlight as geographiessearch_highlight,
} from './geographies-search.js';

import {
	init as vectorssearch_init,
} from './vectors-search.js';

import {
	init as locationssearch_init,
} from './locations-search.js';

import {
	init as points_init,
} from './points-loading.js';

import {
	priority,
	analysis_scores,
	analysis_result,
	analysis_state_sync,
	plot_active as analysis_plot_active,
	criteria_mask,
} from './analysis.ts';

import {
	lines_update as timeline_lines_update,
} from './timeline.js';

import {
	compoundMask,
} from './filtered.js';

import {
	drawcanvas as plot_drawcanvas,
} from './plot.js';

import {
	init as mapbox_init,
	sort as mapbox_sort,
	fit as mapbox_fit,
	drop_map_info,
} from './mapbox.js';

import {
	init as cards_init,
	update as cards_update,
} from './cards.js';

import {
	run as qa_run,
} from './qa.js';

import {
	init as right_panel_init,
	graphs as right_panel_graphs,
} from './right-panel.js';

import {
	and,
	ce,
	debounce,
	delay,
	json_clone,
	maybe,
	or,
	qs,
	qsa,
	unique,
	Whatever,
} from '../lib/helpers.js';

import DS from './ds.js';

import admintiers from './admin-tiers.js';

import bubblemessage from '../lib/bubblemessage.js';

import { translateNode, initLocalePicker, resolveLocale, t } from './translate.js';

import { syncDatasets as timeline_sync_datasets, cell as timeline_cell } from './timeline-state.js';

import { init as timeline_view_init, commitSync as timeline_commit_sync, set_criteria_mask } from './timeline-view.js';

import { EMBED, init as embed_init } from './embed.js';

import {
	places_map,
	state_value,
	url_view,
} from './state-values.js';

import {
	cell as loading_cell,
	actions as loading_actions,
	recompute,
	subscribe as loading_subscribe,
	layer_loading,
	waitingOn,
	watchdog,
} from './loading-state.js';

const URL_VIEW = url_view(new URLSearchParams(location.search));

export const STANDARD_TABS = new Set(['census', 'demand', 'supply', 'other']);

// Must match the keys reload() returns early for.
const VIEW_ONLY_COMMITS = ['center', 'zoom', 'tab'];

const DATASETS_SELECT = ["*", "type", "category:categories(*)"];

// Far beyond any analysis step on the largest geography.
const RECOMPUTE_STALL = 30000;

let datasets_request;

const commit = debounce(function() {
	if (DEBUG || ENV.includes("test")) console.trace("commit!", ...arguments);

	if (!OUTLINE?.raster?.data) {
		console.info("waiting for OUTLINE...");
		COMMIT();

		return;
	}

	// Unqueued only once reload() has registered its recompute: busy() must
	// not blink false in between.
	reload(...arguments);
	loading_actions.queued(loading_cell(), false);

	timeline_sync_datasets(STATE.datasets, GEOGRAPHY.timeline_dates);
	// COMMIT, not state_set: the 300ms debounce must coalesce range-slider
	// drags into one revalidation.
	analysis_state_sync();
	timeline_commit_sync();

	window.dispatchEvent(new Event('resize'));
}, 300);

COMMIT = function(k) {
	if (!VIEW_ONLY_COMMITS.includes(k)) loading_actions.queued(loading_cell(), true);

	commit(...arguments);
};

function report_stall(s) {
	const missing_layers = STATE.datasets
		.map(d => d.hosts ? d.host : d)
		.flatMap(d => (d?._layers ?? []).filter(id => !MAPBOX.getLayer(id)));

	const extra = { "waits": s.waits, "recomputes": s.recomputes, missing_layers };

	console.error("analysis recompute stalled, giving it up:", extra);
	sentry_report_stall(extra);
};

function state_get(conf, p) {
	switch (p) {
	case "tab":
	case "subdiv":
	case "divtier":
	case "index":
	case "variant":
	case "center":
	case "zoom":
	case "timeline":
	case "view": {
		return conf[p];
	}

	case "config": {
		return conf;
	}

	case "datasets": {
		return conf.datasets.map(d => DST.get(d.id)).filter(Boolean);
	}

	default: {
		throw new Error(`Unknown attribute '${p}'`);
	}
	}
};

function state_set(conf, p, v) {
	if (p === "datasets") {
		if (!v.every(d => d instanceof DS)) return false;
		v = unique(v);
	} else {
		v = state_value(p, v);
		if (v === undefined) return false;
	}

	conf[p] = v;
	COMMIT(p,v);

	return true;
};

export function init() {
	document.body.classList.toggle('embed', EMBED);

	window.LOCALE = resolveLocale();
	translateNode(LOCALE, document);

	sentry_setup_global_handlers(ENV[0]);

	watchdog(RECOMPUTE_STALL, report_stall);

	initLocalePicker(LOCALE);

	self();

	Whatever
		.then(init_1)
		.then(init_2)
		.then(init_3)
		.then(init_4);
};

async function init_1() {
	const url = new URL(location);
	const id = url.searchParams.get('id');

	if (!id) {
		super_error("Geography error", "No geography id provided. Please select a geography.");
		throw new Error("No geography id in URL");
	}

	// The query needs only the id in the URL, so it runs alongside the
	// geography's own request; init_2 awaits it.
	datasets_request = API.get("datasets", {
		"geography_id": `eq.${id}`,
		"select":       DATASETS_SELECT,
		"deployment":   `ov.{${ENV}}`,
		"flagged":      "is.false",
	});
	datasets_request.catch(() => {});

	let conf = sessionStorage.getItem('config');
	if (conf) conf = JSON.parse(conf);

	const s = url.searchParams.get('snapshot');
	if (s) {
		loading(t(LOCALE, 'overlay.fetching_snapshot'));

		sessionStorage.removeItem('config');

		conf = await API.get('rpc/snapshot', { "_time": s }, { "one": true })
			.catch(_ => {})
			.then(r => SNAPSHOT = r)
			.then(r => r['config']);
	}

	if (SNAPSHOT) sentry_set_snapshot(SNAPSHOT);

	conf = conf ?? {
		"index":    "eai",
		"view":     "data",
		"variant":  "raster",
		"tab":      "controls",
		"datasets": [],
	};

	STATE = new Proxy(conf, { "get": state_get, "set": state_set });

	drawer_init();
	cards_init();
	timeline_view_init();

	loading(t(LOCALE, 'overlay.fetching_geography'));

	GEOGRAPHY = await API.get("geographies", {
		"id":     `eq.${id}`,
		"select": ['*', 'parent_sort_branches', 'parent_sort_subbranches', 'parent_sort_datasets'],
	}, { "one": true });

	if (!GEOGRAPHY) {
		super_error("Geography error", `Geography with id '${id}' was not found.`);
		throw new Error(`Geography not found: ${id}`);
	}

	MOBILE = window.innerWidth <= 768;

	GEOGRAPHY.timeline = maybe(GEOGRAPHY, 'configuration', 'timeline');
	GEOGRAPHY.timeline_dates = maybe(GEOGRAPHY, 'configuration', 'timeline_dates');

	sentry_set_geography(GEOGRAPHY);

	layout();

	// const mac = navigator.userAgent.indexOf('Mac') > -1;

	// if (!MOBILE && window.devicePixelRatio !== 1) alert(`
	// Energy Access Explorer is optimised for display settings that differ from yours.

	// If the layout feels cramped, try zooming out to ${Math.round(1/window.devicePixelRatio * 100)}%.

	// On your OS, you can do this by pressing (${mac ? "⌘" : "ctrl"} −) a couple times.
	// `);

	loading(t(LOCALE, 'overlay.initialising_mapbox'));

	mapbox_init();

	mobile();

	document.body.append(ce('canvas', null, { "id": "output" }));

	return conf;
};

async function init_2(conf) {
	const divisions = maybe(GEOGRAPHY.configuration, 'divisions').filter(d => d.dataset_id !== null);

	GEOGRAPHY.divisions = [];

	loading(t(LOCALE, 'overlay.fetching_datasets'));

	const ALL = await datasets_request;

	await (async function outline() {
		const json = ALL.find(d => d.id === divisions[0].dataset_id);
		if (!json) {
			const m = `
Failed to get the geography's OUTLINE.
This is fatal. Thanks for all the fish.`;

			super_error("Geography error", m);

			throw new Error("No OUTLINE");
		}

		OUTLINE = new DS(json);

		OUTLINE.vectors.fill = 'transparent';
		OUTLINE.vectors.opacity = 1;

		await Promise.all([OUTLINE.load('vectors'), OUTLINE.load('raster')]);

		OUTLINE.vectors.data.features[0].id = 0;
	})();

	await (function fetch_divisions() {
		loading(t(LOCALE, 'overlay.fetching_divisions'));

		const divisions_ids = divisions.slice(1).map(d => d.dataset_id);

		return Promise.all(
			ALL
				.filter(x => divisions_ids.includes(x.id))
				.map(async e => {
					const ds = new DS(e);

					// The vectors join the csv on parse; the raster needs neither.
					return Promise.all([
						ds.load('csv').then(_ => ds.load('vectors')),
						ds.load('raster'),
					]).catch(err => console.error(err));
				}),
		);
	})();

	(async function fetch_admintiers() {
		let o = ALL.find(x => x.category.name === 'admin-tiers');

		loading(t(LOCALE, 'overlay.fetching_admin_tiers'));

		if (!o) {
			const pid = maybe(
				await API.get(
					'geographies_tree_up',
					{ "id": `eq.${GEOGRAPHY.id}` },
					{ "one": true },
				), 'path', 0,
			);

			o = await API.get("datasets", {
				"geography_id":  `eq.${pid}`,
				"select":        DATASETS_SELECT,
				"category_name": "eq.admin-tiers",
			}, { "one": true });
		}

		admintiers(o);
	})();

	loading(t(LOCALE, 'overlay.setting_up_datasets'));

	GEOGRAPHY.divisions = divisions
		.map(d => DS.array.find(t => t.dataset_id === d.dataset_id))
		.filter((d,i) => {
			if (!d) {
				console.error({
					"title":   "Geography Divisions configuration error",
					"message": `Divisions ${i} not found. Other datasets might fail to load...`,
				});

				return false;
			}

			return true;
		});

	if (!division_exists(URL_VIEW.camera.divtier, URL_VIEW.camera.subdiv)) {
		delete URL_VIEW.camera.divtier;
		delete URL_VIEW.camera.subdiv;
	}

	Object.assign(conf, URL_VIEW.camera);

	// We need all the datasets to be initialised _before_ running mutant_init
	//
	await Promise.all(
		ALL.filter(d => !divisions.map(i => i.dataset_id).includes(d.id))
			.filter(d => d.category.name !== 'admin-tiers')
			.map(e => new DS(e))
			.filter(d => d.config.hosts)
			.map(d => d.mutant_init()));

	await load_datasets(conf.datasets);
	load_inputs_param();

	sentry_update_datasets(DST);
};

async function init_3() {
	loading(t(LOCALE, 'overlay.setting_up_ui'));

	right_panel_init();
	controlssearch_init();
	geographiessearch_init();
	vectorssearch_init();
	locationssearch_init();
	points_init();
	qa_run();
};

async function init_4() {
	if (!EMBED && window.innerWidth > 768) left_panel("cards");

	output_widget_init();

	await OUTLINE.active(true, true);
	STATE.datasets = [...STATE.datasets, OUTLINE];

	if (!EMBED) qs('#left-panel input[id="controls-search"]').focus();

	qs('#right-panel').style.display = '';

	if (URL_VIEW.criteria !== undefined) set_criteria_mask(URL_VIEW.criteria);

	COMMIT("datasets");

	if (EMBED || places_map(URL_VIEW.camera)) {
		map_loaded()
			.then(() => show_camera(URL_VIEW.camera))
			.then(() => EMBED && embed_init({ show_camera }));
	}
	else delay(0.3).then(_ => mapbox_fit(GEOGRAPHY.envelope));

	loading(false);

	warm_population();
};

function map_loaded() {
	return MAPBOX.loaded() ? Whatever : new Promise(resolve => MAPBOX.once('idle', resolve));
};

async function show_camera({ zoom, center, divtier, subdiv }) {
	if (and(divtier !== undefined, subdiv !== undefined)) {
		// Moving the map ends a running animation where it is.
		await geographiessearch_load(divtier, subdiv, center === undefined && zoom === undefined);
		geographiessearch_highlight();
	}

	if (center) MAPBOX.setCenter(center);
	if (zoom !== undefined) MAPBOX.setZoom(zoom);
};

// The summary reads the population raster at the first analysis. Fetching its
// bands while the user picks a layer keeps them off that analysis's critical
// path, with no loading state and no decode; parse.js's raster() decodes what
// was fetched.
//
// It gives way to the layer the user turns on: both would share the
// connection, delaying the one the user asked for. Once raster() has taken the
// fetch, that load waits on it, so it runs to the end.
function warm_population() {
	const ds = DST.get('population-density');
	const r = ds?.raster;

	if (!r?.endpoint || r.data || r.fetched || navigator.connection?.saveData) return;
	if (STATE.datasets.some(d => d !== OUTLINE)) return;

	const controller = new AbortController();
	let fetched;

	const unsubscribe = loading_subscribe(s => {
		if (fetched && r.fetched !== fetched) return unsubscribe();

		const layer = Object.entries(s.datasets)
			.some(([id, e]) => layer_loading(e) && id !== ds.id && id !== OUTLINE.id);

		if (layer) controller.abort();
	});

	(window.requestIdleCallback || setTimeout)(() => {
		if (controller.signal.aborted || loading_cell().state.datasets[ds.id]) return unsubscribe();

		fetched = r.fetched = raster_fetch.call(ds, controller.signal);
		fetched.catch(() => {}).finally(unsubscribe);
	});
};

async function reload(k,v) {
	if (k === "center") {
		MAPBOX.setCenter(v, false);
		return;
	}

	if (k === "zoom") {
		MAPBOX.setZoom(v, false);
		return;
	}

	if (k === "tab") {
		left_panel(v);
		return;
	}

	return recompute(() => reload_analysis(k));
};

async function reload_analysis(k) {
	drop_map_info();

	if (k === "datasets") {
		controls_recount();
	}

	if (or(k === "subdiv", k === "divtier")) {
		geographiessearch_load(STATE.divtier, STATE.subdiv);
		geographiessearch_highlight();
	}

	const {index, variant} = STATE;

	(function special_layers() {
		if (!MAPBOX.getSource('output-source')) {
			MAPBOX.addSource('output-source', {
				"type":        'canvas',
				"canvas":      'output',
				"animate":     false,
				"coordinates": MAPBOX.coords,
			});
		}

		if (!MAPBOX.getLayer('output-layer')) {
			MAPBOX.addLayer({
				"id":     'output-layer',
				"source": 'output-source',
				"type":   'raster',
				"layout": {
					"visibility": "none",
				},
				"paint": {
					"raster-resampling": "nearest",
				},
			}, MAPBOX.first_symbol);
		}

		GEOGRAPHY.divisions.forEach((d,i) => {
			// Workaround a crash for Uganda
			if (!d.vectors.data) return;

			if (!MAPBOX.getSource(`priority-source-${i}`)) {
				if (i === 0) return;

				MAPBOX.addSource(`priority-source-${i}`, {
					"type": 'geojson',
					"data": json_clone(d.vectors.data),
				});
			}

			if (!MAPBOX.getLayer(`priority-layer-${i}`)) {
				if (i === 0) return;

				MAPBOX.addLayer({
					"id":     `priority-layer-${i}`,
					"source": `priority-source-${i}`,
					"type":   'fill',
					"layout": {
						"visibility": "none",
					},
					"paint": {
						"fill-color":         [ "get", "__fill" ],
						"fill-outline-color": [ "case", [ "==", [ "get", "__fill" ], "#2c115f" ], "#424242", "black" ],
						"fill-opacity":       1,
					},
				}, MAPBOX.first_symbol);
			}
		});
	})();

	function output_visibility() {
		if (!MAPBOX.getLayer('output-layer')) return;

		const v = STATE.variant === 'raster' && output_shown;

		MAPBOX.setLayoutProperty('output-layer', 'visibility', v ? 'visible' : 'none');

		MAPBOX.setPaintProperty('output-layer', 'raster-opacity', output_opacity);

		MAPBOX.moveLayer('output-layer', MAPBOX.first_symbol);
	};

	function priority_visibility_pick() {
		const x = variant !== "raster";

		GEOGRAPHY.divisions.forEach((_,i) => {
			if (MAPBOX.getLayer(`priority-layer-${i}`)) {
				const t = and(x, STATE.variant === i, output_shown);

				MAPBOX.setPaintProperty(`priority-layer-${i}`, 'fill-opacity', output_opacity);
				MAPBOX.setLayoutProperty(`priority-layer-${i}`, 'visibility', t ? "visible" : "none");

				if (t) MAPBOX.moveLayer(`priority-layer-${i}`, MAPBOX.first_symbol);
			}
		});
	};

	await waitingOn('datasets', (async function datasets_visibility() {
		// One dataset failing must not take the analysis of the others down.
		const settled = await Promise.allSettled(STATE.datasets.map(x => x.active(true, x.visible)));

		for (const r of settled)
			if (r.status === 'rejected') console.error(r.reason);
	})());

	const a = await waitingOn('analysis', analysis_plot_active(index));

	if (GEOGRAPHY.divisions[variant]) {
		// Scores publish synchronously and paint the fills; the layer aggregates
		// land in a second phase, so graphs() must read them after this await.
		const scores = await waitingOn('scores', analysis_scores(index, variant));
		priority(scores, variant);
		await waitingOn('result', analysis_result(index, variant));
	}

	indexes_list();

	if (GEOGRAPHY.timeline) timeline_lines_update();

	apply_criteria_mask();

	if (k === "layers") {
		await waitingOn('sort', mapbox_sort());
	}

	if (k === "datasets") {
		cards_update();
		await waitingOn('sort', mapbox_sort());

		STATE.datasets.forEach(async d => {
			if (d.type.match(/raster-timeline/))
				parse_raster_timeline.call(d);

			else if (d.type.match(/(lines|points|polygons)-timeline/))
				parse_vectors_csv.call(d);
		});
	}

	priority_visibility_pick();

	output_visibility();

	// The panel's aggregates and lists hold the main thread for a while on a
	// large geography: the map paints its result first.
	await after_paint();

	// The recompute is not over until the panel has its results.
	await waitingOn('graphs', right_panel_graphs(a.raster).catch(err => console.error(err)));
};

export function clean() {
	STATE.index = 'eai';

	STATE.datasets.forEach(d => d.active(false, false));

	COMMIT("datasets");

	DS.array.forEach(d => {
		d._domain = json_clone(d.domain);

		if (maybe(d, 'controls', 'weight_group'))
			d.controls.weight_group.change({ "min": 0, "max": maybe(d.category, 'analysis', 'weight') });
	});

	qs('input#controls-search').value = "";
	qs('input#controls-search').dispatchEvent(new Event('input'));

	for (const e of qsa('.controls-subbranch'))
		elem_collapse(qs('.controls-container', e), e);
};

function layout() {
	const n = qs('nav');
	const p = qs('#playground');
	const w = qs('#mobile-switcher');

	function set_heights() {
		const top = window.innerWidth <= 768 ? n.getBoundingClientRect().bottom : n.clientHeight;
		p.style['height'] = window.innerHeight - top - w.clientHeight + "px";
		mobile_sync();
	};

	if (GEOGRAPHY.timeline)
		console.warn("TODO #timeline-graphs", qs('#timeline-graphs'));

	document.body.onresize = set_heights;

	set_heights();
};

function mobile_activate(v) {
	for (const e of qsa('#mobile-switcher [bind]')) {
		const active = e.getAttribute('bind') === v;
		e.classList.toggle('active', active);
		e.setAttribute('aria-pressed', active);
	}
};

function mobile_sync() {
	if (window.innerWidth > 768) return;

	if (!qs('#right-panel').hasAttribute('closed')) return mobile_activate('outputs');

	const left = qs('#left-panel');
	const shown = getComputedStyle(left).display !== 'none' &&
		qsa('#left-panel > div', document, true).find(e => getComputedStyle(e).display !== 'none');

	mobile_activate(shown?.id || 'map');
};

function mobile_switch(v) {
	switch (v) {
	case 'outputs': {
		qs('#left-panel').style.display = 'none';
		qs('#right-panel-show').click();
		break;
	}

	case 'map': {
		qs('#left-panel').style.display = 'none';
		qs('#right-panel-hide').click();
		break;
	}

	default: {
		left_panel(v);
	}
	}
};

function mobile() {
	const switcher = qs('#mobile-switcher');
	const tabs = [
		['map', 'map', 'mobile_switcher.map'],
		['cards', 'list-task', 'left_panel.drawer.active_layers'],
		['controls', 'plus-lg', 'left_panel.drawer.add_layers'],
		['geographies', 'globe', 'left_panel.drawer.geographies'],
		['outputs', 'pie-chart', 'right_panel.header.title'],
	];

	for (const [bind, icon, label] of tabs) {
		const e = ce('button', bi_icon(icon), {
			"bind":         bind,
			"ripple":       "",
			"type":         'button',
			"title":        t(window.LOCALE, label),
			"data-t-title": label,
			"aria-pressed": 'false',
		});

		e.onclick = () => mobile_switch(bind);
		switcher.append(e);
	}

	qs('#right-panel-show').addEventListener('click', () => {
		if (window.innerWidth > 768) return;
		qs('#left-panel').style.display = 'none';
		mobile_activate('outputs');
	});

	qs('#right-panel-hide').addEventListener('click', () => {
		if (window.innerWidth <= 768) mobile_activate('map');
	});

	mobile_switch('map');
};

export function left_panel(t) {
	for (const m of qsa('bubble-message')) m.remove();

	for (const e of qsa('#left-panel > div'))
		e.style.display = 'none';

	const as = qsa('#drawer a');

	for (const a of as) {
		if (a.getAttribute('for') === t) a.classList.add('active');
		else a.classList.remove('active');
	}

	if (t) {
		const p = document.getElementById(t);
		p.style.display = '';

		const i = qs('.search-input', p);
		// On a phone, focus opens the keyboard over the panel.
		if (i && window.innerWidth > 768) i.focus();

		p.dispatchEvent(new Event('activate'));
	}

	const l = qs('#left-panel');
	if (window.innerWidth <= 768) {
		qs('#right-panel-hide').click();
		l.style.display = t ? 'flex' : 'none';
		mobile_activate(t || 'map');
	}
	else l.style.display = '';

	if (t) l.setAttribute('open', '');
	else l.removeAttribute('open');

	window.dispatchEvent(new Event('resize'));
};

function drawer_init() {
	let p;

	for (const a of qsa('#drawer a[for]')) {
		a.onclick = function() {
			left_panel(this.classList.contains('active') ? null : (STATE.tab = this.getAttribute('for')));
		};
	}

	for (const a of qsa('#drawer a')) {
		a.onmouseenter = function() {
			if (p) p.remove();

			p = new bubblemessage({
				"position": "E",
				"message":  this.getAttribute('description'),
				"close":    false,
			}, a);
		};

		a.onmouseleave = function() {
			if (p) p.remove();
		};
	}
};

export async function sort(ordered) {
	if (ordered) STATE.datasets = ordered;

	await mapbox_sort();

	const a = ordered[0];
	if (!a.summary) return;

	for (const d of ordered) {
		if (!a.summary) {
			reset_features_visibility.call(d);
			continue;
		}

		analysis_dataset_intersect.call(d, a.raster);
	};
};

function reset_features_visibility() {
	const fs = maybe(this, 'vectors', 'data');
	if (!fs) return;

	fs.features.forEach(f => f.properties['__visible'] = true);

	qsa('input[type="checkbox"]', this.card).forEach(c => c.checked = true);

	const source = MAPBOX.getSource(this.id);
	if (source) source.setData(fs);
	else console.debug("reset_features_visibility: could not find source '%s'. First load? -> OK.", this.id);
};

function redraw_raster_canvas(d, mask) {
	const { data, width, height, nodata, canvas } = d.raster;

	const draw_data = mask ?
		data.map((v,i) => (v === nodata || mask.data[i] === mask.nodata) ? nodata : v) :
		data;

	plot_drawcanvas({ canvas, "data": draw_data, width, height, nodata, "colorscale": d.colorscale });

	const source = MAPBOX.getSource(d.id);
	if (source) { source.play(); source.pause(); }
};

// "Show input data layers that meet all filter criteria": clips every active
// raster/vector layer's own presentation to the areas that satisfy every
// active dataset's criteria, not just a highlight overlay.
function apply_criteria_mask() {
	const enabled = timeline_cell().state.filters.enabled;

	const relevant = STATE.datasets.filter(d =>
		and(d.on, d.type !== 'polygons-boundaries', or(maybe(d.raster, 'canvas'), maybe(d.vectors, 'data'))));

	if (!enabled) {
		relevant.forEach(d => {
			if (!d._masked) return;
			d._masked = false;

			if (maybe(d.raster, 'canvas')) redraw_raster_canvas(d, null);
			else reset_features_visibility.call(d);
		});

		return;
	}

	// The timeline-filters DISPLAY mask, deliberately distinct from the
	// analysed-cells mask: do not wire it to result.mask.
	const mask = compoundMask(criteria_mask(STATE.index));

	relevant.forEach(d => {
		d._masked = true;

		if (maybe(d.raster, 'canvas')) redraw_raster_canvas(d, mask);
		else analysis_dataset_intersect.call(d, mask);
	});
};

function load_datasets(array) {
	return Promise.all(array.map(async d => {
		const ds = DS.array.find(t => t.id === d.name || t.name === d.id || t.id === d.id);

		if (!ds) {
			console.warn("config load: No such dataset on this geography:", d);
			return;
		}

		if (ds._domain) {
			if (typeof d.domain.min === 'number') ds._domain.min = d._domain?.min || d.domain.min;
			if (typeof d.domain.max === 'number') ds._domain.max = d._domain?.max || d.domain.max;
		} else
			console.warn(`Could not initialise domain for '${ds.id}' - ${ds.type}.`);

		ds.selection = d.selection || [];

		if (ds.config.hosts) {
			await Promise.all(ds.hosts.map(h => h.loadall()));

			const h = ds.selection[0] || maybe(ds.config.hosts, 0);
			if (h) ds.mutate((ds.host = DST.get(h)));
		}

		if (typeof d.weight === 'number') ds.weight = d.weight;

		ds.turn(true);
	}));
};

// By id, or else by any name a person writing a link could have for it.
function find_dataset(name) {
	const same = x => typeof x === 'string' && x.toLowerCase() === name.toLowerCase();

	return DST.get(name)
		?? DS.array.find(d => [d.id, d.dataset_id, d.name, d.category?.name, d.category?.name_long].some(same));
};

// Enables datasets named in the 'inputs' URL param (admin's deep-links).
function load_inputs_param() {
	const inputs = new URL(location).searchParams.get('inputs');

	if (!inputs) return;

	for (const name of inputs.split(',')) {
		const ds = find_dataset(name.trim());

		if (!ds) {
			console.warn("inputs param: No such dataset on this geography:", name);
			continue;
		}

		if (!ds.on) ds.turn(true);
	}
};
