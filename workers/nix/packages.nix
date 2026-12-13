# paver and departer, and the command set departer's script runs the offroad
# makefile with.
{ pkgs, src, rev }:

let
  # Paver links GDAL through cgo (github.com/energyaccessexplorer/gdal
  # pkg-configs it) and its tests shell out to the GDAL CLIs.
  # staging-orchestrator/ is a second main package, built on its own.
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

  departer = pkgs.buildGoModule {
    pname = "departer";
    version = rev "departer";
    src = src.departer;
    subPackages = [ "." ];
    vendorHash = "sha256-G4zedzb36iwF8nYOcUm7EYucXuZCYN+kkJIq1ftkGfk=";

    env.CGO_ENABLED = 0;
    ldflags = [
      "-s"
      "-X main.COMMIT_SHA=${rev "departer"}"
    ];
  };

  # bmake drives the build, go builds runme and the tool/website helpers, tsc
  # transpiles the tool, and the rest download and unpack what those builds
  # read.
  offroad-tools = pkgs.buildEnv {
    name = "offroad-tools";
    paths = with pkgs; [
      bmake
      go
      nodejs
      typescript
      git
      patch
      zip
      rsync
      curl
      cacert
      jq
      xxd
      bash
      coreutils
      gnused
      gnugrep
      which
    ];
    pathsToLink = [
      "/bin"
      "/etc"
    ];
  };
in
{
  inherit paver paver-tests departer offroad-tools;
}
