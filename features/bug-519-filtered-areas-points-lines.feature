# EAE-519 — Points and line layers are still appearing after filtered areas are
# applied to another data layer.
#
# Reproduced from the ticket's own evidence (jira-attachments/EAE-519/
# image-20261007-192622.png): Uganda, with Distribution Lines and Education
# facilities active alongside Global Horizontal Irradiation (narrowed to
# 2000-2800 kWh/m²) and Population Count, and "Only show areas that meet all
# data layer criteria" ticked. The raster layers are clipped to the filtered
# areas, but the magenta lines and the green/cyan point clusters still cover
# the whole country.
#
# The mask itself is computed and applied correctly (apply_criteria_mask() runs
# and every maskable dataset ends up _masked); the point and line layers escape
# it in two different ways — see features/steps/eae-519.steps for the details:
#   - lines: rasters.js intersect() is any-pixel-wins, so one line pixel inside
#     the filtered areas draws the whole feature, across the filtered-out cells;
#   - points: the cluster layer carries no __visible filter, so clusters of
#     filtered-out points keep rendering.
#
# The Expected branch is checked first: while the bug is present it fails (no
# "OK" banner), and the Actual branch then holds (the "MISMATCH" banner).

@EAE-519 @bug @regression
Feature: Filtered areas clip the point and line layers too

  Scenario: point and line layers respect the filtered areas
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I keep only the "Global Horizontal Irradiation" and "Population Count" data layers
    And I add the "Distribution Lines" data layer
    And I add the "Education facilities" data layer
    And the vector data layers have parsed
    And the "Global Horizontal Irradiation" data layer is restricted to "2000" to "2800"
    And the QA helpers are installed
    When the filtered areas are applied to every data layer
    And the point and line layers are compared with the filtered areas
    Actual:
      Then I should see "filtered-vector-layers: MISMATCH"
    Expected:
      Then I should see "filtered-vector-layers: OK"
