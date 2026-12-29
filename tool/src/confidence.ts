// Data Quality Score (confidence matrix, Method A) with multiple metadata
// fields per criterion.
//
// Pure and deterministic: metadata in, ratings, evidence and rationale out.
// No network, no app state, no DOM. Nothing here changes the priority score,
// the analysis result or the ranking; the score is extra information shown
// next to them, and it is not a probability that the result is correct.
//
// All weights, thresholds and term lists are in confidence-config.ts.
// The method is written up in docs/confidence-multi-field.md.

import {
	ASPECT_FIELD,
	CONFIDENCE_BANDS,
	CRITERIA,
	CRITERION_LABELS,
	DEFAULT_CRITERION_WEIGHTS,
	FIELD_WEIGHTS,
	FRESHNESS,
	FRESHNESS_EXCEPTIONS,
	METHODOLOGY_VERSION,
	MIN_ASSESSED_ANALYSIS_WEIGHT,
	MIN_ASSESSMENT_COVERAGE,
	PUBLICATION_DATE_RULE,
	RATING_MAX,
	RATING_MIN,
	REQUIRED_FIELDS,
	SIMULATED_MULTIPLIER,
	SOURCE_TYPE_RATING,
	TERMS,
	type Aspect,
	type Criterion,
	type FieldKey,
	type FreshnessExceptionRule,
	type PublicationDateRule,
} from './confidence-config.ts';

// ------------------------------------------------------------------ types

export type Variant = "reuse" | "once";

/** One rule applied to one field. */
export interface Evidence {
	readonly aspect: Aspect;
	readonly field: FieldKey;
	/** 1..5, or null when the field gives no evidence for this question. */
	readonly rating: number | null;
	/** The field's own text (trimmed; long text is shortened). */
	readonly excerpt: string | null;
	/** The exact phrase that triggered the rule, when there is one. */
	readonly matched: string | null;
	readonly rationale: string;
}

export interface CriterionResult {
	readonly criterion: Criterion;
	readonly label: string;
	/** This criterion's share of the dataset score (0..1). */
	readonly weight: number;
	/** 1..5, or null (N/A) when no field gives evidence. */
	readonly rating: number | null;
	/** Share of the within-criterion field weight that had evidence (0..1). */
	readonly field_coverage: number;
	readonly evidence: readonly Evidence[];
	readonly rationale: string;
}

export type SourceType = "primary" | "secondary" | "crowd_sourced" | "unknown";
export type SimulatedStatus = "confirmed" | "possible" | "none";

export interface SourceSignal {
	readonly signal: "primary" | "crowd_sourced" | "simulated";
	readonly field: FieldKey;
	readonly matched: string;
}

export interface SourceClassification {
	readonly type: SourceType;
	readonly simulated: SimulatedStatus;
	readonly signals: readonly SourceSignal[];
	readonly rationale: string;
}

export interface FreshnessException {
	readonly update_cycle_years: number;
	readonly reason: string;
}

export interface FreshnessDetail {
	readonly reference_year: number;
	readonly content_year: number | null;
	readonly content_is_range: boolean;
	readonly publication_year: number | null;
	readonly age_years: number | null;
	readonly exceeds_five_year_rule: boolean;
	readonly exception: FreshnessException | null;
	/** Marked as the latest available data, so age does not lower the rating. */
	readonly latest_available: boolean;
	/** Text that may describe an exception. Reported, never applied. */
	readonly exception_hint: string | null;
}

export type CompletenessIssue =
	| "missing"
	| "placeholder"
	| "malformed"
	| "future_date"
	| "legacy_date_range"
	| "publication_before_content"
	| "license_text_in_cautions"
	| "boilerplate_citation_only";

export interface CompletenessFlag {
	readonly field: string;
	readonly issue: CompletenessIssue;
	readonly detail: string;
}

export interface DatasetConfidence {
	readonly methodology_version: string;
	readonly variant: Variant;
	readonly dataset_id: string | null;
	readonly name: string | null;
	readonly status: "scored" | "insufficient_metadata";
	/** 20..100 (1/5 maps to 20), or null when withheld. */
	readonly score: number | null;
	readonly band: string | null;
	/** Share of criterion weight with evidence (0..1). */
	readonly coverage: number;
	readonly criteria: Readonly<Record<Criterion, CriterionResult>>;
	readonly source: SourceClassification;
	readonly freshness: FreshnessDetail;
	/** For the geography lead. The list adds no penalty of its own. */
	readonly completeness: readonly CompletenessFlag[];
	readonly reason: string | null;
}

export interface ScoreOptions {
	readonly variant?: Variant;
	/** The year ages are measured from. Defaults to the current year. */
	readonly reference_year?: number;
	readonly criterion_weights?: Readonly<Partial<Record<Criterion, number>>>;
	readonly freshness_exception?: FreshnessException | null;
	/** A person has confirmed that nothing newer exists (never read from text). */
	readonly latest_available?: boolean;
	/** Overrides PUBLICATION_DATE_RULE. */
	readonly publication_date_rule?: PublicationDateRule;
}

export interface DatasetInput {
	readonly dataset_id?: string | null;
	readonly name?: string | null;
	/** The raw (untranslated) metadata object, as loaded with the dataset. */
	readonly metadata: unknown;
}

// ---------------------------------------------------------------- helpers

type Meta = Readonly<Record<string, unknown>>;

function as_meta(x: unknown): Meta {
	return (x && typeof x === 'object' && !Array.isArray(x)) ? x as Meta : {};
}

