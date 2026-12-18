# Extended pin for EAE-521 (companion to features/admin-area-score.feature):
# the surfaces that consume the area scores —
#
#   (1) the Prioritization tab's per-index "Index Priority" card for an
#       OPENED ADMIN AREA (tool/src/right-panel-prioritization-tab.ts
#       adminAreaEntry/buildEntries): one row per index, each index's OWN
#       score labelled with its published area bucket (area-scores.ts
#       area_score_table: natural breaks over the tier's area scores, fixed
#       20% bands as the small/flat-tier fallback), plus the location-summary
#       percentage the rows sit next to.
#   (2) the same card for the pixel variant (pixelEntry + score_bucket on the
#       fixed 20% bands) reached through the "Prioritized Areas - 1km²"
#       analysis level, where map clicks never resolve to an admin feature.
#   (3) the summary/PPT path (features/ppt-report.feature style: intercept the
#       download, unzip, read the deck itself): the map slides' per-area
#       colouring/buckets, the prioritised-districts table rows, and the
#       published per-area index scores the deck's choropleth was painted
#       from.
#
# Fixture strategy: identical to features/admin-area-score.feature — the
# versioned fixtures under features/fixtures/, re-asserted by seed.py before
# every run (see features/fixtures/README.md), the pinned tomato SUM layers.
# Country / use case / layers / District level are spelled out the same way
# so every number here is cross-referenceable with the score pin: popup
# totals IGANGA 50/41/91 t, KASESE 51/18/69 t, NAMISINDWA 0/522/522 t at
# 100.0%, JINJA 26/12/38 t.
#
# What is pinned and why it looks odd — the point of the pin:
#
#   The Index Priority card renders the BUCKET LABEL ONLY per row
#   (right-panel-prioritization-tab.ts makeRow writes the translated bucket
#   label into .index-priority-value; the raw entry value is computed but
#   never rendered — verified live and in the source). Each row reads its
#   OWN index's score, so labels can differ from the current-index badge
#   percentage beside them (the badge is the CURRENT index's score). Pinned
#   verbatim.
#
#   The published per-area index scores (the {score, bucket} pair) are pinned
#   in the summary scenario: summary presentation generation runs every
#   index's analysis and publishes its area table (tool/src/summary.js
#   generate_summary_data), and the "per-area index scores are read back"
#   step reproduces the natural-breaks bucket derivation independently over
#   those published scores (in-page arithmetic, never imported) and compares
#   score AND derived bucket against quoted numbers. The published buckets
#   are the same labels the card renders, so the two halves of the pin
#   cross-check each other.
#
# All quoted expectations are the ACTUAL values observed on the running app
# at the time of writing; nothing is re-derived from the implementation.

