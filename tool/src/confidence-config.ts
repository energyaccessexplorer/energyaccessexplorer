// Configuration for the Data Quality Score (confidence matrix, Method A,
// multiple metadata fields per criterion). Every weight, threshold and term
// list the scoring uses lives here, so a reviewer can read the rules in one
// place and an admin setting can later replace the defaults per geography.
//
// See docs/confidence-multi-field.md for the reasoning behind each value.

/** The five criteria, in display order. */
export const CRITERIA = ["freshness", "source", "methodology", "accuracy", "provenance"] as const;

export type Criterion = typeof CRITERIA[number];

export const CRITERION_LABELS: Readonly<Record<Criterion, string>> = {
	"freshness":   "Freshness",
	"source":      "Source credibility",
	"methodology": "Collection methodology",
	"accuracy":    "Accuracy and validation",
	"provenance":  "Provenance and transparency",
};

/**
 * Criterion weights. Equal by default (20% each), as agreed in the Dec 7,
 * 2026 client meeting and the Dec 9 handoff deck. WRI said admins and
 * working-group steering committees may later set other weights for their
 * geography; pass them as `criterion_weights` in the options.
 */
export const DEFAULT_CRITERION_WEIGHTS: Readonly<Record<Criterion, number>> = {
	"freshness":   0.2,
	"source":      0.2,
	"methodology": 0.2,
	"accuracy":    0.2,
	"provenance":  0.2,
};

/** The metadata fields the score reads. License and download link are never read. */
export type FieldKey =
	| "content_date"
	| "publication_date"
	| "sources"
	| "suggested_citation"
	| "learn_more_url"
	| "description"
	| "cautions";

/**
 * One field can answer different questions in different criteria (for
 * example `sources` says what type of source it is, and separately how
 * traceable the origin is). Each question is an "aspect" with its own rule.
 */
export type Aspect =
	| "content_date.age"
	| "publication_date.age"
	| "sources.type"
	| "sources.traceability"
	| "suggested_citation.attribution"
	| "suggested_citation.traceability"
	| "learn_more_url.provider_link"
	| "learn_more_url.method_document"
	| "description.method"
	| "description.validation"
	| "cautions.limitations";

export const ASPECT_FIELD: Readonly<Record<Aspect, FieldKey>> = {
	"content_date.age":                "content_date",
	"publication_date.age":            "publication_date",
	"sources.type":                    "sources",
	"sources.traceability":            "sources",
	"suggested_citation.attribution":  "suggested_citation",
	"suggested_citation.traceability": "suggested_citation",
	"learn_more_url.provider_link":    "learn_more_url",
	"learn_more_url.method_document":  "learn_more_url",
	"description.method":              "description",
	"description.validation":          "description",
	"cautions.limitations":            "cautions",
};

export type FieldWeights = Readonly<Record<Criterion, Readonly<Partial<Record<Aspect, number>>>>>;

/**
 * Within-criterion weights. Each criterion's weights add up to 1.
 *
 * "reuse": a field may feed more than one criterion when it shows something
 * different in each (preferred by the team at the Dec 7 meeting; WRI asked
 * how much it changes the results, which the "once" variant measures).
 *
 * "once": each field feeds exactly one criterion. Used to measure how much
 * reusing fields changes the result.
 */
export const FIELD_WEIGHTS: Readonly<Record<"reuse" | "once", FieldWeights>> = {
	"reuse": {
		// By default publication_date only counts for multi-year (range) or
		// future content dates (PUBLICATION_DATE_RULE); otherwise it drops out
		// and content_date is 100%.
		"freshness":   { "content_date.age": 0.7, "publication_date.age": 0.3 },
		// Citation weighs least: many citations only say "accessed through EAE".
		"source":      { "sources.type": 0.7, "learn_more_url.provider_link": 0.2, "suggested_citation.attribution": 0.1 },
		"methodology": { "description.method": 0.7, "learn_more_url.method_document": 0.3 },
		// Cautions weigh more than description (WRI, Dec 7 meeting).
		"accuracy":    { "cautions.limitations": 0.7, "description.validation": 0.3 },
		"provenance":  { "sources.traceability": 0.6, "suggested_citation.traceability": 0.4 },
	},
	"once": {
		"freshness":   { "content_date.age": 0.7, "publication_date.age": 0.3 },
		"source":      { "sources.type": 1 },
		"methodology": { "description.method": 0.7, "learn_more_url.method_document": 0.3 },
		"accuracy":    { "cautions.limitations": 1 },
		"provenance":  { "suggested_citation.traceability": 1 },
	},
};

