Feature: PowerPoint summary presentation

  # EAE-468: the presentation's share slides carry the same legend as the cards
  # they mirror — the five index buckets plus the out-of-analysis residual, in
  # the cards' order and with the cards' colours — so the two surfaces can be
  # read side by side. The export is driven for real and the downloaded file is
  # unzipped in the page; nothing is re-derived from the same numbers the
  # presentation was built from.
  @EAE-468 @EAE-502 @regression
  Scenario: the presentation's share legend matches the share cards
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    And the QA helpers are installed
    And the PowerPoint download is intercepted
    When I switch to the "Prioritization" tab
    And the share cards have rendered
    And the presentation's share cards are read
    And the summary presentation is generated
    And the presentation is unzipped
    And the presentation's share legend is extracted
    Then the presentation's share legend labels match the share cards
    And the presentation's share legend colours match the share cards

  # The deck's own Data cards (report.js selected_data) count the same
  # analysed-area bucket as the on-screen Data cards (has_priority_score,
  # restricted to the Outline pseudo-division), not every cell the analysis
  # scored: the index rescale's bottom band (≈ -1.6e-8), exact zeros and the
  # outline-boundary cell stay out. So the quoted figures are the ones
  # analysis-aggregation.feature pins for the on-screen cards
  # (1,113 / 722 / 391), read out of the downloaded deck's own slide XML;
  # counting every scored cell would read 1,163 / 747 / 417.
  @EAE-521 @regression
  Scenario: the deck's data cards report the on-screen cards' analysed-area totals
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And I add the "Tomato All Production" data layer
    And I add the "Rainfed Tomato Production" data layer
    And I add the "Tomatoes Irrigated Production" data layer
    And I remove the default data layers
    And the PowerPoint download is intercepted
    When I switch to the "Prioritization" tab
    And the summary presentation is generated
    And the presentation is unzipped
    And the presentation's data cards are compared with "Tomato All Production 1,113 | Rainfed Tomato Production 722 | Tomatoes Irrigated Production 391"
    Then I should see "ppt-data-cards: OK"
