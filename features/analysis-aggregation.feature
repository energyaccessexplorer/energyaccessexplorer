# Regression cover for the EAE-500 fix, written at the same level as the
# original reproduction: the analysis is built from scratch (open the tool,
# pick the country and use case, add the tomato layers), then asserted with
# explicit quoted values.
#
# The harness has no Background support (lines before the first Scenario are
# dropped), so every scenario spells its setup out step by step and is fully
# self-contained — the harness resets browser state between scenarios.
#
# Contract under test (EAE-500 + EAE-501):
#   - the Data-tab cards total every valid pixel of the WHOLE GEOGRAPHY at
#     every analysis level (the sum of all valid points — independent of the
#     analysis level), reading the area-weighted sum/average band;
#   - the areas CSV covers that same whole-geography row set, so summing an
#     exported column equals the card total by construction (EAE-501). The
#     ON-SCREEN priority list and the PowerPoint report keep the priority
#     subset — only the download widened;
#   - the feature is named "Priority areas" on every surface that shows it: the
#     Prioritization tab's listing heading, the "View or Download data" modal
#     and the Export modal's CSV card (EAE-501);
#   - the summary (Prioritization tab) reports the analysis window's extent.
#
# The "CSV" steps drive the real export — the modal's "Download all (.csv)"
# button — and capture the file it generates, so the row set, the column
# values and the rounding are whatever the export code actually produces,
# rather than a re-derivation in the test. The sandbox blocks literal
# downloads, so the content is read from the export's blob sink.

@EAE-500 @EAE-501 @regression
Feature: Data-tab cards report the whole-geography total; the export covers the same areas
  As a user of the Energy Access Explorer tool
  I want the Data cards to total every valid pixel in the area at every
    analysis level, and the download to cover the same areas
  So that each number is internally consistent and summing an exported
    column reproduces the card total

  Scenario: the Data-tab cards total the whole geography and the CSV matches them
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
    And the CSV row count is compared with the valid outline cell count
    Then I should see "csv-rows: OK"
    When I sum each of the three tomato columns across every row of the CSV
    And the CSV sums are compared with the card totals "32,446" / "439" / "32,007"
    Then I should see "csv-sums: OK"

  # The share cards are scoped to the whole geography — the same universe the
  # Data-tab cards aggregate over — so the Area share reports the geography's
  # 243,296 km², not the analysis window's extent. Cells outside the analysis
  # carry no index value (the analysis raster is -1 there), so they get a sixth
  # "Outside the analysis" bucket; without it the card's rows would not sum to
  # its headline. The rows are checked against the headline separately, which is
  # the property that bucket exists to preserve.
  Scenario: the share cards cover the whole geography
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

  # The rename covers every surface that names this feature: the listing's
  # section heading on the Prioritization tab, and the modal opened by "View or
  # Download data". The listing keeps its filtered, priority-sorted content
  # (943 rows) — only the label changed — so both are asserted here.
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

  # The whole-geography card must equal the sum of every valid pixel over the
  # outline — the same per-pixel definition a selected area's card uses, and
  # independent of the analysis level (scenario 5 re-checks it at District
  # level). The geography-totals step computes that sum in-page and the card is
  # asserted against the same values:
  #   Tomato All Production:  32,446 tons   (32,446.42)
  #   Tomatoes Irrigated:        439 tons   (439.34)
  #   Rainfed Tomato:         32,007 tons   (32,007.17)
  # The all-areas CSV export sums that same mask (scenario 1), so its tomato
  # columns reproduce these totals exactly.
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