/** A field as trimmed text ('' when missing, null or not text). */
function field_text(m: Meta, key: string): string {
	const v = m[key];
	if (typeof v === 'string') return v.trim();
	if (typeof v === 'number' && Number.isFinite(v)) return String(v);
	return '';
}

const EXCERPT_MAX = 240;

function excerpt(s: string): string | null {
	if (!s) return null;
	const flat = s.replace(/\s+/g, ' ');
	return flat.length > EXCERPT_MAX ? `${flat.slice(0, EXCERPT_MAX - 1)}…` : flat;
}

function first_match(re: RegExp, s: string): string | null {
	return s.match(re)?.[0] ?? null;
}

function letters(s: string): number {
	return (s.match(/\p{L}/gu) ?? []).length;
}

function norm(s: string): string {
	return s.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, '');
}

function clamp(x: number, lo: number, hi: number): number {
	return Math.min(hi, Math.max(lo, x));
}

function round(x: number, digits: number): number {
	const f = 10 ** digits;
	return Math.round(x * f) / f;
}

function fmt(x: number): string {
	return round(x, 2).toFixed(x % 1 === 0 ? 0 : 1);
}

function evidence(aspect: Aspect, rating: number | null, text: string, matched: string | null, rationale: string): Evidence {
	return {
		"aspect":    aspect,
		"field":     ASPECT_FIELD[aspect],
		"rating":    rating === null ? null : round(clamp(rating, RATING_MIN, RATING_MAX), 2),
		"excerpt":   excerpt(text),
		"matched":   matched,
		"rationale": rationale,
	};
}

// ------------------------------------------------------------------ dates

export interface ParsedYear {
	readonly kind: "missing" | "malformed" | "year" | "range";
	readonly start: number | null;
	readonly end: number | null;
	readonly raw: string;
}

/**
 * Reads a year field: "2022", "2018-2023" (also with an en dash or slash),
 * or a number. Everything else is malformed. A range uses its end year.
 */
export function parse_year(value: unknown): ParsedYear {
	const raw = (typeof value === 'number' && Number.isFinite(value)) ? String(value) :
		(typeof value === 'string' ? value.trim() : '');

	if (!raw) return { "kind": "missing", "start": null, "end": null, raw };

	const m = raw.match(/^(\d{4})(?:\s*[-–—/]\s*(\d{4}))?$/);
	if (!m) return { "kind": "malformed", "start": null, "end": null, raw };

	const start = Number(m[1]);
	const end = m[2] ? Number(m[2]) : start;
	if (start < 1900 || end > 2200 || end < start)
		return { "kind": "malformed", "start": null, "end": null, raw };

	return { "kind": m[2] && end !== start ? "range" : "year", start, end, raw };
}

/**
 * Gradual decline: full rating up to one year old, then minus 0.5 per year,
 * never below 1. With a documented exception the age is measured against the
 * dataset's own update cycle (a 10-year census at 8 years counts as 4).
 */
export function freshness_rating(age_years: number, update_cycle_years: number = FRESHNESS.policy_cycle_years): number {
	const cycle = update_cycle_years > 0 ? update_cycle_years : FRESHNESS.policy_cycle_years;
	const effective = Math.max(0, age_years) * FRESHNESS.policy_cycle_years / cycle;
	const decline = FRESHNESS.decline_per_year * Math.max(0, effective - FRESHNESS.full_rating_max_age);

	return clamp(RATING_MAX - decline, FRESHNESS.floor, RATING_MAX);
}

/** Looks up a configured exception for a dataset by id or category. */
export function find_freshness_exception(
	rules: readonly FreshnessExceptionRule[],
	dataset: { readonly dataset_id?: string | null; readonly category?: string | null },
): FreshnessException | null {
	for (const r of rules) {
		const by_id = !!dataset.dataset_id && (r.dataset_ids ?? []).includes(dataset.dataset_id);
		const by_cat = !!dataset.category && (r.categories ?? []).includes(dataset.category);
		if (by_id || by_cat) return { "update_cycle_years": r.update_cycle_years, "reason": r.reason };
	}

	return null;
}

interface FreshnessAssessment {
	readonly content: Evidence;
	readonly publication: Evidence;
	readonly detail: FreshnessDetail;
	readonly flags: readonly CompletenessFlag[];
}

