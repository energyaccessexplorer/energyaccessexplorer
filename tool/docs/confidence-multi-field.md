# Data Quality Score: multiple metadata fields per criterion

Method A of the confidence matrix, using several metadata fields for each criterion. This note explains how the score is built, which fields it reads, how each rule works and where its limits are. It is written for researchers and WRI reviewers. You don't need to read the code to follow it.

- Code: `src/confidence.ts` (the rules) and `src/confidence-config.ts` (every weight, threshold and keyword list)
- Tests: `test/confidence.test.ts`
- Sample results: `docs/confidence-multi-field-samples.md` and `.csv`, produced by `test/confidence-sample.ts`
- Changing a weight, rule or field: section 17
- Methodology version: `multi-field-0.2`

## 1. What the score is, and what it is not

The Data Quality Score summarises how well a dataset's metadata supports trusting it: how recent the data is, where it comes from, whether the collection method is described, whether accuracy and limitations are documented, and whether the origin can be traced.

- It **describes the metadata**. It does not inspect the data values.
- It **does not change the priority score**, the analysis or the ranking. It is shown next to them.
- It is **not a probability** that a result is correct.
- It is **deterministic and explainable**. The same metadata always gives the same score, and every rating comes with the text it was based on and a sentence explaining why. It applies fixed rules only: nothing is learned or generated at runtime.
- It only uses metadata the tool already loads with each dataset. Nothing is fetched, and links are never opened.

## 2. How the score is built

1. **Each field gets a rating from 1 to 5**, or **N/A** when the field gives no usable evidence. For example, the description might say what the data is but not how it was made.
2. **Each criterion averages its field ratings** using the field weights below. Fields that are N/A are skipped, and the remaining weights are rescaled. If every field is N/A, the criterion is N/A.
3. **The dataset score averages the rated criteria** using the criterion weights, again skipping N/A criteria:

   score = 100 × Σ (criterion weight × rating / 5) / Σ (weights of rated criteria)

   The scale runs from 20 (1/5 everywhere) to 100 (5/5 everywhere).
4. **Coverage** is the share of criterion weight that has a rating. **Below 60% coverage no score is shown.** The result is "Insufficient metadata", with the reason and the criteria that had no evidence. Ratings and evidence are still returned so a reviewer can see what is there.
5. **Bands:** the 20 to 100 range is split into five equal bands: Low, Medium-low, Medium, Medium-high, High (edges at 36, 52, 68 and 84). These names and colours must stay distinct from the priority-score bands.

Why N/A instead of a low rating? A missing or vague field means "we don't know", not "the data is bad". Folding gaps into the score as penalties would punish geographies that are still filling in their metadata. It would also make a well-documented old dataset look like an undocumented one. Gaps are also listed for the geography lead (section 8), and the 60% rule stops a score from resting on too little evidence. N/A is not neutral, though: the criterion drops out and the score is recalculated over the rest, which can move the score up or down. Some weak values do get a low rating on purpose, such as a citation that only says "accessed through EAE" (2 in Provenance).

## 3. Criterion weights

| Criterion | Default weight |
|---|---|
| Freshness | 20% |
| Source credibility | 20% |
| Collection methodology | 20% |
| Accuracy and validation | 20% |
| Provenance and transparency | 20% |

Equal weights were agreed at the Dec 7, 2026 client meeting and used in the Dec 9 handoff deck. They replace the earlier 30/25/20/15/10 draft. The weights sit in one object (`DEFAULT_CRITERION_WEIGHTS`) and can be overridden per call (`criterion_weights`). WRI said admins and working-group steering committees could later set different weights for their geography, for example 30% freshness and 10% methodology. Overrides are rescaled to add up to 100%. A weight of 0 removes that criterion.

## 4. Field mapping and weights

Each criterion's field weights add up to 100%. A field can serve more than one criterion when it shows something different in each. No criterion reads the same field twice, so evidence is never counted twice inside one criterion.

### Default: fields reused across criteria

