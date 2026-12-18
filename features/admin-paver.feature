# Admin re-pave produces a 3-band GeoTIFF (EAE-500 paver change).
#
# The EAE-500 fix changed the paver's crop-raster routine to emit three bands
# (near / sum / average, all Float32) instead of one. This feature proves the
# real admin flow end-to-end, one UI action per step, against a throwaway
# "test" geography and dataset:
#
#   login -> datasets list -> filter -> open editor -> Paver -> Crop Raster
#   modal -> Pave it! -> job runs -> uploaded GeoTIFF has three Float32 bands
#   with the configured nodata (-32767 for the reused
#   raster-demand-decimals-nearest category).
#
# The dataset under test ("eae500-test-tomato") lives in geography
# "EAE-500 Paver Test" (deployment: test) and reuses the Uganda outline as its
# crop reference and the Tomato All source raster as its source. Both rows
# (and the source raster bytes) are part of the versioned fixture under
# features/fixtures/, re-asserted by its seed.py before every run; the paver
# job reads its source/base rasters from the S3 URLs in the dataset rows and
# uploads its result to local Supabase Storage, the suite's one documented
# network dependency (features/fixtures/README.md).

@EAE-500 @paver @regression
Feature: Re-paving a raster yields a 3-band Float32 GeoTIFF
  As an administrator
  I want re-paving a raster dataset to emit the near/sum/average bands the
  tool's cards and CSV depend on
  So that a re-paved dataset produces consistent numbers everywhere

  Scenario: re-paving a raster dataset produces a 3-band Float32 GeoTIFF
    Given the user is logged in
    When I visit the admin datasets page
    And I filter the datasets by "eae500-test-tomato"
    And I open the "eae500-test-tomato" dataset for editing
    And I click the Paver icon
    Then the "Crop Raster" modal should be open
    When I click "Pave it!"
    Then the paver job should finish
    When I check the resulting raster for 3 Float32 bands
    Then I should see "geotiff-3band: OK"
