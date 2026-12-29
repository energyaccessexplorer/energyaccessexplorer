import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

import {
	ASPECT_FIELD,
	CRITERIA,
	FIELD_WEIGHTS,
	type Aspect,
	type FieldKey,
} from '../src/confidence-config.ts';

import {
	analysis_entries,
	classify_source,
	find_freshness_exception,
	freshness_rating,
	parse_year,
	score_analysis,
	score_dataset,
	score_dataset_cached,
	type AnalysisEntry,
	type DatasetConfidence,
	type Evidence,
	type ScoreOptions,
} from '../src/confidence.ts';

// Tests for the multi-field Data Quality Score (Method A). The metadata in
// the first blocks is written for the test; the last blocks run on the real
// public EAE metadata in test/fixtures/confidence-sample.json.

const REF = 2026;
const opts: ScoreOptions = { "reference_year": REF };

function score(metadata: unknown, o: ScoreOptions = {}): DatasetConfidence {
	return score_dataset({ metadata }, { ...opts, ...o });
}

function ev(r: DatasetConfidence, aspect: Aspect): Evidence {
	for (const c of CRITERIA) {
		const e = r.criteria[c].evidence.find(x => x.aspect === aspect);
		if (e) return e;
	}
	throw new Error(`aspect ${aspect} not used in variant ${r.variant}`);
}

function close(actual: number | null, expected: number, eps = 0.051): void {
	assert.ok(actual !== null, `expected ${expected}, got null`);
	assert.ok(Math.abs(actual - expected) <= eps, `expected ${expected}, got ${actual}`);
}

const BOILERPLATE = "Accessed through Energy Access Explorer, [date]. www.energyaccessexplorer.org.";

const STRONG = {
	"content_date":          "2025",
	"publication_date":      "2025",
	"sources":               "Primary survey of health facilities, State Health Society, 2025",
	"suggested_citation":    `State Health Society (2025). Health facility energy survey. ${BOILERPLATE}`,
	"learn_more_url":        "https://example.org/reports/methodology.pdf",
	"description":           "Data was collected through a primary survey of 412 facilities and validated against district records.",
	"cautions":              "Validated against district records with 94% accuracy; 6 facilities could not be reached.",
	"license":               "CC BY 4.0",
	"download_original_url": "https://example.org/data.csv",
};

const WEAK = {
	"content_date":       "2012",
	"sources":            "Various",
	"suggested_citation": BOILERPLATE,
	"description":        "Number of schools.",
	"cautions":           "Data has not been verified.",
};

// Only freshness, sources and cautions give evidence: methodology is N/A.
const PARTIAL = {
	"content_date": "2025",
	"sources":      "National Bureau of Statistics",
	"cautions":     "Values are self-reported by facilities.",
};

describe('strong, weak and missing metadata', () => {
	it('strong metadata rates every criterion and scores High', () => {
		const r = score(STRONG);
		assert.equal(r.status, 'scored');
		assert.equal(r.coverage, 1);
		close(r.criteria.freshness.rating, 5);
		close(r.criteria.source.rating, 4.8);        // 0.7*5 + 0.2*4 + 0.1*5
		close(r.criteria.methodology.rating, 4.3);   // 0.7*4 + 0.3*5
		close(r.criteria.accuracy.rating, 4.7);      // 0.7*5 + 0.3*4
		close(r.criteria.provenance.rating, 5);
		close(r.score, 95.2);
		assert.equal(r.band, 'High');
		assert.deepEqual(r.completeness, []);
	});

	it('weak metadata scores Low, with a rationale for every criterion', () => {
		const r = score(WEAK);
		assert.equal(r.status, 'scored');
		close(r.coverage, 0.6, 1e-9);
		close(r.criteria.freshness.rating, 1);
		assert.equal(r.criteria.source.rating, null);
		assert.equal(r.criteria.methodology.rating, null);
		close(r.criteria.accuracy.rating, 2);
		close(r.criteria.provenance.rating, 2);
		close(r.score, 33.3);
		assert.equal(r.band, 'Low');
		for (const c of CRITERIA) assert.ok(r.criteria[c].rationale.length > 20, c);
	});

	it('missing, null or non-object metadata is "Insufficient metadata" and never throws', () => {
		for (const m of [undefined, null, {}, [], "text", 42, { "content_date": null, "sources": 7, "cautions": {} }]) {
			const r = score(m);
			assert.equal(r.status, 'insufficient_metadata');
			assert.equal(r.score, null);
			assert.match(r.reason ?? '', /Insufficient metadata/);
		}
	});

	it('missing required fields are flagged for the geography lead and left N/A, not rated 1', () => {
		const r = score(PARTIAL);
		const missing = r.completeness.filter(f => f.issue === 'missing').map(f => f.field).sort();
		assert.deepEqual(missing, ["description", "learn_more_url", "license", "suggested_citation"]);
		// The missing fields leave their criteria N/A; they are not rated 1.
		assert.equal(r.criteria.methodology.rating, null);
		for (const c of CRITERIA)
			for (const e of r.criteria[c].evidence) assert.ok(e.rating === null || e.rating >= 1);
	});
});