| Criterion | Field (what it shows) | Weight | Why this field, why this weight |
|---|---|---|---|
| Freshness | `content_date` (age of the data) | 70% (100% for a single year) | The year the data represents is the real measure of freshness. |
| | `publication_date` (age of the release) | 30%, only for date ranges or future content dates | A range or a forecast doesn't give one clear year, so the release year helps. For a single content year it adds nothing, so it isn't scored. |
| Source credibility | `sources` (type of source) | 70% | The main evidence for primary, secondary, crowd-sourced or modelled data. |
| | `learn_more_url` (link to the provider) | 20% | A working link to the provider lets users check the source. |
| | `suggested_citation` (attribution) | 10% | Lowest weight: 43% of public citations are only the EAE boilerplate, and many repeat `sources` word for word. |
| Collection methodology | `description` (how the data was made) | 70% | The description is where the method is stated, when it is stated at all. |
| | `learn_more_url` (method document) | 30% | The method is often only in the linked paper or page. |
| Accuracy and validation | `cautions` (limitations, validation) | 70% | Cautions weigh more than description (WRI, Dec 7). It is where limitations, resampling and data loss are meant to be written. |
| | `description` (validation mentioned) | 30% | Some providers describe validation in the description. |
| Provenance and transparency | `sources` (traceability) | 60% | A named provider, ideally with a year, version or link. |
| | `suggested_citation` (traceability) | 40% | A citation naming the original provider makes the origin traceable. Weighted below `sources`. |

### Comparison variant: each field used once

| Criterion | Fields |
|---|---|
| Freshness | `content_date` 70% / `publication_date` 30% (same rule as above) |
| Source credibility | `sources` 100% |
| Collection methodology | `description` 70%, `learn_more_url` 30% |
| Accuracy and validation | `cautions` 100% |
| Provenance and transparency | `suggested_citation` 100% |

Both variants run on the same code (`variant: "reuse"` or `"once"`). Section 10 shows how much the choice matters.

### Compared with the Dec 9 handoff deck

The deck proposed within-criterion weights for discussion. They were adjusted as follows, based on WRI's feedback at the Dec 7 meeting and on testing against real metadata.

| Criterion | Deck proposal | This implementation | Reason for the change |
|---|---|---|---|
| Freshness | content_date 70%, publication_date 30% | Same, but content_date counts 100% for a single year | The deck says to use one date at 100% when the dates are equivalent. Publication date only adds information for ranges and forecasts. |
| Source credibility | sources 70%, suggested_citation 15%, learn_more_url 15% | sources 70%, learn_more_url 20%, suggested_citation 10% | 43% of public citations are only the EAE boilerplate, so the citation is the weakest evidence here. |
| Collection methodology | description 75%, learn_more_url 25% | description 70%, learn_more_url 30% | The method is often only in the linked paper or page. |
| Accuracy and validation | cautions 45%, description 35%, learn_more_url 20% | cautions 70%, description 30% | WRI asked for cautions to weigh more than description. A link that is never opened cannot show accuracy. |
| Provenance and transparency | sources 50%, suggested_citation 35%, license 15% | sources 60%, suggested_citation 40% | WRI said a license limits use, not trustworthiness, and can be skipped. |
| Freshness curve | Linear, reaching 0 at five years | −0.5 per year after the first, floor 1 | Avoids a cliff and an automatic zero for old data that is still the latest available. Old-but-current data uses documented exceptions. |
| Source ratings | Illustrative: WRI primary vs external | By type of source (primary, secondary, crowd-sourced, modelled) | Organisations and geographies are not ranked. |

Not implemented from the deck: **dynamic criterion weighting**, where a researcher picks the criteria they care about and the weights are redistributed (for example 35/35/10/10/10). The deck marks that split as "not yet agreed". The code already accepts any criterion weights, so adding the rule once it is agreed is a small change.

## 5. Rating rules, field by field

All text rules are case-insensitive keyword checks on the original (untranslated) metadata. The keyword lists are in `TERMS` in the config file, so a reviewer can check them.

### content_date and publication_date (Freshness)

| Situation | Rating |
|---|---|
| 0 or 1 year old | 5 |
| Each further year | −0.5 |
| Floor | 1 (reached at 9 years) |

So 2 years old rates 4.5, 5 years 3, 6 years 2.5, 8 years 1.5. There is no cliff at five years. EAE's five-year policy is reported separately as `exceeds_five_year_rule`, measured from the content date.