/** Minimum share of criterion weight with evidence before a score is shown. */
export const MIN_ASSESSMENT_COVERAGE = 0.6;

/** Minimum share of analysis weight with a dataset score before a combined score is shown. */
export const MIN_ASSESSED_ANALYSIS_WEIGHT = 0.6;

/** Freshness: full rating up to this age, then a gradual decline. */
export const FRESHNESS = {
	"full_rating_max_age": 1,
	"decline_per_year":    0.5,
	"floor":               1,
	// EAE's policy: data older than five years needs a documented exception.
	"policy_max_age":      5,
	// The policy's own window; an exception's update cycle stretches it.
	"policy_cycle_years":  5,
	// Rating when a geography lead has marked the dataset as the latest
	// available: its age then does not lower the score.
	"latest_available_rating": 5,
} as const;

/**
 * When publication_date counts towards freshness (at its FIELD_WEIGHTS share).
 * "when_needed": only for date ranges and future content dates.
 * "always": for every dataset that has one.
 */
export type PublicationDateRule = "when_needed" | "always";
export const PUBLICATION_DATE_RULE: PublicationDateRule = "when_needed";

/** Source type ratings (1..5). Not a ranking of organisations. */
export const SOURCE_TYPE_RATING = {
	"primary":       5,
	"secondary":     4,
	"crowd_sourced": 3,
} as const;

/** Multiplier on the source type rating when modelled/simulated data is confirmed. */
export const SIMULATED_MULTIPLIER = 0.75;

/** Rating scale end points. */
export const RATING_MIN = 1;
export const RATING_MAX = 5;

/**
 * Fields WRI expects on every public dataset. A missing one is reported to the
 * geography lead as a completeness flag. The flag adds no penalty; the gap
 * itself only leaves the ratings that field feeds as N/A.
 * Dec 7: license, learn_more_url and cautions. QA/QC guidelines: also
 * content date, sources, citation and description.
 * download_original_url is deliberately absent: the QA/QC guidelines list it,
 * but WRI said on Dec 7 that partner data may legitimately have none.
 */
export const REQUIRED_FIELDS: readonly string[] = [
	"license",
	"learn_more_url",
	"cautions",
	"content_date",
	"sources",
	"suggested_citation",
	"description",
];

/**
 * Documented freshness exceptions (for example census data on a ten-year
 * cycle). Empty by default: there is no structured exception field in the
 * metadata yet, and text mentions are only reported, never applied.
 */
export interface FreshnessExceptionRule {
	readonly dataset_ids?: readonly string[];
	readonly categories?: readonly string[];
	readonly update_cycle_years: number;
	readonly reason: string;
}

export const FRESHNESS_EXCEPTIONS: readonly FreshnessExceptionRule[] = [];

/** Five confidence bands over the 20..100 score range (needs WRI sign-off). */
export const CONFIDENCE_BANDS: readonly string[] = ["Low", "Medium-low", "Medium", "Medium-high", "High"];

/** Bumped whenever a rule, weight or term list changes. */
export const METHODOLOGY_VERSION = "multi-field-0.2";

/*
 * Term lists. Plain English, case-insensitive. Kept short on purpose: every
 * entry is a rule a reviewer can check, and the score must stay fast.
 */
