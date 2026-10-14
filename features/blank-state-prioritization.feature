# Regression cover for EAE-504.
#
# The Prioritization tab shows "Add data to prioritize analysis" instead of the
# Area share / Population share cards while no data layer is added — the same
# empty state the Data tab has always had. EAE-500 moved the summary's mask to
# the whole geography and EAE-502 then gated the panel on the summary's own
# totals, which are non-zero for any geography; the blank state stopped
# appearing and an empty analysis rendered cards instead ("areas spanning
# 243,296 km², of which 0 km² has high energy access potential", every row in
# the "Outside the analysis" bucket).
#
# The gate is the analysis raster again — the signal it was before the share
# cards were widened, and the one thing on the tab EAE-502 did not touch.
# analysis.js leaves the raster at -1 wherever no layer feeds an index and
# returns an all -1 raster, deliberately, for an analysis with nothing behind
# it (a filters-only analysis), so "the analysis is empty" is exactly "no cell
# has a prioritization value".
#
# Scenario 1 reproduces the ticket from the UI: every layer is removed through
# the left panel's own "Remove all layers" control, then the tab is asserted.
# Scenario 2 is the other side of the gate — with a layer added the cards must
# come back — so the fix cannot be satisfied by simply hiding the tab.
#
# The harness has no Background support, so each scenario spells its setup out;
# browser state is reset between scenarios.

@EAE-504 @regression
Feature: The Prioritization tab is blank while no data layer is added
  As a user of the Energy Access Explorer tool
  I want the Prioritization tab to invite me to add data instead of showing an
    analysis that was never run
  So that the tab's numbers always describe a prioritization I actually have

  Scenario: the Prioritization tab shows its blank state with no data layer added
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I remove every data layer
    And the analysis results panel is shown
    And the Prioritization tab is selected
    When the prioritization tab shows its blank state
    Then I should see "prioritization-blank: OK"

  Scenario: the share cards return as soon as a data layer is added
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    When I switch to the "Prioritization" tab
    And the prioritization tab shows the share cards
    Then I should see "prioritization-cards: OK"