- **Year only** (`"2022"`, or the number 2022): used as is.
- **Range** (`"2018-2023"`): the end year is used, and publication date then counts 30%. The range is also flagged, because the CMS now needs a single content year before a dataset can go public. The 49 public ranges are older records.
- **Future content date** (`"2030"`): N/A and flagged (a forecast, or an entry error). If a publication year exists, freshness falls back on it.
- **Malformed** (`"2019/20"`, `"circa 2010"`, an end year before the start year): N/A and flagged, never guessed.
- **Publication before the content period**: flagged, because it can mean a forecast or an entry error. Six Uganda land-cover layers in the sample have content 2022 but published 2021.
- **Created and updated dates are never read.** They record when the CMS row changed, not when the data was collected.

**Documented exceptions (census-style data).** Some data is old but still the latest available, like a census on a ten-year cycle. A configured exception gives the dataset its own update cycle, and its age is measured against that cycle. A 2018 census in 2026 on a 10-year cycle counts as 4 years on the normal five-year scale, so it rates 3.5 instead of 1.5, and it no longer breaks the five-year rule. Exceptions are listed in `FRESHNESS_EXCEPTIONS` by dataset id or category. The list is empty for now: there is no structured exception field in the metadata yet. Text such as "latest census available" in cautions or description is only **reported** (`exception_hint`), never applied automatically. A text match isn't strong enough to change a rating.

**Latest available data.** At the Dec 21, 2026 client meeting WRI agreed that a person should be able to tick a box saying a dataset is the latest available, so that its age doesn't lower its score. The scorer supports this through `latest_available`, set per dataset. When it is true:

- Freshness rates 5 (`FRESHNESS.latest_available_rating`), and the reason says the dataset was marked. The real age is still reported.
- It doesn't count as breaking the five-year rule, and it takes priority over an update cycle.
- Nothing else changes. A missing, malformed or future content date stays N/A.

WRI didn't set an exact rating. 5 is the direct reading of "age doesn't lower the score", and a lower value can be set in the config. The tick box is `latest_available` in the metadata section of the CMS dataset form, next to `content_date`. WRI also wants the cautions to say that the data is the latest available, so users can see it; the hint on the tick box asks for that.

**Publication date for every dataset.** WRI would like publication date to count more once data providers fill it in (Dec 21). `PUBLICATION_DATE_RULE` controls this. The default, `"when_needed"`, is the rule above. `"always"` counts publication date at 30% wherever there is one. Today 166 of the 1,328 public datasets have one. Switching to `"always"` would change 77 scores: 70 up and 7 down, by 1.8 points on average and 4.8 at most. It mostly raises scores because a release is usually newer than the data in it.

### sources (Source credibility, Provenance)

Type of source (Source credibility):

| Classification | Rating |
|---|---|
| Primary data (collected first-hand) | 5 |
| Secondary data from a named provider | 4 |
| Crowd-sourced (OpenStreetMap, healthsites.io) | 3 |
| Modelled or simulated, confirmed (see section 6) | the rating above × 0.75 (4 becomes 3) |
| No provider named (empty, "various", "N/A") | N/A |

Secondary isn't treated as weak: a national statistics office or a peer-reviewed global product is secondary and rates 4. **Organisations are not ranked.** A statistics bureau in Uganda and one in Mozambique get the same rating. The rule looks at the type of source, never at the name of the organisation or the geography.

Traceability (Provenance): provider plus a year, version or link rates 5. Provider only rates 4. A vague source rates 2.

### suggested_citation (Source credibility, Provenance)

The EAE boilerplate ("Accessed through Energy Access Explorer, [date]...") is removed before the citation is judged.

| Situation | Attribution (Source credibility) | Traceability (Provenance) |
|---|---|---|
| Names the original provider and EAE | 5 | 5 with a year, version or link, otherwise 4 |
| Names the original provider only | 4 | same as above |
| Only the EAE boilerplate | N/A | 2 |
| Repeats the sources text | N/A when `sources` is in the same criterion (counted once) | same rule |
| Empty | N/A | N/A |

A citation naming the provider plus EAE is therefore stronger than EAE alone, as WRI asked.

### learn_more_url (Source credibility, Methodology)

The URL text is read, and the page is never opened.

- A document or methodology link (`.pdf`, `doi.org`, `/publications`, `methodology`, `/catalog`...) rates 5 for methodology.
- Any other provider page rates 4 for both uses.
- A link back to energyaccessexplorer.org, or a value that isn't a web address, is N/A (and a malformed value is flagged).

