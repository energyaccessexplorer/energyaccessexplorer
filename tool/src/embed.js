// The tool inside another site's iframe: ?embed=1 and the messages it trades
// with the page around it. The protocol is documented in docs/embed-mode.md.

import {
	fit as mapbox_fit,
} from './mapbox.js';

import {
	exists as division_exists,
} from './geographies-search.js';

import {
	set_criteria_mask,
} from './timeline-view.js';

import {
	camera,
	is_bounds,
} from './state-values.js';

import {
	debounce,
	maybe,
} from '../lib/helpers.js';

export const EMBED = new URLSearchParams(location.search).get('embed') === '1';

function allowed_origins() {
	return (EAE['settings'].embed_origins || '').split(',').map(s => s.trim()).filter(Boolean).flatMap(s => {
		try {
			return [new URL(s).origin];
		} catch {
			console.warn("embed: not an origin:", s);
			return [];
		}
	});
};

// Neither source is guaranteed: Firefox has no ancestorOrigins, and the parent
// can withhold its referrer.
function parent_origin() {
	if (location.ancestorOrigins?.length) return location.ancestorOrigins[0];

	try {
		return new URL(document.referrer).origin;
	} catch {
		return null;
	}
};

// Tier 0 is the geography itself.
function divisions() {
	return GEOGRAPHY.divisions.slice(1).flatMap((d, i) => {
		const table = maybe(d, 'csv', 'table');
		if (!table) return [];

		return [{
			"tier":    i + 1,
			"name":    d.name,
			"entries": Object.entries(table).map(([id, name]) => ({ "id": Number(id), "name": String(name).trim() })),
		}];
	});
};

// The outline and the divisions are the map's own and stay as they are.
function layers() {
	return [...DST.values()]
		.filter(d => d.type !== 'polygons-boundaries' && d.id !== 'admin-tiers' && !GEOGRAPHY.divisions.includes(d));
};

function toggle_layers(asked) {
	const toggle = (names, visible) => {
		if (!Array.isArray(names)) return;

		for (const name of names) {
			const ds = layers().find(d => d.id === name || d.dataset_id === name || d.name === name);

			if (!ds) console.warn("embed: no such layer on this geography:", name);
			else if (Boolean(ds.on) !== visible) ds.turn(visible);
		}
	};

	toggle(asked?.on, true);
	toggle(asked?.off, false);
};

export function init({ show_camera }) {
	const origins = allowed_origins();
	const parent = parent_origin();
	const targets = parent ? origins.filter(o => o === parent) : origins;

	if (window.parent === window || !targets.length) return;

	const post = message => targets.forEach(o => window.parent.postMessage(message, o));
	const ready = () => post({ "type": 'eae:ready', "divisions": divisions() });

	function set(data) {
		const { divtier, subdiv, ...place } = camera({ "divtier": STATE.divtier, "subdiv": STATE.subdiv, ...data });
		const division = {};

		if ('divtier' in data || 'subdiv' in data) {
			if (division_exists(divtier, subdiv)) Object.assign(division, { divtier, subdiv });
			else console.warn("embed: no such division:", data.divtier, data.subdiv);
		}

		Object.assign(STATE, division);

		if (typeof data.criteria === 'boolean') set_criteria_mask(data.criteria);
		toggle_layers(data.layers);

		// COMMIT is debounced and keeps only its last key. This one recomputes
		// everything and, unlike "subdiv", leaves the camera to show_camera().
		if (['divtier', 'subdiv', 'criteria', 'layers'].some(p => p in data)) COMMIT("datasets");

		show_camera({ ...place, ...division }).then(() => {
			if (is_bounds(data.bounds)) mapbox_fit(data.bounds);
		});
	};

	MAPBOX.on('moveend', debounce(() => {
		const { lng, lat } = MAPBOX.getCenter();

		post({
			"type":   'eae:view',
			"zoom":   +MAPBOX.getZoom().toFixed(2),
			"center": { "lng": +lng.toFixed(4), "lat": +lat.toFixed(4) },
		});
	}, 500));

	window.addEventListener('message', ({ source, origin, data }) => {
		if (source !== window.parent || !targets.includes(origin)) return;

		if (data?.type === 'eae:ping') ready();
		else if (data?.type === 'eae:set') set(data);
	});

	ready();
};
