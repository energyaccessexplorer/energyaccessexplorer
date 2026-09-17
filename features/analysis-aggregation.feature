# Regression cover for EAE-505, which revised the contract EAE-500 and EAE-501
# established. Written at the same level as the original reproduction: the
# analysis is built from scratch (open the tool, pick the country and use case,
# add the tomato layers), then asserted with explicit quoted values.
#
# The harness has no Background support (lines before the first Scenario are
# dropped), so every scenario spells its setup out step by step and is fully
# self-contained — the harness resets browser state between scenarios.
#
# Contract under test (EAE-505, on top of EAE-500's bands and EAE-501's export):
#   - the Data-tab cards aggregate only the cells that HAVE A PRIORITY SCORE,
#     restricted to the geography outline, reading the area-weighted sum/average
#     band. The bands are unchanged; what came back is the cell set, so the
#     numbers move with the range/class selections again;
#   - "has a priority score" is ONE definition (analysis.js
#     has_priority_score()), used by the cards' aggregation mask and by the
#     priority-cell list the CSV export is built from. Change the rule there and
#     both the rows that carry a score and the cells the cards average over move
#     together — the reconciliation below is asserted as an equality for that
#     reason;
#   - a card for a selected area (the map-info panel) uses the same rule inside
#     that area, so area cards are consistent with the country card;
#   - the areas CSV still covers EVERY area (EAE-501), so its columns sum to the
#     outline totals while the rows carrying a priority score reproduce the
#     cards exactly;
#   - the map colours, the "Priority areas" listing (and its pagination), the
#     PowerPoint report and the Prioritization tab's share cards are UNCHANGED —
#     the share cards still report the whole geography, with the "Outside the
#     analysis" bucket — so those 90 bottom-band cells stay coloured and listed
#     while no longer being counted;
#   - the card sentence reads "in the analysed area" in en/fr/zh.
#
# Numbers below are for the default analysis area (Prioritized Areas - 1 km²)
# with Uganda + "Strategic and Integrated Energy Planning" and the three tomato
# layers, which is the scenario the EAE-500 fix was verified with. Priority-score
# cells: 942 of the outline's 243,296 (1,032 carry any index at all; the 90 below
# are the bottom band, whose index lands a hair under zero).

@EAE-505 @EAE-500 @EAE-501 @regression
Feature: Data-tab cards report the analysed area; the export still covers every area
  As a user of the Energy Access Explorer tool
  I want the Data cards to total the area my analysis keeps, and the download to
    keep covering every area
  So that the cards answer "what is left in my analysis" and the export can be
    reconciled with them by summing the rows that carry an analysis

  Scenario: the Data-tab cards total the cells with a priority score and the CSV covers every area
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When I open "Analysis Results" and switch to the "Data" tab
    Then I see a "Tomato All Production" card reporting a total of "1,113" tons
    And I see a "Tomatoes Irrigated Production" card reporting a total of "391" tons
    And I see a "Rainfed Tomato Production" card reporting a total of "722" tons
    When I switch to the "Prioritization" tab
    And I export the high-priority areas CSV
    And the CSV row count is compared with the valid outline cell count
    Then I should see "csv-rows: OK"
    When I sum each of the three tomato columns across every row of the CSV
    And the CSV sums are compared with the outline totals "32,446" / "439" / "32,007"
    Then I should see "csv-outline-sums: OK"
    When the CSV rows carrying a priority class are summed
    And the CSV priority-score sums are compared with the cards "1,113" / "391" / "722"
    Then I should see "csv-priority-sums: OK"

  # The share cards are untouched by EAE-505: they still cover the whole
  # geography — the same universe EAE-502 put them on — so the Area share
  # reports the geography's 243,296 km², and the cells outside the analysis keep
  # their own "Outside the analysis" bucket so the rows add up to the headline.
  Scenario: the share cards still cover the whole geography
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When I switch to the "Prioritization" tab
    And the area share is compared with "243,296"
    Then I should see "area-share: OK"
    When the population share sentence names its unit "people"
    Then I should see "share-unit: OK"
    When each share card's buckets are summed and compared with its total
    Then I should see "share-buckets: OK"

  # Unchanged by EAE-505: the listing keeps its filtered, priority-sorted
  # contents and the "Priority areas" labels EAE-501 gave it.
  Scenario: the priority areas listing is labelled Priority areas and lists every priority area
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When I switch to the "Prioritization" tab
    And the priority areas section is titled "Priority areas"
    Then I should see "section-title: OK"
    When the high-priority data table is opened
    And the data modal is titled "Priority areas (1km²)"
    Then I should see "modal-title: OK"
    When the table size is compared with "943"
    Then I should see "table-rows: OK"

  # The card is the sum of the aggregation band over the cells that have a
  # priority score — the definition the cards use, and the same one a selected
  # area's card uses. The step computes that sum in-page and the card is asserted
  # against it:
  #   Tomato All Production:  1,113 tons   (1,113.03)
  #   Tomatoes Irrigated:       391 tons   (391.14)
  #   Rainfed Tomato:           722 tons   (721.99)
  # For this use case 942 of the outline's 243,296 cells carry a priority score,
  # which is why the cards are far below the outline totals the export sums to
  # (32,446 / 439 / 32,007).
  Scenario: the Data cards equal the sum of the cells that have a priority score
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When I open "Analysis Results" and switch to the "Data" tab
    And the priority-score totals are summed over the cells that have one
    And the priority-score totals are compared with "1,113" / "391" / "722" tons
    Then I should see "scored-totals: OK"
    And I see a "Tomato All Production" card reporting a total of "1,113" tons

  # Switching the Analysis Area re-runs the whole analysis at that unit. Which
  # cells carry a priority score is a property of the layers' range/class
  # selections, not of the unit, so the cards report the same totals at every
  # level — and the map-info card for one area is the score-bearing part of that
  # area.
  Scenario: the Data cards report the same priority-score total at every analysis level
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When I open "Analysis Results" and switch to the "Data" tab
    Then I see a "Tomato All Production" card reporting a total of "1,113" tons
    And I see a "Tomatoes Irrigated Production" card reporting a total of "391" tons
    And I see a "Rainfed Tomato Production" card reporting a total of "722" tons
    When the analysis area level is set to "District"
    And I open "Analysis Results" and switch to the "Data" tab
    Then I see a "Tomato All Production" card reporting a total of "1,113" tons
    And I see a "Tomatoes Irrigated Production" card reporting a total of "391" tons
    And I see a "Rainfed Tomato Production" card reporting a total of "722" tons
    When the selected area card is compared with the analysed cells inside that area
    Then I should see "area-card: OK"

  # A user with the export open reconciles it themselves by summing only the
  # rows that carry a priority score. Those rows are exactly the cells the cards
  # average over, so the two agree to the tonne.
  Scenario: the export reproduces a card by summing the rows with a priority score
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When I open "Analysis Results" and switch to the "Data" tab
    And the priority-score totals are summed over the cells that have one
    Then I see a "Tomato All Production" card reporting a total of "1,113" tons
    When I switch to the "Prioritization" tab
    And I export the high-priority areas CSV
    And the CSV rows carrying a priority class are summed
    And the CSV priority-score sums are compared with the cards "1,113" / "391" / "722"
    Then I should see "csv-priority-sums: OK"