describe('N/A renormalisation and the 60% coverage rule', () => {
	it('a criterion without evidence is left out and the rest are renormalised', () => {
		const r = score(PARTIAL);
		close(r.coverage, 0.8, 1e-9);
		// F 5, S 4, A 3, P 4 over the four rated criteria: 100 * 16 / 20.
		close(r.score, 80);
	});

	it('below 60% coverage returns "Insufficient metadata" with the reason', () => {
		const r = score({ "content_date": "2024", "cautions": "Counts exclude private schools." });
		close(r.coverage, 0.4, 1e-9);
		assert.equal(r.status, 'insufficient_metadata');
		assert.equal(r.score, null);
		assert.match(r.reason ?? '', /40%.*60%/);
		assert.match(r.reason ?? '', /Source credibility/);
		// Ratings and evidence are still returned for review.
		close(r.criteria.freshness.rating, 4.5);
	});

	it('exactly 60% coverage is scored', () => {
		assert.equal(score(WEAK).status, 'scored');
	});

	it('criterion weights live in one config and can be overridden', () => {
		const r = score(PARTIAL, { "criterion_weights": { "freshness": 0 } });
		// Remaining weights renormalise to 0.25 each; S, A, P are rated.
		close(r.coverage, 0.75, 1e-9);
		close(r.score, 100 * (4 + 3 + 4) / 3 / 5);
		assert.throws(() => score(PARTIAL, { "criterion_weights": { "accuracy": -1 } }), RangeError);
		assert.throws(() => score(PARTIAL, { "criterion_weights": { "freshness": 0, "source": 0, "methodology": 0, "accuracy": 0, "provenance": 0 } }), RangeError);
	});
});