### description (Methodology, Accuracy)

- **Method:** explicit production wording ("collected", "survey", "census", "derived", "calculated", "modelled", "interpolated", "resampled", "satellite"...) rates 4. A description that only says what the data is or why it is used is N/A, not low, because the method may be in the linked document. Loose words like "based on" or "using" don't count.
- **Validation:** mentions of validation or accuracy rate 4. An explicit statement that the data isn't checked rates 2.
- **Language guard:** the keyword rules only cover English. A description that reads as French (by common function words) is N/A for both uses, with a rationale saying why. The raw public metadata is almost entirely English: only 6 of 1,328 descriptions contain accented letters, and those are place names. Translations are stored in separate `*_translations` fields, which the score never reads.

### cautions (Accuracy)

| Cautions say | Rating |
|---|---|
| A quantified or referenced validation ("overall accuracy 87%", "validated against ground truth") | 5 |
| Both a validation and a gap | 3 |
| Any real documented limitation | 3 |
| An explicit gap ("not verified manually", "not all points have been validated") | 2 |
| Nothing, or only "N/A" or "none" | N/A |
| Only a license or copyright notice (33 public datasets, mostly Kenya) | N/A, and flagged |

**No cautions is not proof of accuracy**, so it is N/A, not 5. A documented limitation rates a middle 3: it is good practice and tells users how far to rely on the data, but it says nothing about the data being accurate. No public dataset currently quantifies validation in its cautions, so in practice Accuracy and validation tops out at 4 (a description that mentions validation) or 3.

## 6. Primary, secondary and simulated data

The classification reads the fields in order of reliability: `sources`, then `cautions`, then `description`, then the learn-more URL text. It returns the type, a modelled/simulated status, and every phrase that matched with its field, so a reviewer can see exactly why.

- **Primary.** In `sources` a phrase such as "primary survey", "primary data" or "field survey" is enough. In cautions or description the text must also say the data **was collected** that way ("collected through primary data collection by CREEC"). This stops false matches seen in real metadata: "they may require field visits to confirm the accuracy" (a DR Congo OpenStreetMap layer) and "some sites come from earlier studies and field visits". A WRI name or a wri.org link on its own is not primary: "accessed from Resource Watch (wri.org)" is secondary.
- **Crowd-sourced.** OpenStreetMap or healthsites.io in sources or the URL.
- **Secondary.** Any other named provider.
- **Modelled or simulated.** Words such as modelled, modelling, simulated, estimated, predicted, projected, interpolated, downscaled, machine learning, deep learning.
  - **Confirmed** when found in `sources` or `cautions`. WRI's guidance is that cautions are the right place to check for simulated data. This applies the 0.75 adjustment. Real examples: Global Wind Atlas ("uses two major modeling components"), MapSPAM crops ("cross-entropy model produce estimates"), DR Congo consumption tiers ("estimated from night-time light radiance").
  - **Possible** when found only in the description or URL. This is shown as context with no adjustment, because descriptions often use "estimate" loosely.
  - Negations such as "not modelled" or "not estimated" are removed before the check.

On all 1,328 public datasets the classification gives 1,140 secondary, 26 crowd-sourced and 11 primary (survey layers), and 151 unknown (no usable sources). 111 are confirmed modelled through sources or cautions, and 119 more are possibly modelled through the description only.

## 7. What is never scored

| Field | Why |
|---|---|
| `download_original_url` | Partner data often has no public download (WRI, Dec 7). Its absence is never penalised or flagged. |
| `license` | A restrictive license limits use, not trustworthiness (WRI, Dec 7). Present, restricted or absent gives the same score. Absence is only a completeness flag. |
| `spatial_resolution` | Not scored. Resampling and data-loss concerns belong in cautions, which are scored. |
| `created`, `updated` | They record CMS edits, not the age of the data. |

## 8. Completeness flags for the geography lead

Missing or broken metadata is listed per dataset (`completeness`), so the geography lead can fix it. The list itself adds no penalty, but the same gaps already affect the ratings they feed: a missing field makes its rating N/A, a boilerplate-only citation rates 2 in Provenance, license text in cautions is treated as no cautions, and a legacy date range changes how Freshness is calculated.

