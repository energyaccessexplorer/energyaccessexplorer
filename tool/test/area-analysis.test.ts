import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const g = globalThis as unknown as Record<string, any>;

g['HTMLElement'] = class {};
g['customElements'] = { "define": () => {} };

const d3: any = createRequire(import.meta.url)('../lib/d3.js');
const fake_svg: any = {
	"append": () => fake_svg,
	"attr":   () => fake_svg,
	"on":     () => fake_svg,
	"node":   () => fake_svg,
};
d3.create = () => fake_svg;
g['d3'] = d3;

g['SphericalMercator'] = createRequire(import.meta.url)('../lib/sphericalmercator.js');
g['window'] = {
	"LOCALE": 'en',
	"EAE":    { "translations": {
		"admin_areas.province": { "en": 'Province' },
		"admin_areas.district": { "en": 'District' },
	} },
};
g['EAE'] = g['window'].EAE;
g['reportError'] = () => {};
g['OUTLINE'] = { "raster": { "width": 3 } };
g['GEOGRAPHY'] = {
	"envelope":   [0, -1, 1, 1],
	"resolution": 0.000001,
};

const area_analysis: any = await import('../src/area-analysis.js');
const { cell: analysis_cell, resultKey } = await import('../src/analysis-state.ts');

describe('area analysis table rows', () => {
	it('sorts lazily-created raster coordinates as numbers without building rows', async () => {
		const items = [{ "i": 2 }, { "i": 0 }, { "i": 1 }];
		const sorted = await area_analysis.sort_results(items, 'Longitude', false, true, 'Priority score');

		assert.deepEqual(sorted.map((item: any) => item.i), [0, 1, 2]);
		assert.ok(sorted.every((item: any) => typeof item.c[0] === 'number'));
	});

	it('uses the CSV tier fallback when a division raster contains null', () => {
		g['GEOGRAPHY'].divisions = [
			{ "name": 'Country' },
			{
				"name":   'Province',
				"raster": { "data": [7] },
				"csv":    { "table": { "7": 'Province A' } },
			},
			{
				"name":   'District',
				"raster": { "data": [null] },
				"csv":    { "table": { "8": 'District B' } },
			},
		];
		g['DST'] = new Map([['admin-tiers', {
			"csv": { "data": [{ "TIER1": 7, "TIER2": 8 }] },
		}]]);

		assert.deepEqual(area_analysis.division_names(0), {
			"Province": 'Province A',
			"District": 'District B',
		});
	});

	it('labels an area row with the unit its raw value is in', () => {
		const cropland = {
			"id":       'cropland',
			"name":     'Cropland Extent',
			"on":       true,
			"category": { "name": 'cropland', "unit": 'Cropland', "controls": { "presentation": 'coverage_fraction' } },
		};

		g['GEOGRAPHY'].divisions = [{ "name": 'Country' }, { "name": 'Province' }];
		g['DST'] = new Map([['cropland', cropland]]);
		g['STATE'] = { "index": 'eai', "variant": 1, "datasets": [cropland] };

		analysis_cell().update((s: any) => ({
			...s,
			"results": {
				[resultKey('eai', 1 as any, null)]: {
					"key":    { "index": 'eai', "tier": 1, "subdiv": null },
					"result": { "areas": { "7": { "values": { "cropland": { "type": 'raster', "value": 0.7 } } } } },
				},
			},
		}));

		const [row] = [...area_analysis.generate_rows([{ "id": 7, "name": 'Province A', "priority": NaN }], false, 'EAI')];

		assert.equal(row['Cropland Extent - Cropland'], 0.7);
		assert.equal('Cropland Extent - %' in row, false);
	});
});