@EAE-521 @regression
Feature: Each index's rows and the summary deck bucket that index's own score on its published scale
  As a user of the Energy Access Explorer tool
  I want each opened area's per-index rows, the pixel variant and the summary
    presentation to agree with the analyses they summarise
  So that the EAE-521 consumer migration preserves exactly the behaviour
    pinned here

  # The "Index Priority" card for the divergent pair. Each district's four
  # rows (current index first, demand/supply as subordinate rows of it, then
  # the assistance-need index) carry only a bucket label — the published area
  # bucket of that row's OWN index score (natural breaks over the tier's area
  # scores). Supply has no datasets in this fixture and reads "—". IGANGA and
  # KASESE read "Medium-High" on the current and demand indices and
  # "Low-Medium" on the Assistance Need Index.
  # The final claim pins the inversion itself: the assistance-need scores
  # rank the two districts in the OPPOSITE order to their priority scores
  # (KASESE's Assistance Need score above IGANGA's, IGANGA's priority score
  # above KASESE's).
  Scenario: the per-index rows bucket each index's own score on its published natural breaks
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When the analysis area level is set to "District"
    And I switch to the "Prioritization" tab
    And the priority areas listing is expanded
    And the priority areas page "1" is shown
    And the popup for the priority area "IGANGA" is opened
    And the index priority card has rendered
    And the "IGANGA" index priority card is compared with "Medium-High" / "Medium-High" / "—" / "Low-Medium" at "60.7% priority score" named "IGANGA, BUSOGA, Eastern, Uganda"
    Then I should see "index-card: OK"
    And the popup for the priority area "KASESE" is opened
    And the index priority card has rendered
    And the "KASESE" index priority card is compared with "Medium-High" / "Medium-High" / "—" / "Low-Medium" at "57.4% priority score" named "KASESE, TORO, Western, Uganda"
    Then I should see "index-card: OK"
    When the "IGANGA" and "KASESE" assistance-need scores run opposite to their priority scores
    Then I should see "ani-vs-score: OK"

  # The two ends of the score spread still invert in the assistance-need
  # column: NAMISINDWA scores 100.0% and its Assistance Need row reads "Low",
  # while JINJA's Assistance Need row reads "Medium" against its own 30.4%
  # score's "Low-Medium" label. The current-index rows (the first quoted label
  # per district) are the same Low..High labels the admin-area score pin
  # quotes for the popups — so the two pins agree on the current-index column.
  Scenario: the score endpoints invert in the assistance-need column
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When the analysis area level is set to "District"
    And I switch to the "Prioritization" tab
    And the priority areas listing is expanded
    And the priority areas page "1" is shown
    And the popup for the priority area "NAMISINDWA" is opened
    And the index priority card has rendered
    And the "NAMISINDWA" index priority card is compared with "High" / "High" / "—" / "Low" at "100.0% priority score" named "NAMISINDWA, BUGISU_SEBEI, Eastern, Uganda"
    Then I should see "index-card: OK"
    And the popup for the priority area "JINJA" is opened
    And the index priority card has rendered
    And the "JINJA" index priority card is compared with "Low-Medium" / "Low-Medium" / "—" / "Medium" at "30.4% priority score" named "JINJA, BUSOGA, Eastern, Uganda"
    Then I should see "index-card: OK"
    When the "NAMISINDWA" and "JINJA" assistance-need scores run opposite to their priority scores
    Then I should see "ani-vs-score: OK"

  # The pixel variant of the same card: at the "Prioritized Areas - 1km²"
  # analysis level a map click can never resolve to an admin feature
  # (mapbox.js get_clicked_admin_area_item short-circuits on the 'raster'
  # variant), so map-info's rasterIndex path feeds buildEntries' pixelEntry —
  # each index's per-cell value bucketed through score_bucket (the fixed 20%
  # bands), unlike the admin-area rows which read the published area table's
  # natural-breaks buckets.
  # The pixel inspected is the first analysed cell of KASESE in raster order
  # (the step picks it the same way every run). The fixture's raster is coarse
  # (KASESE's analysed cells all carry one value), so the pin guards the
  # pixelEntry PATH.
  # (The pixel popup's score row is deliberately not pinned: it is computed
  # from the 50 m POI snap target of the click, not from the inspected cell —
  # see the steps file.)
  Scenario: a pixel inspection buckets every index on the fixed bands
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When the analysis switches to the pixel-area level
    And I switch to the "Prioritization" tab
    And the "KASESE" pixel is opened for inspection
    And the index priority card has rendered
    And the pixel index priority card is compared with "Medium-High" / "Medium-High" / "—" / "Low-Medium"
    Then I should see "pixel-card: OK"

  # The summary/PPT path. The presentation is generated for real, unzipped
  # from its own bytes, and read back: the map slides' choropleths (one
  # 605x637 PNG per index, painted per area with the published area bucket's
  # colour — summary.js variant_raster), the slides' own Low/Medium/High scale
  # rows, and the prioritised-districts table (rank / score / Low..High label
  # per area).
  # Finally the per-area index scores are read back from the published area
  # tables and compared — values AND independently derived buckets (natural
  # breaks over the areas present) — against quoted numbers. Demand and the
  # current index coincide in this fixture (supply has no datasets, so the EAI
  # feed is demand alone): their maps are the same picture and their values
  # are the same numbers, pinned as such.
  Scenario: the summary presentation carries the per-area buckets and published scores
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    And the analysis area level is set to "District"
    And the PowerPoint download is intercepted
    When I switch to the "Prioritization" tab
    And the summary presentation is generated
    And the presentation is unzipped
    And the presentation's map slides are extracted
    And the presentation's map colouring is compared with eai "IGANGA #fd9b6b Medium-High | JINJA #832681 Low-Medium | KASESE #fd9b6b Medium-High | NAMISINDWA #fcfdbf High" demand "IGANGA #fd9b6b Medium-High | JINJA #832681 Low-Medium | KASESE #fd9b6b Medium-High | NAMISINDWA #fcfdbf High" ani "IGANGA #832681 Low-Medium | JINJA #d8456c Medium | KASESE #832681 Low-Medium | NAMISINDWA #2c115f Low"
    Then I should see "ppt-map: OK"
    When the presentation's prioritised districts are compared with "NAMISINDWA 1 100.0% High | IGANGA 2 60.7% Medium-High | KASESE 4 57.4% Medium-High | JINJA 9 30.4% Low-Medium"
    Then I should see "ppt-table: OK"
    When the per-area index scores are read back and compared with eai "IGANGA 0.606789 Medium-High | JINJA 0.303967 Low-Medium | KASESE 0.574203 Medium-High | NAMISINDWA 1.000000 High" demand "IGANGA 0.606789 Medium-High | JINJA 0.303967 Low-Medium | KASESE 0.574203 Medium-High | NAMISINDWA 1.000000 High" ani "IGANGA 0.403211 Low-Medium | JINJA 0.706033 Medium | KASESE 0.435797 Low-Medium | NAMISINDWA 0.010000 Low"
    Then I should see "index-values: OK"