describe('freshness', () => {
	it('declines gradually: 0.5 per year after the first, floor 1, no cliff', () => {
		const ratings = Array.from({ "length": 13 }, (_, age) => freshness_rating(age));
		assert.deepEqual(ratings, [5, 5, 4.5, 4, 3.5, 3, 2.5, 2, 1.5, 1, 1, 1, 1]);
		for (let i = 1; i < ratings.length; i++) {
			const drop = (ratings[i - 1] as number) - (ratings[i] as number);
			assert.ok(drop >= 0 && drop <= 0.5, `age ${i}: drop ${drop}`);
		}
	});

	it('marks the five-year rule from the content date, without zeroing the rating', () => {
		const five = score({ ...STRONG, "content_date": "2021" });
		const six = score({ ...STRONG, "content_date": "2020" });
		assert.equal(five.freshness.exceeds_five_year_rule, false);
		assert.equal(six.freshness.exceeds_five_year_rule, true);
		close(five.criteria.freshness.rating, 3);
		close(six.criteria.freshness.rating, 2.5);
	});

	it('a documented census-style exception measures age against its own update cycle', () => {
		const census = { ...PARTIAL, "content_date": "2018" };
		const plain = score(census);
		const excepted = score(census, { "freshness_exception": { "update_cycle_years": 10, "reason": "National census, 10-year cycle" } });
		close(plain.criteria.freshness.rating, 1.5);       // 8 years old
		close(excepted.criteria.freshness.rating, 3.5);    // 8 of 10 years = 4 on the 5-year scale
		assert.equal(plain.freshness.exceeds_five_year_rule, true);
		assert.equal(excepted.freshness.exceeds_five_year_rule, false);
		assert.match(ev(excepted, "content_date.age").rationale, /census/);
	});

	it('data marked as the latest available is not rated down for its age', () => {
		const old = { ...PARTIAL, "content_date": "2010" };
		const plain = score(old);
		const latest = score(old, { "latest_available": true });
		close(plain.criteria.freshness.rating, 1);
		close(latest.criteria.freshness.rating, 5);
		assert.equal(latest.freshness.age_years, 16);          // the real age is still reported
		assert.equal(latest.freshness.exceeds_five_year_rule, false);
		assert.match(ev(latest, "content_date.age").rationale, /latest available/);
		for (const c of CRITERIA)
			if (c !== 'freshness') assert.equal(latest.criteria[c].rating, plain.criteria[c].rating);
	});

	it('the latest-available mark never invents a date', () => {
		for (const d of [undefined, "circa 2010", "2040"])
			assert.equal(score({ ...PARTIAL, "content_date": d }, { "latest_available": true }).criteria.freshness.rating, null);
	});

	it('the latest-available mark applies per dataset in an analysis, also after a cached score', () => {
		const metadata = { ...PARTIAL, "content_date": "2010" };
		const base = { "id": "a", metadata, "weight": 1, "role": "scoring" as const };
		const before = score_analysis([base], opts).score as number;
		const marked = score_analysis([{ ...base, "latest_available": true }, { ...base, "id": "b" }], opts);
		assert.ok((marked.datasets[0]?.score as number) > before);
		assert.equal(marked.datasets[1]?.score, before);
	});

	it('publication date can be switched on for every dataset', () => {
		const m = { ...PARTIAL, "content_date": "2018", "publication_date": "2023" };   // ages 8 and 3
		close(score(m).criteria.freshness.rating, 1.5);
		close(score(m, { "publication_date_rule": "always" }).criteria.freshness.rating, 0.7 * 1.5 + 0.3 * 4);
		// No publication date: nothing changes.
		const none = { ...PARTIAL, "content_date": "2018" };
		assert.equal(score(none, { "publication_date_rule": "always" }).score, score(none).score);
	});

	it('exceptions are looked up by dataset id or category; text hints are only reported', () => {
		const rules = [{ "categories": ["census-population"], "update_cycle_years": 10, "reason": "census" }];
		assert.deepEqual(find_freshness_exception(rules, { "category": "census-population" }), { "update_cycle_years": 10, "reason": "census" });
		assert.equal(find_freshness_exception(rules, { "category": "schools" }), null);

		const r = score({ ...PARTIAL, "content_date": "2011", "cautions": "This is the latest census available for the country." });
		assert.equal(r.freshness.exception, null);
		assert.match(r.freshness.exception_hint ?? '', /latest census|census/i);
		close(r.criteria.freshness.rating, 1);
	});

	it('reads year-only values, numbers and ranges (end year)', () => {
		assert.deepEqual(parse_year("2022"), { "kind": "year", "start": 2022, "end": 2022, "raw": "2022" });
		assert.deepEqual(parse_year(2019), { "kind": "year", "start": 2019, "end": 2019, "raw": "2019" });
		assert.deepEqual(parse_year("2018 – 2023"), { "kind": "range", "start": 2018, "end": 2023, "raw": "2018 – 2023" });
		for (const bad of ["2019/20", "circa 2010", "2023-2019", "12/03/2021", "1850", "yes"])
			assert.equal(parse_year(bad).kind, 'malformed', bad);
		assert.equal(parse_year(null).kind, 'missing');
	});

	it('a range uses the end year; publication date then counts 30%', () => {
		const r = score({ ...PARTIAL, "content_date": "2018-2023", "publication_date": "2025" });
		close(ev(r, "content_date.age").rating, 4);        // 2023 is 3 years old
		close(ev(r, "publication_date.age").rating, 5);
		close(r.criteria.freshness.rating, 0.7 * 4 + 0.3 * 5);
		assert.ok(r.completeness.some(f => f.field === 'content_date' && f.issue === 'legacy_date_range'));
	});

	it('a single content year counts 100%: publication date is shown but not scored', () => {
		const r = score({ ...PARTIAL, "content_date": "2015", "publication_date": "2025" });
		assert.equal(ev(r, "publication_date.age").rating, null);
		close(r.criteria.freshness.rating, freshness_rating(11));
	});

	it('future and malformed dates are N/A and flagged, never rated', () => {
		const future = score({ ...PARTIAL, "content_date": "2030" });
		assert.equal(ev(future, "content_date.age").rating, null);
		assert.ok(future.completeness.some(f => f.issue === 'future_date'));

		const future_with_pub = score({ ...PARTIAL, "content_date": "2030", "publication_date": "2024" });
		close(future_with_pub.criteria.freshness.rating, 4.5);  // falls back on the publication year (2 years old)
		assert.ok(future_with_pub.completeness.some(f => f.issue === 'publication_before_content'));

		const bad = score({ ...PARTIAL, "content_date": "circa 2010" });
		assert.equal(bad.criteria.freshness.rating, null);
		assert.ok(bad.completeness.some(f => f.field === 'content_date' && f.issue === 'malformed'));
	});

	it('never uses created or updated dates', () => {
		const r = score({ "sources": "Ministry of Energy", "created": "2026-01-01", "updated": "2026-06-01", "created_at": "2026", "updated_at": "2026", "cautions": "Covers grid lines above 11 kV only." });
		assert.equal(r.criteria.freshness.rating, null);
		assert.equal(r.freshness.content_year, null);
	});
});