- **Missing:** license, learn_more_url, cautions (WRI asked that these always be filled), content_date, sources, suggested_citation, description (required by the EAE QA/QC guidelines).
- **Broken:** a malformed or future date, a legacy year range, publication before content, license text in cautions, a placeholder caution, a boilerplate-only citation, or a malformed learn-more value.

The QA/QC guidelines also list the source download link, but it is deliberately left out because WRI said partner data may legitimately have none.

## 9. Combined assessment for the analysis

`score_analysis()` takes the datasets taking part in the current analysis, each with its share of the analysis weight, and returns:

- the **combined score**: the analysis-weighted average of the dataset scores
- the **share of analysis weight that has a dataset score**. Below 60% the combined score is withheld as "Insufficient metadata", naming the datasets without a score.
- a rating per criterion, weighted the same way
- the **weakest dataset**
- every dataset's own result, for drill-down
- counts of completeness issues

Filter layers (key-delta, exclusion and inclusion buffers) carry no weight in the analysis, so they are listed with their own scores but don't enter the average. If every weight is 0, datasets count equally and the result says so.

**How it plugs into the tool.** `analysis_confidence(index)` in `src/analysis.ts` takes the datasets of the current analysis and their weights from the same functions the analysis uses (`datasets()` and `weights_for()`), and each dataset's raw metadata (`ds.metadata`). It only reads them: the priority score, its colours and the ranking don't change. Nothing is refetched, and dataset scores are cached per metadata object.

Users see the number and the band under the priority score of the location they opened (`renderConfidence()` in `src/right-panel-prioritization-tab.ts`), or "Not enough information" when the score is withheld. The score describes the analysis, so every location shows the same one. The badge is grey so it doesn't read as part of the priority scale; WRI hasn't chosen colours yet. The explanation is in the "About Energy Access Explorer prioritization" window. All texts are in `locales/translations.csv`, under `right_panel.prioritization.confidence` and `modal.eae_info.confidence`.

## 10. Sample results on real public datasets

The full tables are in `docs/confidence-multi-field-samples.md`. The sample is 106 real public datasets: all of Uganda (40), 32 of the 33 in DR Congo, 30 from Kenya, and four reference examples from Indian states. A run over all 1,328 public datasets (not committed) is summarised at the end of that file.

| | Uganda | DR Congo | Kenya | All 1,328 public |
|---|---|---|---|---|
| Withheld (below 60%) | 1 of 40 | 0 of 32 | 2 of 30 | 133 |
| Median score (reuse) | 80.0 | 81.4 | 75.8 | 76.0 |
| Most common N/A | Methodology (6), Accuracy (6) | none | Accuracy (6) | Accuracy (535), Methodology (365) |

**Reused vs once.** On the Uganda, DR Congo and Kenya datasets the two variants differ by about 1.5 points on average, and never by more than 4. Over the whole catalogue the average gap is 4.0 points, and 508 of 1,195 datasets differ by 5 points or more. **Every one of those 508 has a citation that is only the EAE boilerplate.** With each field used once, Provenance rests on the citation alone, so the boilerplate gives Provenance 2. With reuse, `sources` also counts, giving 3.2. Freshness and methodology are identical in both variants, and source credibility and accuracy differ by less than 0.1 on average. So the choice matters little where citations are complete, and a lot where they aren't. Reuse gives the more stable result while citations are being filled in. "Once" exposes the citation gap more sharply.

The "changed band" counts in the sample file look larger than the point differences suggest. That's because many scores sit exactly on a band edge (80 vs 84, where 84 starts High).

**Spread.** 94 of the 106 sample datasets fall in Medium-high. The score mainly separates datasets by age, by missing cautions and descriptions, and by confirmed modelled data. Finer differences need richer metadata, such as quantified validation in cautions, or a different band scheme (open question 3).

## 11. Advantages, feasibility and performance

**Advantages of using several fields per criterion**

- **Fewer gaps.** When one field is empty or vague, another field in the same criterion can still give evidence. Across all public datasets, using each field only once leaves 46 more datasets with no Accuracy rating (581 vs 535) and 19 more with no Source credibility rating (151 vs 132).
- **One weak field doesn't dominate.** A citation that only says "accessed through EAE" pulls Provenance down to 2 when it is the only field, but to 3.2 when sources also counts. This is where the two variants differ most (section 10).
- **Fields can check each other.** A named provider in sources plus "modelled" in cautions gives a more accurate picture than either field alone.
- **Explainable.** Every rating lists the fields used, their own ratings, the matched phrase and a reason, so a reviewer can see why a dataset scored as it did.
- **Cheap.** It reuses metadata the tool already loads. There is no new pipeline, service or dependency.