function assess_freshness(m: Meta, ref: number, exception: FreshnessException | null, latest: boolean, pub_rule: PublicationDateRule): FreshnessAssessment {
	const flags: CompletenessFlag[] = [];
	const content = parse_year(m['content_date']);
	const publication = parse_year(m['publication_date']);
	const cycle = exception ? exception.update_cycle_years : FRESHNESS.policy_cycle_years;
	const rate = (years: number) => latest ? FRESHNESS.latest_available_rating : freshness_rating(years, cycle);
	const latest_note = latest ? " Marked as the latest available data, so its age does not lower the rating." : '';

	const content_future = content.end !== null && content.end > ref;
	let content_ev: Evidence;
	let age: number | null = null;

	if (content.kind === 'missing') {
		content_ev = evidence("content_date.age", null, '', null, "No content date, so the age of the data is unknown.");
	}
	else if (content.kind === 'malformed') {
		flags.push({ "field": "content_date", "issue": "malformed", "detail": `"${content.raw}" is not a year (YYYY) or a year range (YYYY-YYYY).` });
		content_ev = evidence("content_date.age", null, content.raw, null, `Content date "${content.raw}" could not be read as a year, so it is not used.`);
	}
	else if (content_future) {
		flags.push({ "field": "content_date", "issue": "future_date", "detail": `Content date ${content.raw} is after ${ref}: a forecast, or an entry error.` });
		content_ev = evidence("content_date.age", null, content.raw, null, `Content date ${content.raw} is in the future (a forecast or projection, or an entry error), so its age cannot be rated.`);
	}
	else {
		const end = content.end as number;
		age = ref - end;
		const rating = rate(age);
		const range_note = content.kind === 'range' ? ` (range ${content.raw}; the end year ${end} is used)` : '';
		const exc_note = latest ? latest_note : exception ? ` Documented exception: ${exception.reason} (update cycle ${exception.update_cycle_years} years).` : '';
		content_ev = evidence("content_date.age", rating, content.raw, null,
			`Data represents ${end}${range_note}: ${age} year${age === 1 ? '' : 's'} old in ${ref}, rated ${fmt(rating)}/5.${exc_note}`);

		if (content.kind === 'range')
			flags.push({ "field": "content_date", "issue": "legacy_date_range", "detail": `Range "${content.raw}". Public datasets now need a single content year in the CMS.` });
	}

	// By default publication_date only adds something for multi-year data or a
	// future content date.
	const pub_needed = content.kind === 'range' || content_future;
	const pub_eligible = pub_needed || pub_rule === 'always';
	let pub_ev: Evidence;

	if (publication.kind === 'missing') {
		pub_ev = evidence("publication_date.age", null, '', null, "No publication date.");
	}
	else if (publication.kind === 'malformed') {
		flags.push({ "field": "publication_date", "issue": "malformed", "detail": `"${publication.raw}" is not a year (YYYY).` });
		pub_ev = evidence("publication_date.age", null, publication.raw, null, `Publication date "${publication.raw}" could not be read as a year.`);
	}
	else if ((publication.end as number) > ref) {
		flags.push({ "field": "publication_date", "issue": "future_date", "detail": `Publication date ${publication.raw} is after ${ref}.` });
		pub_ev = evidence("publication_date.age", null, publication.raw, null, `Publication date ${publication.raw} is in the future, so it is not used.`);
	}
	else if (!pub_eligible) {
		pub_ev = evidence("publication_date.age", null, publication.raw, null,
			"Publication date is shown but not scored: it only counts for multi-year (range) or future content dates. The single content year counts 100%.");
	}
	else {
		const p_age = ref - (publication.end as number);
		const rating = rate(p_age);
		const why = pub_needed ? " (counts because the content date covers several years or the future)" : '';
		pub_ev = evidence("publication_date.age", rating, publication.raw, null,
			`Published ${publication.end}: ${p_age} year${p_age === 1 ? '' : 's'} ago, rated ${fmt(rating)}/5${why}.${latest_note}`);
	}

	if (content.start !== null && publication.end !== null && content.kind !== 'malformed' && publication.kind !== 'malformed' && publication.end < content.start)
		flags.push({ "field": "publication_date", "issue": "publication_before_content", "detail": `Published ${publication.end}, before the content period ${content.raw}: a forecast or projection, or an entry error. Please check.` });

	const hint = first_match(TERMS.exception_hint, field_text(m, 'cautions')) ?? first_match(TERMS.exception_hint, field_text(m, 'description'));
	const exceeds = !latest && age !== null && age > (exception ? Math.max(FRESHNESS.policy_max_age, exception.update_cycle_years) : FRESHNESS.policy_max_age);

	return {
		"content":     content_ev,
		"publication": pub_ev,
		"flags":       flags,
		"detail":      {
			"reference_year":         ref,
			"content_year":           content.kind === 'malformed' ? null : content.end,
			"content_is_range":       content.kind === 'range',
			"publication_year":       publication.kind === 'malformed' ? null : publication.end,
			"age_years":              age,
			"exceeds_five_year_rule": exceeds,
			"exception":              exception,
			"latest_available":       latest,
			"exception_hint":         (age !== null && age > FRESHNESS.policy_max_age && !exception && !latest) ? hint : null,
		},
	};
}

// ----------------------------------------------------------------- source

function strip_negations(s: string): string {
	return s.replace(TERMS.simulated_negation, ' ');
}

/**
 * Primary, secondary, crowd-sourced or unknown, plus whether the data is
 * modelled or simulated. Fields are read in order of reliability: sources,
 * cautions, description, then the learn-more URL text (never fetched).
 * This classifies the type of source; it does not rank organisations.
 */
export function classify_source(metadata: unknown): SourceClassification {
	const m = as_meta(metadata);
	const texts: ReadonlyArray<readonly [FieldKey, string]> = [
		["sources", field_text(m, 'sources')],
		["cautions", field_text(m, 'cautions')],
		["description", field_text(m, 'description')],
		["learn_more_url", field_text(m, 'learn_more_url')],
	];

	const signals: SourceSignal[] = [];
	for (const [field, text] of texts) {
		if (!text) continue;
		const p = field === 'sources' ? first_match(TERMS.primary, text) :
			(field === 'learn_more_url' ? null : first_match(TERMS.primary_statement, text));
		if (p) signals.push({ "signal": "primary", field, "matched": p });
		const c = field === 'cautions' ? null : first_match(TERMS.crowd_sourced, text);
		if (c) signals.push({ "signal": "crowd_sourced", field, "matched": c });
		const s = first_match(TERMS.simulated, strip_negations(text));
		if (s) signals.push({ "signal": "simulated", field, "matched": s });
	}

	const sources = field_text(m, 'sources');
	const named = !!sources && !TERMS.placeholder.test(sources) && !TERMS.vague_source.test(sources);

	const primary = signals.find(x => x.signal === 'primary');
	const crowd = signals.find(x => x.signal === 'crowd_sourced' && (x.field === 'sources' || x.field === 'learn_more_url'));
	const sim_confirmed = signals.find(x => x.signal === 'simulated' && (x.field === 'sources' || x.field === 'cautions'));
	const sim_possible = signals.find(x => x.signal === 'simulated');

	let type: SourceType;
	let why: string;
	if (primary) {
		type = "primary";
		why = `primary data: ${primary.field} says "${primary.matched}"`;
	}
	else if (named && crowd) {
		type = "crowd_sourced";
		why = `crowd-sourced: ${crowd.field} mentions "${crowd.matched}"`;
	}
	else if (named) {
		type = "secondary";
		why = "secondary data from the named provider (not collected first-hand)";
	}
	else {
		type = "unknown";
		why = sources ? `sources "${excerpt(sources)}" does not identify a provider` : "no sources given";
	}

	const simulated: SimulatedStatus = sim_confirmed ? "confirmed" : (sim_possible ? "possible" : "none");
	const sim_why = sim_confirmed ? `; modelled or simulated (${sim_confirmed.field} says "${sim_confirmed.matched}")` :
		(sim_possible ? `; possibly modelled (${sim_possible.field} says "${sim_possible.matched}"), not confirmed by sources or cautions, so no adjustment` : '');

	return { type, simulated, signals, "rationale": `Classified as ${why}${sim_why}.` };
}