describe('primary, secondary and simulated data', () => {
	it('primary data in sources rates 5, with the matching phrase as evidence', () => {
		const c = classify_source({ "sources": "Primary survey in Chatra and Ranchi district in the state." });
		assert.equal(c.type, 'primary');
		assert.deepEqual(c.signals[0], { "signal": "primary", "field": "sources", "matched": "Primary survey" });
		close(ev(score({ ...PARTIAL, "sources": "Primary survey in Chatra district" }), "sources.type").rating, 5);
	});

	it('a named provider is secondary (4); a WRI name or link alone is not primary', () => {
		for (const s of ["Kenya National Bureau of Statistics", "Accessed from Resource Watch https://www.wri.org", "Forest Atlas by WRI"]) {
			const c = classify_source({ "sources": s });
			assert.equal(c.type, 'secondary', s);
			close(ev(score({ ...PARTIAL, "sources": s }), "sources.type").rating, 4);
		}
	});

	it('a primary claim in cautions or description needs a collection statement', () => {
		assert.equal(classify_source({ "sources": "WRI", "description": "The data was collected through primary data collection efforts by CREEC." }).type, 'primary');
		assert.equal(classify_source({ "sources": "OpenStreetMap", "cautions": "They may require field visit to confirm the accuracy." }).type, 'crowd_sourced');
		assert.equal(classify_source({ "sources": "Ministry", "description": "Some sites come from earlier studies and field visits." }).type, 'secondary');
	});

	it('modelled data confirmed in cautions is adjusted by 0.75; description alone is only "possible"', () => {
		const confirmed = classify_source({ "sources": "Global Wind Atlas", "cautions": "The Global Wind Atlas uses two major modeling components." });
		assert.equal(confirmed.simulated, 'confirmed');
		assert.ok(confirmed.signals.some(s => s.signal === 'simulated' && s.field === 'cautions' && s.matched === 'modeling'));
		close(ev(score({ ...PARTIAL, "sources": "Global Wind Atlas", "cautions": "Wind speeds are modelled at 250 m." }), "sources.type").rating, 3);

		const possible = classify_source({ "sources": "Ministry of Agriculture", "description": "Yields are estimated for each district." });
		assert.equal(possible.simulated, 'possible');
		close(ev(score({ ...PARTIAL, "sources": "Ministry of Agriculture", "description": "Yields are estimated for each district." }), "sources.type").rating, 4);
	});

	it('negations do not count as modelled ("measured, not modelled")', () => {
		assert.equal(classify_source({ "sources": "Utility", "cautions": "Readings are metered, not modelled." }).simulated, 'none');
	});

	it('crowd-sourced data rates 3', () => {
		const r = score({ ...PARTIAL, "sources": "OpenStreetMap contributors" });
		assert.equal(r.source.type, 'crowd_sourced');
		close(ev(r, "sources.type").rating, 3);
	});

	it('the classification does not depend on which geography or organisation it is', () => {
		const a = score({ ...PARTIAL, "sources": "Uganda Bureau of Statistics" });
		const b = score({ ...PARTIAL, "sources": "Instituto Nacional de Estatística" });
		assert.equal(ev(a, "sources.type").rating, ev(b, "sources.type").rating);
	});
});

