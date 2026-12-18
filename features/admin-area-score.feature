# Pin for EAE-521: admin-area score behaviour, written at the level of the
# report (notes/area-score-refactor.md §1) — per-area popup values versus
# priority score percentages, the Low…High labels, and the Priority areas
# list order. The score ranks divisions by the overall value of their layers:
# each layer's per-area aggregate is min-max normalised across the areas
# present, averaged by the analysis weights, flipped per cell for an invert
# index, and stretched over the areas present to 1..100%. The lowest area
# reads AREA_SCORE_FLOOR (0.01); an area with no analysed cells reads the
# floor without moving the stretch. The area table's Low…High label comes
# from natural breaks fitted to the tier's area scores (the fixed 20% bands
# are the small/flat-tier fallback).
#
# Fixtures: the rows AND the payload bytes the scenarios consume are
# versioned under features/fixtures/ and re-asserted by its seed.py before
# every suite run (see features/fixtures/README.md). The three tomato layers the fixture pins
# (SUM aggregation, linear scale, the same demand/eai/ani index feeds as
# maize) reproduce the report's pair at District level under Energy Access
# Potential: IGANGA's popup reports 91 t and KASESE's 69 t, and the scores
# rank them in that same order. The scenarios build the analysis from scratch
# (open the tool, pick the country and use case, add the tomato layers)
# exactly as features/analysis-aggregation.feature does, then pin whatever
# the app renders, including the full District-level ordering of the listing.
#
# The harness has no Background support (lines before the first Scenario are
# dropped) and resets browser state between scenarios, so every scenario
# spells its setup out step by step and is fully self-contained.

@EAE-521 @regression
Feature: Admin-area scores rank districts by total production
  As a user of the Energy Access Explorer tool
  I want each district's popup values, priority score, label and list rank
    to be internally consistent with the analysis they summarise
  So that the EAE-521 fix — scores that follow the totals the popups show —
    cannot regress unnoticed

  # The report's own pair: the two districts' popup totals and their scores
  # rank in the SAME order — IGANGA's popup reports more tomatoes in total
  # (91 t > 69 t) and scores higher (60.7% > 57.4%). Both labels sit in the
  # same natural-breaks class (Medium-High).
  Scenario: the score ranks the districts in the same order as their popup totals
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
    And the area-score checks are ready
    And the priority areas listing is expanded
    And the priority areas page "1" is shown
    And the popup for the priority area "IGANGA" is opened
    And the "IGANGA" popup values are compared with "50" / "41" / "91" tons at "60.7%" labelled "Medium-High"
    Then I should see "popup-values: OK"
    And the popup for the priority area "KASESE" is opened
    And the "KASESE" popup values are compared with "51" / "18" / "69" tons at "57.4%" labelled "Medium-High"
    Then I should see "popup-values: OK"
    When the "IGANGA" and "KASESE" popup values rank totals and scores in the same order
    Then I should see "score-vs-total: OK"

  # The label column of the report's table: the Low…High label is
  # the area bucket published by area_score_table — natural breaks fitted to
  # the tier's area scores (jenks_breaks / bucket_in_edges), falling back to
  # the fixed 20% bands when the tier has fewer than five areas or distinct
  # scores. Both endpoints are pinned here with their popup figures, so a
  # scale change cannot land unnoticed: NAMISINDWA is the maximum and reads
  # "High"; JINJA sits in the second natural class and reads "Low-Medium".
  Scenario: the Low…High labels read off the district natural breaks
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
    And the area-score checks are ready
    And the priority areas listing is expanded
    And the priority areas page "1" is shown
    And the popup for the priority area "NAMISINDWA" is opened
    And the "NAMISINDWA" popup values are compared with "0" / "522" / "522" tons at "100.0%" labelled "High"
    Then I should see "popup-values: OK"
    And the popup for the priority area "JINJA" is opened
    And the "JINJA" popup values are compared with "26" / "12" / "38" tons at "30.4%" labelled "Low-Medium"
    Then I should see "popup-values: OK"

  # The on-screen Priority areas list is ordered by score, descending, over
  # the 19 districts that carry a score — 16 with analysed cells plus three
  # at AREA_SCORE_FLOOR (0.01). The score follows the totals, so this is also
  # the totals order (NAMISINDWA 522 t first, IGANGA 91 t second, KASESE 69 t
  # fourth). The pinned order is exactly what the listing renders, ties
  # included.
  Scenario: the Priority areas list ranks districts by their score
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
    And the area-score checks are ready
    And the priority areas listing is expanded
    And the priority areas count is compared with "19"
    Then I should see "priority-count: OK"
    When the priority areas list order is compared with "NAMISINDWA, IGANGA, LIRA, KASESE, MUBENDE, KAKUMIRO, KAYUNGA, BUGIRI, JINJA, MUKONO"
    Then I should see "list-order: OK"
    When the priority areas page "2" is shown
    And the priority areas list order is compared with "BUIKWE, LUUKA, NAMAYINGO, KIKUUBE, BUSIA, BUTALEJA, KOLE, MBALE, TORORO"
    Then I should see "list-order: OK"
