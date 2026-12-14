# paver, the only service the workers image runs.
{ pkgs, src, rev }:

let
  # Paver links GDAL through cgo (github.com/energyaccessexplorer/gdal
  # pkg-configs it) and its tests shell out to the GDAL CLIs.
  paver = pkgs.buildGoModule {
    pname = "paver";
    version = rev "paver";
    src = src.paver;
    subPackages = [ "." ];
    vendorHash = "sha256-GlX4bqePiv9pJ4f7xKHXaaDpmXpC+EAmbzEUySdGTR4=";

    # The suite loads whole rasters through GDAL; it belongs on a machine with
    # memory to spare (paver-tests), not in the image build.
    doCheck = false;

    nativeBuildInputs = [ pkgs.pkg-config ];
    nativeCheckInputs = [ pkgs.gdal ];
    buildInputs = [ pkgs.gdal ];

    ldflags = [
      "-s"
      "-X main.COMMIT_SHA=${rev "paver"}"
      # Deployments name their origins with -origins.
      "-X main.SOCKET_ACCEPT_PATTERN=*"
    ];
  };

  paver-tests = paver.overrideAttrs (_: {
    doCheck = true;
  });

in
{
  inherit paver paver-tests;
}