describe('cautions, description and links', () => {
	it('a documented limitation in cautions rates 3; absent cautions are N/A, not proof of accuracy', () => {
		close(ev(score(PARTIAL), "cautions.limitations").rating, 3);
		const none = score({ ...PARTIAL, "cautions": "" });
		assert.equal(none.criteria.accuracy.rating, null);
		assert.match(ev(none, "cautions.limitations").rationale, /not taken as proof/);
	});

	it('cautions: an explicit gap rates 2, a quantified validation 5', () => {
		close(ev(score({ ...PARTIAL, "cautions": "The data has been sourced from partners and is not verified manually." }), "cautions.limitations").rating, 2);
		close(ev(score({ ...PARTIAL, "cautions": "Not all points have been validated." }), "cautions.limitations").rating, 2);
		close(ev(score({ ...PARTIAL, "cautions": "Overall accuracy of 87% against ground-truth samples." }), "cautions.limitations").rating, 5);
	});

	it('cautions weigh more than description in accuracy (70 / 30)', () => {
		const r = score({ ...PARTIAL, "description": "Accuracy was checked by the provider." });
		close(r.criteria.accuracy.rating, 0.7 * 3 + 0.3 * 4);
	});

	it('license text or placeholders in cautions are not evidence, and are flagged', () => {
		const lic = score({ ...PARTIAL, "cautions": "Some rights reserved. This work is made available under the Creative Commons Attribution 4.0 licence." });
		assert.equal(lic.criteria.accuracy.rating, null);
		assert.ok(lic.completeness.some(f => f.issue === 'license_text_in_cautions'));

		// Real Kenya and AAG notices, shortened: every sentence is about reuse.
		for (const notice of [
			"Some rights reserved. This work is made available under the Attribution-Noncommercial 4.0 International (CC BY-NC 4.0). Users wishing to reuse material from this work are responsible for obtaining permission from the copyright holder. Subscription correspondence may be addressed to the library.",
			"All rights reserved. Published by the Association of American Geographers. Any opinions expressed do not necessarily reflect the views or policies of the publisher.",
		]) assert.equal(score({ ...PARTIAL, "cautions": notice }).criteria.accuracy.rating, null, notice);

		// A mining "licence polygon" caution is a real limitation.
		close(score({ ...PARTIAL, "cautions": "A licence polygon is a legal perimeter, not the footprint of an operating mine: most of the area may be unexplored." }).criteria.accuracy.rating, 3);

		const na = score({ ...PARTIAL, "cautions": "N/A" });
		assert.equal(na.criteria.accuracy.rating, null);
		assert.ok(na.completeness.some(f => f.field === 'cautions' && f.issue === 'placeholder'));
	});

	it('a description with no method wording is N/A, not low', () => {
		const r = score({ ...PARTIAL, "description": "Location of schools in the county." });
		assert.equal(ev(r, "description.method").rating, null);
		assert.equal(r.criteria.methodology.rating, null);
	});

	it('a description that is not in English is not keyword-scored', () => {
		const r = score({ ...PARTIAL, "description": "Les données sont collectées par le ministère et sont mises à jour pour les provinces avec une enquête." });
		assert.equal(ev(r, "description.method").rating, null);
		assert.match(ev(r, "description.method").rationale, /English/);
	});

	it('translations stored beside the metadata do not change the score', () => {
		const base = score(STRONG);
		const translated = score({ ...STRONG, "description_translations": { "fr": "Description traduite" }, "cautions_translations": { "fr": "Avertissements" } });
		assert.equal(translated.score, base.score);
	});

	it('learn-more links: a document link rates 5, a provider page 4, a broken or EAE link N/A', () => {
		close(ev(score({ ...PARTIAL, "learn_more_url": "https://doi.org/10.1038/s41597-022-01493-1" }), "learn_more_url.method_document").rating, 5);
		close(ev(score({ ...PARTIAL, "learn_more_url": "globalwindatlas.info" }), "learn_more_url.method_document").rating, 4);
		assert.equal(ev(score({ ...PARTIAL, "learn_more_url": "see website" }), "learn_more_url.provider_link").rating, null);
		assert.equal(ev(score({ ...PARTIAL, "learn_more_url": "https://www.energyaccessexplorer.org/about" }), "learn_more_url.provider_link").rating, null);
	});
});

describe('fields that are never scored', () => {
	it('a missing download URL changes nothing and is not flagged', () => {
		const without: Record<string, unknown> = { ...STRONG };
		delete without['download_original_url'];
		const a = score(STRONG);
		const b = score(without);
		assert.equal(b.score, a.score);
		assert.equal(b.coverage, a.coverage);
		assert.ok(!b.completeness.some(f => f.field === 'download_original_url'));
	});

	it('license present, restricted or absent has no effect on the score', () => {
		const scores = ["CC BY 4.0", "CC BY-NC 4.0", "All rights reserved. Not for redistribution.", "", null].map(l => score({ ...STRONG, "license": l }).score);
		assert.equal(new Set(scores).size, 1);
		assert.ok(score({ ...STRONG, "license": null }).completeness.some(f => f.field === 'license' && f.issue === 'missing'));
	});

	it('no criterion reads license, download link or spatial resolution', () => {
		const scored: readonly string[] = Object.values(ASPECT_FIELD);
		for (const f of ["license", "download_original_url", "spatial_resolution", "created", "updated"])
			assert.ok(!scored.includes(f), f);
	});
});