export const TERMS = {
	// Statements of primary, field-collected data. A WRI or partner name on its
	// own is not enough: "accessed from Resource Watch (wri.org)" is secondary.
	// In sources, the phrase alone is enough ("Primary survey in Chatra ...").
	"primary": /\bprimary (survey|surveys|data|data collection)\b|\bfield (survey|surveys|data collection)\b|\bground survey\b/i,

	// In cautions or description it must say the data was collected that way,
	// so "may require field visits to confirm" or "some sites come from field
	// visits" does not count.
	"primary_statement": /\b(collected|gathered|obtained|compiled)\b[^.]{0,60}\b(primary (survey|surveys|data|data collection)|field (survey|surveys|visits|work|data collection)|ground survey)\b|\bthrough primary (survey|surveys|data collection)\b/i,

	"crowd_sourced": /\bopenstreetmap\b|\bosm\b|\bhealthsites(\.io)?\b|\bcrowd[- ]?sourced\b/i,

	// Modelled, simulated, estimated or machine-learning outputs.
	"simulated": /\bsimulat\w*|\bmodell?ed\b|\bmodell?ing\b|\bmodel (output|outputs|results|estimates)\b|\bestimat\w*|\bpredict\w*|\bforecast\w*|\bscenarios?\b|\bprojected\b|\bmachine learning\b|\bdeep learning\b|\bneural network\w*|\bsynthetic\b|\binterpolat\w*|\bextrapolat\w*|\bdownscal\w*/i,

	// Negations that cancel a simulated term ("measured, not modelled").
	"simulated_negation": /\bnot (been )?(simulat\w*|modell?ed|estimat\w*|predict\w*|interpolat\w*)\b/gi,

	// The description says how the data was produced.
	"method": /\bcollected\b|\bsurvey\w*|\bcensus\b|\bderived\b|\bcomputed\b|\bcalculated\b|\bmodell?ed\b|\bestimated\b|\binterpolat\w*|\bresampl\w*|\bdigiti[sz]ed\b|\bsatellite\b|\bremote sensing\b|\bmethodolog\w*|\baggregated\b|\bcompiled\b/i,

	// Validation or accuracy is discussed.
	"validation": /\bvalidat\w*|\baccuracy\b|\brmse\b|\bground[- ]?truth\w*|\bprecision\b|\brecall\b|\bkappa\b/i,

	// Validation backed by a number or an explicit reference.
	"validation_quantified": /\b(accuracy|precision|recall|rmse|mae|kappa|f1)\b[^.]{0,40}\d|\bvalidated (against|with)\b|\bground[- ]?truth(ed|ing)?\b/i,

	// Explicit statements that the data is not checked.
	"validation_concern": /\bnot (all|every)\b[^.]{0,60}\b(validated|verified)\b|\bneeds? to (be )?(validated|verified)\b|\bnot (been )?(manually )?(validated|verified)\b|\bunverified\b|\bunreliable\b|\blow accuracy\b/i,

	// License wording that sometimes lands in the cautions field.
	// Only clear license markers: "licence polygon" (a mining title) is not one.
	"license_text": /\brights reserved\b|\bcreative commons\b|\bcc[ -]?by\b|\blicen[cs]ed under\b|\bunder the terms of\b|\battribution[- ]noncommercial\b/i,

	// Sentences that belong to a license or copyright notice (reuse terms,
	// credit, publisher disclaimers, contact lines). Cautions made only of
	// such sentences say nothing about the data.
	"license_sentence": /\brights reserved\b|\bcreative commons\b|\bcc[ -]?by\b|\blicen[cs]e[ds]?\b|\battribut\w*|\bdistribut\w*|\bremix\b|\breus(e|ers?)\b|\bnon-?commercial\b|\bcopyright\b|\binfringement\b|\bpermission\b|\bcredit\b|\bcit(e|ed|ation)\b|\bpublish(er|ed by)\b|\bterms of\b|\bopinions expressed\b|\bcorrespondence\b|\be-?mail\b/i,

	// Text that may describe a documented exception. Reported only.
	"exception_hint": /\blatest available\b|\bmost recent (available|data)\b|\bno (more )?recent\b|\blatest census\b|\bcensus\b|\bdocumented exception\b/i,

	// Placeholders that mean "nothing here".
	"placeholder": /^\s*(n\/?a|na|none|nil|null|-+|\.+|tbd|tba|no cautions?|not applicable|unknown)\s*\.?\s*$/i,

	// Sources too vague to identify a provider.
	"vague_source": /^\s*(various|multiple|several|internet|online|web|other|others|unknown|n\/?a|na|none|-+)( sources?)?\s*\.?\s*$/i,

	// The EAE citation boilerplate, removed before judging a citation.
	"eae_boilerplate": /accessed\s+(through|from|via|on)\s+(the\s+)?energy\s+access\s+explorer[^.\n]*\.?|\[\s*date\s*\]|(https?:\/\/)?(www\.)?energyaccessexplorer\.org\S*/gi,

	// Links that look like a document or methodology page.
	"method_document_url": /\.pdf($|[?#])|doi\.org|\/doi\/|arxiv|journal|\/publications?\b|\/papers?\b|methodolog|technical[-_ ]?note|\/docs?\b|readthedocs|zenodo|\/catalog\b/i,

	// Year, version or link inside a source or citation (traceable origin).
	"traceable": /\b(19|20)\d{2}\b|\bv(ersion)?\s?\d|https?:\/\/|\bdoi\b/i,

	// Common French and English function words, for a simple language guard.
	"french_words":  /\b(le|la|les|des|du|une|est|et|pour|dans|sur|avec)\b/gi,
	"english_words": /\b(the|and|of|is|for|in|on|with|this|data)\b/gi,
} as const;
