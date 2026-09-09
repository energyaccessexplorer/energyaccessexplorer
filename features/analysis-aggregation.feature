# Regression cover for the EAE-500 fix, written at the same level as the
# original reproduction: the analysis is built from scratch (open the tool,
# pick the country and use case, add the tomato layers), then asserted with
# explicit quoted values.
#
# The harness has no Background support (lines before the first Scenario are
# dropped), so every scenario spells its setup out step by step and is fully
# self-contained — the harness resets browser state between scenarios.
#
# Contract under test (EAE-500):
#   - the Data-tab cards total every valid pixel of the WHOLE GEOGRAPHY at
#     every analysis level (the sum of all valid points — independent of the
#     analysis level), reading the area-weighted sum/average band;
#   - the high-priority-areas CSV lists only the positive-priority cells (the
#     analysis window), so its sums are a subset of the cards by design;
#   - the summary (Prioritization tab) reports the analysis window's extent.
#
# The "CSV" steps drive the real export — the modal's "Download all (.csv)"
# button — and capture the file it generates, so the row set, the column
# values and the rounding are whatever the export code actually produces,
# rather than a re-derivation in the test. The sandbox blocks literal
# downloads, so the content is read from the export's blob sink.

@EAE-500 @regression
Feature: Data-tab cards report the whole-geography total; the export reports the high-priority subset
  As a user of the Energy Access Explorer tool
  I want the Data cards to total every valid pixel in the area at every
    analysis level, and the export to list the high-priority subset
  So that each number is internally consistent and their difference is a
    documented scope difference rather than a discrepancy

  Scenario: the Data-tab cards total the whole geography while the CSV lists the high-priority subset
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When I open "Analysis Results" and switch to the "Data" tab
    Then I see a "Tomato All Production" card reporting a total of "32,446" tons
    And I see a "Tomatoes Irrigated Production" card reporting a total of "439" tons
    And I see a "Rainfed Tomato Production" card reporting a total of "32,007" tons
    When I switch to the "Prioritization" tab
    And I export the high-priority areas CSV
    And the CSV row count is compared with "943"
    Then I should see "csv-rows: OK"
    When I sum each of the three tomato columns across every row of the CSV
    And the CSV sums are compared with "1,117.83" / "390.95" / "726.30"
    Then I should see "csv-sums: OK"

  # The summary extent is the analysis window — the EAI (priority) index's
  # valid extent after all masks (loaded geography, filters, input-data
  # coverage) — not the geography area. On the Uganda training geography the
  # window is 1,033 km² while the outline is 243,296 km²; the window is
  # maskable (see EAE-496). The Data cards, by contrast, are area-scoped.
  Scenario: the summary reports the full analysis extent
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When I switch to the "Prioritization" tab
    And the summary extent is compared with "1,033"
    Then I should see "summary-extent: OK"

  Scenario: the high-priority areas table lists every priority area
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When I switch to the "Prioritization" tab
    And the high-priority data table is opened
    And the table size is compared with "943"
    Then I should see "table-rows: OK"

  # The whole-geography card must equal the sum of every valid pixel over the
  # outline — the same per-pixel definition a selected area's card uses, and
  # independent of the analysis level. The geography-totals step computes that
  # sum in-page and the card is asserted against the same values:
  #   Tomato All Production:  32,446 tons   (32,446.42)
  #   Tomatoes Irrigated:        439 tons   (439.34)
  #   Rainfed Tomato:         32,007 tons   (32,007.17)
  # The high-priority-areas rows at Region level sum to 32,446 / 439 / 32,006 —
  # the split-hair difference from 32,007 on rainfed is only per-region rounding
  # (7,403 + 10,124 + 8,401 + 6,078 = 32,006 vs the unrounded 32,007.17),
  # proving the level-independent total is the right contract.
  Scenario: the whole-geography Data card equals the sum of every valid pixel
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When I open "Analysis Results" and switch to the "Data" tab
    And the geography totals are summed over every valid pixel
    And the geography totals are compared with "32,446" / "439" / "32,007" tons
    Then I should see "geography-totals: OK"
    And I see a "Tomato All Production" card reporting a total of "32,446" tons

  # The whole-geography card total must not depend on the Analysis Area unit:
  # it is the sum of every valid pixel over the geography outline at every
  # level, not a property of the 1 km² prioritized raster. Uganda's divisions
  # are Region, Subregion, District, County, Subcounty and Parish; switching to
  # District re-runs the whole analysis at that unit, and the cards must still
  # report the same totals.
  Scenario: the Data cards report the same whole-geography total at every analysis level
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    When I open "Analysis Results" and switch to the "Data" tab
    Then I see a "Tomato All Production" card reporting a total of "32,446" tons
    And I see a "Tomatoes Irrigated Production" card reporting a total of "439" tons
    And I see a "Rainfed Tomato Production" card reporting a total of "32,007" tons
    When the analysis area level is set to "District"
    And I open "Analysis Results" and switch to the "Data" tab
    Then I see a "Tomato All Production" card reporting a total of "32,446" tons
    And I see a "Tomatoes Irrigated Production" card reporting a total of "439" tons
    And I see a "Rainfed Tomato Production" card reporting a total of "32,007" tons