describe('field reuse across criteria', () => {
	it('within-criterion weights add up to 100% in both variants', () => {
		for (const v of ["reuse", "once"] as const)
			for (const c of CRITERIA) {
				const sum = Object.values(FIELD_WEIGHTS[v][c]).reduce((a: number, b) => a + (b ?? 0), 0);
				assert.ok(Math.abs(sum - 1) < 1e-9, `${v} ${c}: ${sum}`);
			}
	});

	it('no criterion uses the same field twice (no double counting inside a criterion)', () => {
		for (const v of ["reuse", "once"] as const)
			for (const c of CRITERIA) {
				const fields = (Object.keys(FIELD_WEIGHTS[v][c]) as Aspect[]).map(a => ASPECT_FIELD[a]);
				assert.equal(new Set(fields).size, fields.length, `${v} ${c}`);
			}
	});

	it('"once" uses each field in one criterion; "reuse" lets a field feed several', () => {
		const uses = (v: "reuse" | "once") => {
			const n = new Map<FieldKey, number>();
			for (const c of CRITERIA)
				for (const a of Object.keys(FIELD_WEIGHTS[v][c]) as Aspect[]) n.set(ASPECT_FIELD[a], (n.get(ASPECT_FIELD[a]) ?? 0) + 1);
			return n;
		};
		for (const [f, n] of uses("once")) assert.equal(n, 1, f);
		assert.equal(uses("reuse").get("sources"), 2);
		assert.equal(uses("reuse").get("suggested_citation"), 2);
	});

	it('a citation that repeats the sources is counted once inside a criterion', () => {
		const same = "Hulley, G., Hook, S. (2023). VIIRS/NPP Land Surface Temperature Daily L3 Global 1km. NASA EOSDIS.";
		const r = score({ ...PARTIAL, "sources": same, "suggested_citation": `${same} Date Accessed: [Date]` });
		assert.equal(ev(r, "suggested_citation.attribution").rating, null);
		assert.equal(ev(r, "suggested_citation.traceability").rating, null);
		assert.match(ev(r, "suggested_citation.attribution").rationale, /counted once/);
		// With each field used once, citation and sources never share a
		// criterion, so the citation counts in provenance.
		const once = score({ ...PARTIAL, "sources": same, "suggested_citation": same }, { "variant": "once" });
		close(ev(once, "suggested_citation.traceability").rating, 5);
	});

	it('a citation naming the provider and EAE is stronger than the EAE boilerplate alone', () => {
		const provider = score({ ...PARTIAL, "suggested_citation": `Uganda Bureau of Statistics (2024). ${BOILERPLATE}` });
		const boiler = score({ ...PARTIAL, "suggested_citation": BOILERPLATE });
		close(ev(provider, "suggested_citation.traceability").rating, 5);
		close(ev(boiler, "suggested_citation.traceability").rating, 2);
		close(ev(provider, "suggested_citation.attribution").rating, 5);
		assert.equal(ev(boiler, "suggested_citation.attribution").rating, null);
		assert.ok(boiler.completeness.some(f => f.issue === 'boilerplate_citation_only'));
	});

	it('both variants score the same metadata; the "once" variant ignores the reused aspects', () => {
		const reuse = score(STRONG, { "variant": "reuse" });
		const once = score(STRONG, { "variant": "once" });
		close(once.criteria.source.rating, 5);       // sources type only
		close(once.criteria.accuracy.rating, 5);     // cautions only
		close(reuse.criteria.source.rating, 4.8);
		assert.equal(once.variant, 'once');
		assert.notEqual(once.score, null);
	});
});

