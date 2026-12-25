import { describe, it } from 'node:test';
import assert from 'node:assert/strict';

import { camera, is_bounds, places_map, state_value, url_view } from '../src/state-values.ts';

const url = (query: string) => url_view(new URLSearchParams(query));

describe('state_value', () => {
	it('takes numbers as numbers or as text', () => {
		assert.equal(state_value('zoom', '10.5'), 10.5);
		assert.equal(state_value('zoom', 0), 0);
		assert.equal(state_value('divtier', '1'), 1);
		assert.equal(state_value('subdiv', 15), 15);
		assert.equal(state_value('variant', '2'), 2);
		assert.equal(state_value('variant', 'raster'), 'raster');
	});

	it('refuses numbers out of range and what is not a number', () => {
		for (const v of [-1, 25, 'x', '', ' ', null, undefined, NaN, [], true])
			assert.equal(state_value('zoom', v), undefined);

		assert.equal(state_value('divtier', 10), undefined);
		assert.equal(state_value('divtier', 1.5), undefined);
		assert.equal(state_value('subdiv', -5), undefined);
		assert.equal(state_value('subdiv', Infinity), undefined);
	});

	it('refuses names it does not know', () => {
		assert.equal(state_value('view', 'filtered'), 'filtered');
		assert.equal(state_value('view', 'unknown'), undefined);
		assert.equal(state_value('index', 'eai'), 'eai');
		assert.equal(state_value('tab', null), undefined);
	});

	it('needs both halves of a center, on the globe', () => {
		assert.deepEqual(state_value('center', { "lng": '94.5', "lat": 26.1 }), { "lng": 94.5, "lat": 26.1 });
		assert.equal(state_value('center', { "lng": 94.5 }), undefined);
		assert.equal(state_value('center', { "lng": 94.5, "lat": 91 }), undefined);
		assert.equal(state_value('center', null), undefined);
	});

	it('lets a timeline have no date selected', () => {
		assert.equal(state_value('timeline', null), null);
		assert.equal(state_value('timeline', '2020-01-01'), '2020-01-01');
		assert.equal(state_value('timeline', 'x'), undefined);
	});
});

describe('is_bounds', () => {
	it('takes a box with its corners the right way round', () => {
		assert.ok(is_bounds([93, 25, 95.5, 27.2]));
		assert.equal(is_bounds([95.5, 25, 93, 27.2]), false);
		assert.equal(is_bounds([93, 27.2, 95.5, 25]), false);
		assert.equal(is_bounds([93, 25, 95.5]), false);
		assert.equal(is_bounds(['93', 25, 95.5, 27.2]), false);
		assert.equal(is_bounds(undefined), false);
	});
});

describe('url_view', () => {
	it('asks for nothing without parameters', () => {
		assert.deepEqual(url('id=x&embed=1'), { "camera": {} });
	});

	it('reads the camera and the criteria', () => {
		assert.deepEqual(url('zoom=8&lng=94.3&lat=26.1&divtier=1&subdiv=4&criteria=1'), {
			"camera":   { "divtier": 1, "subdiv": 4, "zoom": 8, "center": { "lng": 94.3, "lat": 26.1 } },
			"criteria": true,
		});
		assert.equal(url('criteria=0').criteria, false);
	});

	it('drops what is invalid and keeps the rest', () => {
		assert.deepEqual(url('zoom=99&lng=94.3&subdiv=4'), { "camera": { "subdiv": 4 } });
	});
});

describe('places_map', () => {
	it('needs a zoom, a center or a whole division', () => {
		assert.equal(places_map(camera({})), false);
		assert.equal(places_map(camera({ "divtier": 1 })), false);
		assert.equal(places_map(camera({ "divtier": 0, "subdiv": 0 })), true);
		assert.equal(places_map(camera({ "zoom": 0 })), true);
	});
});
