import { describe, it } from 'node:test';
import assert from 'node:assert/strict';

// utils.js imports toast.js/sentry.js, which reference these browser
// globals at module-eval time (custom element class + registry); d3 is a
// script-tag global in the browser build. Stub the bare minimum used here
// so importing the module and calling apply_presentation work outside one.
(globalThis as { HTMLElement?: unknown }).HTMLElement ??= class {};
(globalThis as { customElements?: unknown }).customElements ??= { "define": () => undefined };
(globalThis as { d3?: unknown }).d3 ??= { "range": (n: number) => Array.from({ length: n }, (_, i) => i) };

const { apply_presentation } = await import('../src/utils.js');

describe('apply_presentation', () => {
	it('reads a coverage fraction as a percentage', () => {
		assert.deepEqual(apply_presentation('coverage_fraction', 0.7, 'Cropland', undefined), {
			"value": 70, "unit": '%', "presentation": 'coverage_fraction', "scale": null,
		});
	});

	it('rounds a coverage fraction before scaling it, so every producer agrees', () => {
		assert.equal(apply_presentation('coverage_fraction', 0.12345, '', undefined).value, 12);
		assert.equal(apply_presentation('coverage_fraction', 0.57, '', undefined).value, 57);
	});

	it('gives class codes the range they come from', () => {
		assert.deepEqual(apply_presentation('class_scale', 3.86, 'Type', { "min": 1, "max": 5 }), {
			"value": 3.86, "unit": '', "presentation": 'class_scale', "scale": '1–5',
		});
	});

	it('leaves the value alone without a presentation it can apply', () => {
		const untouched = { "value": 4, "unit": 'Type', "presentation": null, "scale": null };

		assert.deepEqual(apply_presentation(undefined, 4, 'Type', { "min": 1, "max": 5 }), untouched);
		assert.deepEqual(apply_presentation('class_scale', 4, 'Type', undefined), untouched);
		assert.equal(apply_presentation('coverage_fraction', 'n/a', '', undefined).presentation, null);
	});
});