describe('combined assessment for the analysis', () => {
	const entry = (id: string, metadata: unknown, weight: number, role: AnalysisEntry["role"] = "scoring"): AnalysisEntry =>
		({ id, "name": id, metadata, weight, role });

	it('averages dataset scores by analysis weight; filters are listed but not counted', () => {
		const strong = score(STRONG).score as number;
		const weak = score(WEAK).score as number;
		const a = score_analysis([
			entry("strong", STRONG, 0.5),
			entry("weak", WEAK, 0.3),
			entry("empty", {}, 0.2),
			entry("filter", WEAK, 0, "filter"),
		], opts);
		assert.equal(a.status, 'scored');
		close(a.assessed_weight_share, 0.8, 1e-9);
		close(a.score, (0.5 * strong + 0.3 * weak) / 0.8);
		assert.deepEqual(a.weakest, { "id": "weak", "name": "weak", "score": weak });
		assert.equal(a.filters.length, 1);
		assert.equal(a.datasets.length, 3);
		assert.equal(a.completeness["license:missing"], 3);
	});

	it('recalculates on add and remove, and withholds below 60% of the analysis weight', () => {
		const list = [entry("strong", STRONG, 0.5), entry("weak", WEAK, 0.3), entry("empty", {}, 0.2)];
		const removed = score_analysis(list.filter(e => e.id !== 'strong'), opts);
		close(removed.assessed_weight_share, 0.6, 1e-9);
		assert.equal(removed.score, score(WEAK).score);

		const only_empty = score_analysis([entry("empty", {}, 0.2), entry("weak", WEAK, 0.1)], opts);
		assert.equal(only_empty.status, 'insufficient_metadata');
		assert.match(only_empty.reason ?? '', /33%.*60%.*empty/);
	});

	it('handles no inputs and all-zero weights', () => {
		assert.equal(score_analysis([], opts).status, 'no_scoring_inputs');
		assert.equal(score_analysis([entry("f", STRONG, 0, "filter")], opts).status, 'no_scoring_inputs');
		const eq = score_analysis([entry("a", STRONG, 0), entry("b", WEAK, 0)], opts);
		assert.equal(eq.weighting, 'equal_fallback');
		close(eq.score, ((score(STRONG).score as number) + (score(WEAK).score as number)) / 2);
	});

	it('caches dataset scores per metadata object and options', () => {
		const md = { ...STRONG };
		const a = score_dataset_cached({ "metadata": md }, opts);
		assert.equal(score_dataset_cached({ "metadata": md }, opts), a);
		assert.notEqual(score_dataset_cached({ "metadata": md }, { "reference_year": 2030 }), a);
		assert.notEqual(score_dataset_cached({ "metadata": md }, { ...opts, "variant": "once" }), a);
	});

	it('does not touch the priority analysis: the module only imports its config', () => {
		const src = readFileSync(new URL('../src/confidence.ts', import.meta.url), 'utf8');
		const imports = [...src.matchAll(/from\s+'([^']+)'/g)].map(m => m[1]);
		assert.deepEqual(imports, ['./confidence-config.ts']);
	});
});

// ------------------------------------------------- real public EAE metadata

interface FixtureRow {
	readonly id: string;
	readonly name: string | null;
	readonly geography: string;
	readonly category: string | null;
	readonly metadata: Record<string, unknown>;
}

const fixture = JSON.parse(readFileSync(new URL('./fixtures/confidence-sample.json', import.meta.url), 'utf8')) as { readonly datasets: readonly FixtureRow[] };

function find(geography: string, name: string): FixtureRow {
	const d = fixture.datasets.find(x => x.geography === geography && x.name === name);
	if (!d) throw new Error(`${geography} ${name} not in fixture`);
	return d;
}

describe('real public EAE metadata', () => {
	it('every dataset is scored or withheld with a reason, and evidence stays within 1..5', () => {
		const g = globalThis as unknown as Record<string, unknown>;
		const real_fetch = g['fetch'];
		let fetched = 0;
		g['fetch'] = () => {
			fetched++;
			throw new Error('no network');
		};

		try {
			assert.ok(fixture.datasets.length >= 100);
			for (const d of fixture.datasets) {
				for (const variant of ["reuse", "once"] as const) {
					const r = score_dataset({ "dataset_id": d.id, "name": d.name, "metadata": d.metadata }, { ...opts, variant });
					if (r.status === 'scored') {
						assert.ok(r.coverage >= 0.6 && r.score !== null && r.score >= 20 && r.score <= 100, d.id);
					}
					else {
						assert.match(r.reason ?? '', /Insufficient metadata/, d.id);
					}
					for (const c of CRITERIA) {
						assert.ok(r.criteria[c].rationale.length > 0);
						for (const e of r.criteria[c].evidence)
							assert.ok(e.rating === null || (e.rating >= 1 && e.rating <= 5), `${d.id} ${e.aspect} ${e.rating}`);
					}
				}
			}
			assert.equal(fetched, 0, 'no link may be fetched');
		}
		finally {
			g['fetch'] = real_fetch;
		}
	});

	it('Jharkhand solar survey is primary data', () => {
		const d = find("Jharkhand (India, adm1)", "solar-survey");
		assert.equal(classify_source(d.metadata).type, 'primary');
	});

	it('Assam land surface temperature: 12-year-old content, citation repeats sources', () => {
		const d = find("Assam (India, adm1)", "average-day-land-surface-temperature-2014");
		const r = score_dataset({ "metadata": d.metadata }, opts);
		close(r.criteria.freshness.rating, 1);
		assert.equal(r.freshness.exceeds_five_year_rule, true);
		assert.equal(ev(r, "suggested_citation.attribution").rating, null);
	});

	it('Mizoram NREGA: sparse metadata is scored at exactly 60% coverage and flagged', () => {
		const d = find("Mizoram (India, adm1)", "nrega-families-employed");
		const r = score_dataset({ "metadata": d.metadata }, opts);
		close(r.coverage, 0.6, 1e-9);
		const flagged = r.completeness.map(f => `${f.field}:${f.issue}`);
		for (const f of ["license:missing", "learn_more_url:missing", "cautions:missing", "suggested_citation:boilerplate_citation_only"])
			assert.ok(flagged.includes(f), f);
	});

	it('Global Wind Atlas layers are confirmed modelled data', () => {
		const wind = fixture.datasets.filter(d => /global wind atlas uses two major modeling/i.test(String(d.metadata['cautions'] ?? '')));
		assert.ok(wind.length > 0);
		for (const d of wind) assert.equal(classify_source(d.metadata).simulated, 'confirmed', d.id);
	});
});

