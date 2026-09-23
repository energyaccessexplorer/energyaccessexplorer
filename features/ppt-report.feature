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