function rate_source_type(m: Meta, cls: SourceClassification): Evidence {
	const sources = field_text(m, 'sources');
	if (cls.type === 'unknown')
		return evidence("sources.type", null, sources, null, `Source type unknown: ${cls.rationale.replace(/^Classified as /, '')}`);

	const base = SOURCE_TYPE_RATING[cls.type];
	const rating = cls.simulated === 'confirmed' ? base * SIMULATED_MULTIPLIER : base;
	const matched = cls.signals.find(s => s.signal === (cls.type === 'secondary' ? 'simulated' : cls.type))?.matched ?? null;
	const adj = cls.simulated === 'confirmed' ? ` Base ${base}/5 × ${SIMULATED_MULTIPLIER} for confirmed modelled or simulated data.` : '';

	return evidence("sources.type", rating, sources, matched, `${cls.rationale} Rated ${fmt(rating)}/5.${adj}`);
}

function rate_source_traceability(m: Meta): Evidence {
	const sources = field_text(m, 'sources');
	if (!sources)
		return evidence("sources.traceability", null, '', null, "No sources given.");

	if (TERMS.placeholder.test(sources) || TERMS.vague_source.test(sources))
		return evidence("sources.traceability", 2, sources, sources, "Sources is too vague to trace the origin of the data. Rated 2/5.");

	const t = first_match(TERMS.traceable, sources);
	return t ?
		evidence("sources.traceability", 5, sources, t, `Names the provider with a year, version or link ("${t}"), so the origin can be traced. Rated 5/5.`) :
		evidence("sources.traceability", 4, sources, null, "Names the provider, without a year, version or link. Rated 4/5.");
}

// --------------------------------------------------------------- citation

interface CitationReading {
	readonly text: string;
	readonly boilerplate_only: boolean;
	readonly duplicates_sources: boolean;
	readonly mentions_eae: boolean;
}

function read_citation(m: Meta): CitationReading {
	const text = field_text(m, 'suggested_citation');
	const core = text.replace(TERMS.eae_boilerplate, ' ').trim();
	const sources = field_text(m, 'sources');
	const nc = norm(core);
	const ns = norm(sources);
	// Same text, or one contains the other with little added (an access date).
	const [short, long]: [string, string] = nc.length <= ns.length ? [nc, ns] : [ns, nc];
	const duplicates = !!short && (nc === ns || (short.length >= 20 && long.includes(short) && long.length <= short.length * 1.3));

	return {
		text,
		"boilerplate_only":   !!text && letters(core) < 12,
		"duplicates_sources": duplicates,
		"mentions_eae":       /energy\s+access\s+explorer|energyaccessexplorer/i.test(text),
	};
}

function rate_citation_attribution(c: CitationReading, sources_in_criterion: boolean): Evidence {
	if (!c.text)
		return evidence("suggested_citation.attribution", null, '', null, "No suggested citation.");
	if (c.boilerplate_only)
		return evidence("suggested_citation.attribution", null, c.text, null, "Citation only says the data was accessed through EAE; it says nothing about the original provider, so it is not counted here.");
	if (c.duplicates_sources && sources_in_criterion)
		return evidence("suggested_citation.attribution", null, c.text, null, "Citation repeats the sources text; that evidence is counted once, under sources.");

	return c.mentions_eae ?
		evidence("suggested_citation.attribution", 5, c.text, null, "Citation names the original provider as well as EAE access. Rated 5/5.") :
		evidence("suggested_citation.attribution", 4, c.text, null, "Citation names the original provider. Rated 4/5.");
}

function rate_citation_traceability(c: CitationReading, sources_in_criterion: boolean): Evidence {
	if (!c.text)
		return evidence("suggested_citation.traceability", null, '', null, "No suggested citation.");
	if (c.boilerplate_only)
		return evidence("suggested_citation.traceability", 2, c.text, null, "Citation only says the data was accessed through EAE, so the original provider cannot be traced from it. Rated 2/5.");
	if (c.duplicates_sources && sources_in_criterion)
		return evidence("suggested_citation.traceability", null, c.text, null, "Citation repeats the sources text; that evidence is counted once, under sources.");

	const t = first_match(TERMS.traceable, c.text.replace(TERMS.eae_boilerplate, ' '));
	return t ?
		evidence("suggested_citation.traceability", 5, c.text, t, `Citation is specific enough to trace (has "${t}"). Rated 5/5.`) :
		evidence("suggested_citation.traceability", 4, c.text, null, "Citation names the provider, without a year, version or link. Rated 4/5.");
}