describe('reading the tool\'s dataset objects', () => {
	const OLD = { ...STRONG, "content_date": '2010' };
	const layer = (id: string, metadata: unknown) => ({ id, "dataset_id": `uuid-${id}`, "name": id, "category": { "name": 'census' }, metadata });
	const run = (metadata: unknown) => score_analysis(analysis_entries([layer('a', metadata)], { "a": 1 }, () => false), opts);

	it('carries the ids, weight, role and metadata over', () => {
		const [a, b] = analysis_entries([layer('a', OLD), layer('b', OLD)], { "a": 0.5, "b": NaN }, l => l.id === 'b');

		assert.deepEqual(a, { "id": 'a', "dataset_id": 'uuid-a', "name": 'a', "category": 'census', "metadata": OLD, "weight": 0.5, "role": 'scoring', "latest_available": false });
		assert.equal(b?.role, 'filter');
		assert.equal(b?.weight, 0);
	});

	it('the CMS "latest available" tick stops age from lowering the score', () => {
		const plain = run(OLD);
		const ticked = run({ ...OLD, "latest_available": true });

		assert.equal(ticked.datasets[0]?.result.criteria.freshness.rating, 5);
		assert.ok((ticked.score as number) > (plain.score as number));
	});

	it('only a real true counts as ticked', () => {
		const plain = run(OLD).score;
		for (const v of [false, null, undefined, 'true', 'on', 1]) assert.equal(run({ ...OLD, "latest_available": v }).score, plain, String(v));
	});

	it('a dataset without metadata is taken as empty, not as an error', () => {
		assert.equal(run(null).status, 'insufficient_metadata');
		assert.equal(run(undefined).status, 'insufficient_metadata');
	});
});

describe('performance', () => {
	it('scores thousands of selected datasets quickly, and add/remove is near-instant', (t) => {
		const N = 5000;
		const entries: AnalysisEntry[] = Array.from({ "length": N }, (_, i) => {
			const d = fixture.datasets[i % fixture.datasets.length] as FixtureRow;
			return { "id": `ds-${i}`, "name": d.name, "metadata": structuredClone(d.metadata), "weight": 1 + (i % 5), "role": "scoring" };
		});

		let t0 = performance.now();
		const cold = score_analysis(entries, opts);
		const cold_ms = performance.now() - t0;

		const toggles = 200;
		t0 = performance.now();
		let current = entries;
		for (let i = 0; i < toggles; i++) {
			current = i % 2 ? entries : entries.filter((_, j) => j !== i);
			score_analysis(current, opts);
		}
		const warm_ms = (performance.now() - t0) / toggles;

		t.diagnostic(`cold: ${N} datasets in ${cold_ms.toFixed(1)} ms (${(cold_ms / N * 1000).toFixed(1)} µs each)`);
		t.diagnostic(`warm add/remove with ${N} selected: ${warm_ms.toFixed(2)} ms per recalculation`);

		assert.notEqual(cold.score, null);
		assert.ok(cold_ms < 5000, `cold ${cold_ms} ms`);
		assert.ok(warm_ms < 50, `warm ${warm_ms} ms`);
	});
});
