# Regression cover for the reopened EAE-495.
#
# The first EAE-495 fix taught wheel events over the map's overlays (scale
# bar, map-info card, "Show Analysis Results" button) to reach mapbox's
# scroll-zoom handler. The bug was reopened because the map still refused to
# zoom on an *empty* map with nothing under the cursor — so the overlay was
# never the whole story.
#
# The real cause was the "background timers" patch in views/a.tmpl: its
# window.setTimeout/setInterval replacements accepted only (fn, ms) and
# dropped any further arguments, breaking the deferred call mapbox's
# ScrollZoomHandler schedules on the first notch after 400 ms of quiet
# (setTimeout(this._onTimeout, 40, wheelEvent)). The dropped event made that
# call throw, and because _active had already been set true, the handler
# stayed wedged: one lost notch killed scroll zoom for the rest of the page's
# life.
#
# The scenario below scrolls the way the reporter does — one notch, a pause,
# another notch, with a deltaY that is not a multiple of 120 so the deferred
# path is actually taken — and then checks the overlay that started it all.
# See features/steps/scroll-zoom.steps for why each of those details matters.

@EAE-495 @regression
Feature: The scroll wheel zooms the map, however slowly it is turned
  As a user of the Energy Access Explorer tool
  I want every wheel notch to zoom the map
  So that zooming never silently stops working for the rest of the session

  Scenario: isolated notches keep zooming, over the map and over the scale bar
    Given the user is logged in
    And I open the tool at "/tool/s/"
    And I select the country "Uganda"
    And I select the use case "Strategic and Integrated Energy Planning"
    And the scroll-zoom probe is installed
    When I scroll the wheel 4 times, pausing between each
    And I scroll the wheel over the scale bar
    Then every notch zooms the map and no wheel error is raised
    And I should see "wheel-zoom: OK"