- **Feasibility.** Every input is already loaded with each dataset (`ds.metadata`), and the logic is plain TypeScript with no new dependency. It runs in the browser. 90% of public datasets get a score, and the 10% withheld are mostly helper or boundary layers with almost no metadata.
- **Speed** (measured by the test suite on a laptop; times vary by machine):
  - Scoring 5,000 selected datasets from cold: about 0.5 s (about 100 µs each)
  - Recalculating after an add or remove with 5,000 selected: about 4 ms
  - Scoring all 1,328 public datasets uncached: about 0.1 s
  - Real analyses use tens of datasets, so recalculation is effectively instant, including for large geographies.

## 12. Assumptions

- The year in `content_date` is the year the data represents. The end year of a range is used.
- A named provider in `sources` means secondary data unless the text says the data was collected first-hand.
- Modelled data is confirmed only by `sources` or `cautions`.
- Any real caution is a documented limitation (3), unless it reports validation (5) or a gap (2).
- The raw metadata is the original text, and translations live in separate fields.
- Ages are measured from the current year (tests and samples fix it at 2026).
- The 60% coverage threshold and the five equal bands are starting points that need WRI approval.

## 13. Limitations

- **Keyword rules are blunt.** They can miss a method described in unusual words, or misread an unusual sentence. Every rating shows the phrase it matched so mistakes are visible, and the keyword lists are short and easy to review.
- **English only.** Non-English text is N/A rather than misread. This is fine for today's metadata but would need term lists per language later.
- **Links aren't opened.** A learn-more link is credited for existing and for looking like a document, not for what it contains.
- **Little spread.** Most public datasets land in Medium-high (section 10).
- **Accuracy is thin.** No public dataset quantifies validation in its cautions, so the top rating is rarely reachable. 41% of public datasets have no cautions at all.
- **Update cycles need a structured field.** Until the CMS has one, datasets with their own update cycle are a hand-kept list. The "latest available" tick box covers the simpler case.
- **"Latest available" depends on the person ticking it.** It needs reviewing when newer data is published, or an old dataset keeps a 5 for freshness.
- **Equal weights within the analysis.** The combined score uses the analysis weights. It doesn't consider how much each dataset's area actually contributes to a given cell.

## 14. Recommendations and open questions

### Recommendations

1. **Use multiple fields per criterion, with reuse as the default.** It gives fewer N/A ratings and a steadier result while metadata is still being filled in. The "once" variant stays available for comparison.
2. **Keep the 60% coverage rule for now.** 90% of public datasets get a score under it, and the ones that don't have almost no metadata.
3. **Ask geography leads to fix the most common gaps**, which the completeness flags list per dataset:
   - 574 citations that only say "accessed through EAE": add the original provider
   - 548 datasets without cautions
   - 33 cautions that hold license text instead of limitations
   - 49 legacy date ranges
4. **Add structured CMS fields** for what text rules can only guess: an update cycle (census-style exceptions), a primary-data flag, and a place for quantified accuracy (for example overall accuracy, RMSE or Kappa, as the QA/QC guidelines ask).
5. **Revisit the bands once metadata improves.** Today most datasets land in Medium-high, so the bands separate them only weakly.
6. **Next engineering step:** the full breakdown per dataset in the CMS (WRI, Dec 21). Users see only the number and the band. Weights chosen by the user stay out of the tool for now, because WRI was concerned about complicating the interface. The scorer already accepts them.
7. **Compare with the single-field approach** on the same fixture and scale before choosing one (section 15).

### Open questions for WRI

1. **60% coverage threshold.** Keep it, or change it?
2. **Latest available.** WRI agreed to a tick box (Dec 21). The CMS field is called `latest_available` for now. Is that name fine, who may set it, and is a freshness rating of 5 right?
3. **Bands.** Keep five equal bands, or calibrate them, for example on the spread of public datasets? Which colours, distinct from the priority bands?
4. **Boilerplate-only citations** rate 2 in Provenance (confirmed for now). Should that stay once all citations are expected to name the provider?
5. **Reuse or once.** Reuse is the default. Is WRI comfortable with that, given section 10?
6. **Filters.** Should filter layers stay out of the combined score?
7. **Primary data.** Should geography leads be able to mark a dataset as primary directly, instead of relying on wording?