// ------------------------------------------------------------- learn more

interface LinkReading {
	readonly text: string;
	readonly host: string | null;
	readonly malformed: boolean;
	readonly eae: boolean;
	readonly document: string | null;
}

function read_link(m: Meta): LinkReading {
	const text = field_text(m, 'learn_more_url');
	const token = text.split(/\s+/)[0] ?? '';
	let host: string | null = null;

	if (token) {
		try {
			const u = new URL(/^[a-z][a-z0-9+.-]*:\/\//i.test(token) ? token : `https://${token}`);
			if ((u.protocol === 'http:' || u.protocol === 'https:') && u.hostname.includes('.')) host = u.hostname.toLowerCase().replace(/^www\./, '');
		}
		catch {
			host = null;
		}
	}

	return {
		text,
		host,
		"malformed": !!text && !host,
		"eae":       !!host && host.endsWith('energyaccessexplorer.org'),
		"document":  host ? first_match(TERMS.method_document_url, token) : null,
	};
}

function rate_provider_link(l: LinkReading): Evidence {
	if (!l.text) return evidence("learn_more_url.provider_link", null, '', null, "No learn-more link.");
	if (l.malformed) return evidence("learn_more_url.provider_link", null, l.text, null, "Learn-more value is not a usable web address.");
	if (l.eae) return evidence("learn_more_url.provider_link", null, l.text, l.host, "Learn-more link points back to EAE, not to the provider.");

	return evidence("learn_more_url.provider_link", 4, l.text, l.host, `Links to the provider's own page (${l.host}), so users can check the source. Rated 4/5. (The link is not opened.)`);
}

function rate_method_document(l: LinkReading): Evidence {
	if (!l.text) return evidence("learn_more_url.method_document", null, '', null, "No learn-more link.");
	if (l.malformed) return evidence("learn_more_url.method_document", null, l.text, null, "Learn-more value is not a usable web address.");
	if (l.eae) return evidence("learn_more_url.method_document", null, l.text, l.host, "Learn-more link points back to EAE, not to a methodology.");

	return l.document ?
		evidence("learn_more_url.method_document", 5, l.text, l.document, `Links to a document or methodology page ("${l.document}"). Rated 5/5. (The link is not opened.)`) :
		evidence("learn_more_url.method_document", 4, l.text, l.host, `Links to the provider's page (${l.host}), where the method is usually described. Rated 4/5. (The link is not opened.)`);
}

// ------------------------------------------------------------ description

function english_rules_apply(text: string): boolean {
	const fr = (text.match(TERMS.french_words) ?? []).length;
	const en = (text.match(TERMS.english_words) ?? []).length;
	return !(fr >= 3 && fr > en);
}

function rate_description_method(m: Meta): Evidence {
	const d = field_text(m, 'description');
	if (!d || TERMS.placeholder.test(d)) return evidence("description.method", null, d, null, "No description.");
	if (!english_rules_apply(d)) return evidence("description.method", null, d, null, "Description does not appear to be in English; the keyword rules only cover English, so it is not scored.");

	const k = first_match(TERMS.method, d);
	return k ?
		evidence("description.method", 4, d, k, `Description says how the data was produced ("${k}"). Rated 4/5.`) :
		evidence("description.method", null, d, null, "Description explains what the data is or why it is used, not how it was produced. The method may be in the linked document, so this is N/A rather than low.");
}

function rate_description_validation(m: Meta): Evidence {
	const d = field_text(m, 'description');
	if (!d || TERMS.placeholder.test(d)) return evidence("description.validation", null, d, null, "No description.");
	if (!english_rules_apply(d)) return evidence("description.validation", null, d, null, "Description does not appear to be in English; not scored.");

	const concern = first_match(TERMS.validation_concern, d);
	if (concern) return evidence("description.validation", 2, d, concern, `Description says the data is not checked ("${concern}"). Rated 2/5.`);

	const k = first_match(TERMS.validation, d);
	return k ?
		evidence("description.validation", 4, d, k, `Description discusses validation or accuracy ("${k}"). Rated 4/5.`) :
		evidence("description.validation", null, d, null, "Description does not mention validation or accuracy.");
}

// --------------------------------------------------------------- cautions

function license_only(text: string): boolean {
	if (!TERMS.license_text.test(text)) return false;
	const rest = text.split(/(?<=[.!?])\s+|\n+/).filter(s => !TERMS.license_sentence.test(s)).join(' ');
	return letters(rest) < 20;
}

function assess_cautions(m: Meta): { readonly ev: Evidence; readonly flags: readonly CompletenessFlag[] } {
	const c = field_text(m, 'cautions');
	if (!c)
		return { "ev": evidence("cautions.limitations", null, '', null, "No cautions. That is not taken as proof of accuracy, so this is N/A."), "flags": [] };

	if (TERMS.placeholder.test(c))
		return { "ev": evidence("cautions.limitations", null, c, c, `Cautions only says "${c}", so it is treated as empty.`), "flags": [{ "field": "cautions", "issue": "placeholder", "detail": `Cautions contains only "${c}".` }] };

	if (license_only(c))
		return { "ev": evidence("cautions.limitations", null, c, first_match(TERMS.license_text, c), "Cautions holds license wording, not limitations of the data, so it is not counted."), "flags": [{ "field": "cautions", "issue": "license_text_in_cautions", "detail": "The cautions field contains license text instead of data limitations." }] };

	const q = first_match(TERMS.validation_quantified, c);
	const concern = first_match(TERMS.validation_concern, c);

	if (q && concern)
		return { "ev": evidence("cautions.limitations", 3, c, `${q} / ${concern}`, `Reports validation ("${q}") and also a gap ("${concern}"). Rated 3/5.`), "flags": [] };
	if (concern)
		return { "ev": evidence("cautions.limitations", 2, c, concern, `Cautions says the data is not (fully) checked ("${concern}"). Rated 2/5.`), "flags": [] };
	if (q)
		return { "ev": evidence("cautions.limitations", 5, c, q, `Cautions reports a quantified or referenced validation ("${q}"). Rated 5/5.`), "flags": [] };

	return { "ev": evidence("cautions.limitations", 3, c, null, "Cautions documents the data's limitations, so users know how far to rely on it. Rated 3/5."), "flags": [] };
}

// -------------------------------------------------------------- weighting

function normalised_criterion_weights(override?: Readonly<Partial<Record<Criterion, number>>>): Record<Criterion, number> {
	const w = { ...DEFAULT_CRITERION_WEIGHTS, ...(override ?? {}) } as Record<Criterion, number>;
	let total = 0;

	for (const c of CRITERIA) {
		const v = w[c];
		if (typeof v !== 'number' || !Number.isFinite(v) || v < 0)
			throw new RangeError(`Criterion weight for "${c}" must be a number of 0 or more.`);
		total += v;
	}

	if (total <= 0) throw new RangeError("Criterion weights must not all be 0.");

	for (const c of CRITERIA) w[c] = w[c] / total;
	return w;
}

function current_year(): number {
	return new Date().getUTCFullYear();
}

function band_for(score: number): string {
	const i = Math.min(CONFIDENCE_BANDS.length - 1, Math.max(0, Math.floor((score - 20) / 80 * CONFIDENCE_BANDS.length)));
	return CONFIDENCE_BANDS[i] as string;
}

function field_label(e: Evidence): string {
	return e.aspect.replace('.', ' (').replace(/_/g, ' ') + ')';
}

/**
 * Whether the criterion that uses `aspect` also reads `field`. Repeated text
 * is only discounted inside one criterion: reusing a field across criteria
 * is allowed, counting the same evidence twice in one criterion is not.
 */
function shares_criterion(variant: Variant, aspect: Aspect, field: FieldKey): boolean {
	for (const c of CRITERIA) {
		const aspects = Object.keys(FIELD_WEIGHTS[variant][c]) as Aspect[];
		if (aspects.includes(aspect)) return aspects.some(a => a !== aspect && ASPECT_FIELD[a] === field);
	}
	return false;
}

// ------------------------------------------------------------------ score

/**
 * Scores one dataset's metadata. Each criterion averages its field ratings
 * by the within-criterion weights, skipping fields with no evidence. The
 * dataset score averages the criteria that have evidence, by the criterion
 * weights, on a 20..100 scale. Below 60% coverage no score is given.
 */
export function score_dataset(input: DatasetInput, options: ScoreOptions = {}): DatasetConfidence {
	const m = as_meta(input.metadata);
	const variant: Variant = options.variant ?? "reuse";
	const ref = options.reference_year ?? current_year();
	const cw = normalised_criterion_weights(options.criterion_weights);
	const exception = options.freshness_exception ?? null;

	const fresh = assess_freshness(m, ref, exception, options.latest_available === true, options.publication_date_rule ?? PUBLICATION_DATE_RULE);
	const cls = classify_source(m);
	const cit = read_citation(m);
	const link = read_link(m);
	const caut = assess_cautions(m);

	const by_aspect: Record<Aspect, Evidence> = {
		"content_date.age":                fresh.content,
		"publication_date.age":            fresh.publication,
		"sources.type":                    rate_source_type(m, cls),
		"sources.traceability":            rate_source_traceability(m),
		"suggested_citation.attribution":  rate_citation_attribution(cit, shares_criterion(variant, "suggested_citation.attribution", "sources")),
		"suggested_citation.traceability": rate_citation_traceability(cit, shares_criterion(variant, "suggested_citation.traceability", "sources")),
		"learn_more_url.provider_link":    rate_provider_link(link),
		"learn_more_url.method_document":  rate_method_document(link),
		"description.method":              rate_description_method(m),
		"description.validation":          rate_description_validation(m),
		"cautions.limitations":            caut.ev,
	};

	const criteria = {} as Record<Criterion, CriterionResult>;
	let covered = 0;
	let weighted = 0;

	for (const c of CRITERIA) {
		const fw = FIELD_WEIGHTS[variant][c];
		const used: Evidence[] = [];
		let sum = 0;
		let have = 0;
		let all = 0;

		for (const a of Object.keys(fw) as Aspect[]) {
			const w = fw[a] ?? 0;
			const e = by_aspect[a];
			all += w;
			used.push(e);
			if (e.rating !== null) {
				sum += w * e.rating;
				have += w;
			}
		}

		const rating = have > 0 ? sum / have : null;
		const counted = used.filter(e => e.rating !== null).map(e => `${field_label(e)} ${fmt(e.rating as number)}`);
		const skipped = used.filter(e => e.rating === null).map(e => `${field_label(e)}: ${e.rationale}`);

		const rationale = rating === null ?
			`N/A: no field gives evidence. ${skipped.join(' ')}` :
			`Rated ${fmt(rating)}/5 from ${counted.join(', ')}.` + (skipped.length ? ` Not counted: ${skipped.join(' ')}` : '');

		criteria[c] = {
			"criterion":      c,
			"label":          CRITERION_LABELS[c],
			"weight":         round(cw[c], 4),
			"rating":         rating === null ? null : round(rating, 2),
			"field_coverage": all > 0 ? round(have / all, 4) : 0,
			"evidence":       used,
			rationale,
		};

		if (rating !== null && cw[c] > 0) {
			covered += cw[c];
			weighted += cw[c] * (rating / RATING_MAX);
		}
	}

	const completeness = completeness_flags(m, [...fresh.flags, ...caut.flags, ...(cit.boilerplate_only ? [{ "field": "suggested_citation", "issue": "boilerplate_citation_only" as const, "detail": "Citation only says the data was accessed through EAE; add the original provider." }] : []), ...(link.malformed ? [{ "field": "learn_more_url", "issue": "malformed" as const, "detail": `"${link.text}" is not a usable web address.` }] : [])]);

	const coverage = round(covered, 4);
	const base = {
		"methodology_version": METHODOLOGY_VERSION,
		variant,
		"dataset_id":          input.dataset_id ?? null,
		"name":                input.name ?? null,
		coverage,
		criteria,
		"source":              cls,
		"freshness":           fresh.detail,
		completeness,
	};

	if (covered + 1e-9 < MIN_ASSESSMENT_COVERAGE) {
		const missing = CRITERIA.filter(c => criteria[c].rating === null && cw[c] > 0).map(c => CRITERION_LABELS[c]);
		return {
			...base,
			"status": "insufficient_metadata",
			"score":  null,
			"band":   null,
			"reason": `Insufficient metadata: only ${Math.round(coverage * 100)}% of the criteria weight has evidence (at least ${Math.round(MIN_ASSESSMENT_COVERAGE * 100)}% is needed). No evidence for: ${missing.join(', ')}.`,
		};
	}

	const score = round(100 * weighted / covered, 1);
	return { ...base, "status": "scored", score, "band": band_for(score), "reason": null };
}

function completeness_flags(m: Meta, extra: readonly CompletenessFlag[]): CompletenessFlag[] {
	const out: CompletenessFlag[] = [];
	for (const f of REQUIRED_FIELDS)
		if (!field_text(m, f)) out.push({ "field": f, "issue": "missing", "detail": `${f} is empty. WRI expects it on public datasets.` });

	const seen = new Set(out.map(x => `${x.field}|${x.issue}`));
	for (const x of extra) {
		const k = `${x.field}|${x.issue}`;
		if (!seen.has(k)) {
			seen.add(k);
			out.push(x);
		}
	}
	return out;
}

// ------------------------------------------------------------------ cache

// Dataset metadata does not change while the tool is open, so a score is
// cached against the metadata object itself (WeakMap: entries go away with
// the dataset) and the options that produced it.
const cache = new WeakMap<object, Map<string, DatasetConfidence>>();

function options_key(input: DatasetInput, o: ScoreOptions): string {
	return JSON.stringify([
		input.dataset_id ?? null,
		input.name ?? null,
		o.variant ?? "reuse",
		o.reference_year ?? current_year(),
		o.criterion_weights ?? null,
		o.freshness_exception ?? null,
		o.latest_available === true,
		o.publication_date_rule ?? PUBLICATION_DATE_RULE,
	]);
}

/** score_dataset, remembered per metadata object and options. */
export function score_dataset_cached(input: DatasetInput, options: ScoreOptions = {}): DatasetConfidence {
	const md = input.metadata;
	if (!md || typeof md !== 'object') return score_dataset(input, options);

	let inner = cache.get(md);
	if (!inner) {
		inner = new Map();
		cache.set(md, inner);
	}

	const k = options_key(input, options);
	const hit = inner.get(k);
	if (hit) return hit;

	const r = score_dataset(input, options);
	inner.set(k, r);
	return r;
}

// --------------------------------------------------------------- analysis

export interface AnalysisEntry {
	/** Runtime id (the analysis weights are keyed by it). */
	readonly id: string;
	readonly dataset_id?: string | null;
	readonly name?: string | null;
	readonly category?: string | null;
	readonly metadata: unknown;
	/** The dataset's share of the analysis (weights_for); filters weigh 0. */
	readonly weight: number;
	/** "filter" layers decide which cells count but carry no weight. */
	readonly role: "scoring" | "filter";
	/** Marked by a person as the latest available data for its topic. */
	readonly latest_available?: boolean;
}

/** What the scorer reads from one of the tool's dataset objects (ds.js). */
export interface AnalysisLayer {
	readonly id: string;
	readonly dataset_id?: string | null;
	readonly name?: string | null;
	readonly category?: { readonly name?: string | null } | null;
	/** The dataset's raw CMS metadata, or null when it has none. */
	readonly metadata?: unknown;
}

/**
 * The tool's analysis layers as score_analysis() takes them. The "latest
 * available" tick box in the CMS is read here: only a real true counts.
 */
export function analysis_entries<T extends AnalysisLayer>(
	layers: readonly T[],
	weights: Readonly<Record<string, number>>,
	is_filter: (layer: T) => boolean,
): AnalysisEntry[] {
	return layers.map(l => ({
		"id":               l.id,
		"dataset_id":       l.dataset_id ?? null,
		"name":             l.name ?? null,
		"category":         l.category?.name ?? null,
		"metadata":         l.metadata ?? null,
		"weight":           weights[l.id] || 0,
		"role":             is_filter(l) ? 'filter' : 'scoring',
		"latest_available": as_meta(l.metadata)['latest_available'] === true,
	}));
}

export interface AnalysisDatasetLine {
	readonly id: string;
	readonly name: string | null;
	readonly role: "scoring" | "filter";
	readonly weight: number;
	readonly status: DatasetConfidence["status"];
	readonly score: number | null;
	readonly band: string | null;
	readonly result: DatasetConfidence;
}

export interface AnalysisConfidence {
	readonly methodology_version: string;
	readonly status: "scored" | "insufficient_metadata" | "no_scoring_inputs";
	readonly score: number | null;
	readonly band: string | null;
	/** Share of the analysis weight carried by datasets that have a score. */
	readonly assessed_weight_share: number;
	readonly weighting: "analysis_weights" | "equal_fallback";
	readonly criteria: Readonly<Record<Criterion, { readonly rating: number | null; readonly assessed_weight_share: number }>>;
	readonly weakest: { readonly id: string; readonly name: string | null; readonly score: number } | null;
	readonly datasets: readonly AnalysisDatasetLine[];
	readonly filters: readonly AnalysisDatasetLine[];
	/** How many participating datasets have each completeness issue. */
	readonly completeness: Readonly<Record<string, number>>;
	readonly reason: string | null;
}

function safe_weight(w: number): number {
	return (typeof w === 'number' && Number.isFinite(w) && w > 0) ? w : 0;
}

/**
 * One combined assessment for the datasets taking part in the analysis:
 * the analysis-weighted average of the dataset scores. Filter layers are
 * listed with their own scores but do not enter the average. Cheap enough to
 * rerun on every add/remove: dataset scores come from the cache.
 */
export function score_analysis(entries: readonly AnalysisEntry[], options: ScoreOptions = {}): AnalysisConfidence {
	const lines: AnalysisDatasetLine[] = entries.map(e => {
		const exception = options.freshness_exception ?? find_freshness_exception(FRESHNESS_EXCEPTIONS, e);
		const result = score_dataset_cached({ "dataset_id": e.dataset_id ?? null, "name": e.name ?? null, "metadata": e.metadata }, { ...options, "freshness_exception": exception, "latest_available": e.latest_available ?? options.latest_available ?? false });

		return {
			"id":     e.id,
			"name":   e.name ?? null,
			"role":   e.role,
			"weight": e.role === 'filter' ? 0 : safe_weight(e.weight),
			"status": result.status,
			"score":  result.score,
			"band":   result.band,
			result,
		};
	});

	const scoring = lines.filter(l => l.role === 'scoring');
	const filters = lines.filter(l => l.role === 'filter');

	const completeness: Record<string, number> = {};
	for (const l of lines)
		for (const f of l.result.completeness) {
			const k = `${f.field}:${f.issue}`;
			completeness[k] = (completeness[k] ?? 0) + 1;
		}

	const empty_criteria = {} as Record<Criterion, { rating: number | null; assessed_weight_share: number }>;
	for (const c of CRITERIA) empty_criteria[c] = { "rating": null, "assessed_weight_share": 0 };

	if (!scoring.length) {
		return {
			"methodology_version":   METHODOLOGY_VERSION,
			"status":                "no_scoring_inputs",
			"score":                 null,
			"band":                  null,
			"assessed_weight_share": 0,
			"weighting":             "analysis_weights",
			"criteria":              empty_criteria,
			"weakest":               null,
			"datasets":              scoring,
			filters,
			completeness,
			"reason":                "No weighted datasets in the analysis, so there is nothing to assess.",
		};
	}

	const total = scoring.reduce((a, l) => a + l.weight, 0);
	const weighting: AnalysisConfidence["weighting"] = total > 0 ? "analysis_weights" : "equal_fallback";
	const w = (l: AnalysisDatasetLine) => weighting === 'equal_fallback' ? 1 : l.weight;
	const all_w = scoring.reduce((a, l) => a + w(l), 0);

	const scored = scoring.filter(l => l.score !== null);
	const scored_w = scored.reduce((a, l) => a + w(l), 0);
	const share = all_w > 0 ? scored_w / all_w : 0;

	const criteria = {} as Record<Criterion, { rating: number | null; assessed_weight_share: number }>;
	for (const c of CRITERIA) {
		let s = 0;
		let have = 0;
		for (const l of scoring) {
			const r = l.result.criteria[c].rating;
			if (r !== null) {
				s += w(l) * r;
				have += w(l);
			}
		}
		criteria[c] = { "rating": have > 0 ? round(s / have, 2) : null, "assessed_weight_share": all_w > 0 ? round(have / all_w, 4) : 0 };
	}

	const weakest_line = scored.reduce<AnalysisDatasetLine | null>((a, l) => (a === null || (l.score as number) < (a.score as number)) ? l : a, null);
	const weakest = weakest_line ? { "id": weakest_line.id, "name": weakest_line.name, "score": weakest_line.score as number } : null;

	const common = {
		"methodology_version":   METHODOLOGY_VERSION,
		"assessed_weight_share": round(share, 4),
		weighting,
		criteria,
		weakest,
		"datasets":              scoring,
		filters,
		completeness,
	};

	if (share + 1e-9 < MIN_ASSESSED_ANALYSIS_WEIGHT) {
		const without = scoring.filter(l => l.score === null).map(l => l.name ?? l.id);
		return {
			...common,
			"status": "insufficient_metadata",
			"score":  null,
			"band":   null,
			"reason": `Insufficient metadata: datasets carrying ${Math.round(share * 100)}% of the analysis weight have a quality score (at least ${Math.round(MIN_ASSESSED_ANALYSIS_WEIGHT * 100)}% is needed). Without a score: ${without.join(', ')}.`,
		};
	}

	const score = round(scored.reduce((a, l) => a + w(l) * (l.score as number), 0) / scored_w, 1);
	return { ...common, "status": "scored", score, "band": band_for(score), "reason": null };
}