## 15. Comparing with the single-field approach

The single-field version (one metadata field per criterion) is being built separately. To compare the two fairly:

1. Score the same datasets with both. The sample fixture (`test/fixtures/confidence-sample.json`) and the CSV output (`docs/confidence-multi-field-samples.csv`, one row per dataset and variant) are ready for that.
2. Use the same scale (20 to 100), the same 60% rule and the same reference year, so differences come from the field choices only.
3. Compare per criterion, not just the total. The "once" variant here is already close to a single-field design for Source credibility, Accuracy and Provenance, so it shows where extra fields change the result.
4. Look at the cases where they disagree most and read the evidence for each. That shows which approach matches a reviewer's judgement better.
5. Compare coverage too. More fields per criterion means fewer N/A criteria and fewer withheld datasets.

## 16. Running it

```bash
node --experimental-strip-types --test test/confidence.test.ts
```

```bash
node --experimental-strip-types test/confidence-sample.ts
```

The sample script rewrites the two `docs/confidence-multi-field-samples.*` files from the fixture. Pass a path to a JSON copy of the public datasets endpoint to add the whole-catalogue comparison.

## 17. How to change it

Almost everything is a value in `src/confidence-config.ts`. After any change, raise `METHODOLOGY_VERSION`, run the tests and the sample script (section 16), and update this note. Some tests check the current values on purpose, so update those along with the rule.

### Settings

| To change | Edit |
|---|---|
| How much each criterion counts | `DEFAULT_CRITERION_WEIGHTS`, or pass `criterion_weights` for one geography or user. Any positive numbers work; they are rescaled to 100%. 0 removes a criterion. |
| How much each field counts inside a criterion | `FIELD_WEIGHTS`. Each criterion must add up to 1. |
| How fast freshness drops, and its lowest value | `FRESHNESS.decline_per_year`, `FRESHNESS.full_rating_max_age`, `FRESHNESS.floor` |
| The rating for "latest available" data | `FRESHNESS.latest_available_rating` |
| When publication date counts | `PUBLICATION_DATE_RULE`: `"when_needed"` or `"always"` |
| An update cycle for a dataset or category | `FRESHNESS_EXCEPTIONS` |
| Ratings for primary, secondary and crowd-sourced data | `SOURCE_TYPE_RATING` |
| The reduction for modelled data | `SIMULATED_MULTIPLIER` |
| How much evidence a score needs | `MIN_ASSESSMENT_COVERAGE` (dataset), `MIN_ASSESSED_ANALYSIS_WEIGHT` (combined score) |
| The names or number of bands | `CONFIDENCE_BANDS`. Bands are always equal in width; uneven ones need a change to `band_for()` in `src/confidence.ts`. |
| The words a rule looks for | `TERMS` |
| Which empty fields are listed for the geography lead | `REQUIRED_FIELDS` |

### The "latest available" tick box

- The field is `latest_available` in `admin/src/datasets.js`, saved as true or false inside the dataset's `metadata`. No database change is needed. A dataset that doesn't have it yet counts as not ticked.
- `analysis_entries()` in `src/confidence.ts` reads it. Only a real `true` counts.
- To score one dataset by itself, pass `latest_available` in the options of `score_dataset()`.

### Adding a new metadata field

This needs a small code change as well as a weight:

1. In `src/confidence-config.ts`, add the field to `FieldKey` and the question it answers to `Aspect` and `ASPECT_FIELD`.
2. Give it a weight in `FIELD_WEIGHTS`, and lower the others so the criterion still adds up to 1. Do this for both variants, or only for "reuse".
3. In `src/confidence.ts`, write a function that turns the field's value into a rating from 1 to 5, or null (N/A) when it says nothing useful, with a reason. Add it to `by_aspect` in `score_dataset()`. The type check fails until this is done.
4. Add tests for a good value, a poor value and an empty one.

Datasets that don't have the new field yet are not marked down: it is N/A and the other fields take its share.
