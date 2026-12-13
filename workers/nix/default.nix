# The workers image: paver and departer behind eae-workers on one Machine.
# workers-image streams it, one layer per store path, for x86_64-linux, which
# is what Fly runs. A git flake leaves submodules empty: build from a context
# with them unpacked (eae-deploy stages one), or locally with
# git+file://$PWD?submodules=1.
{ pkgs, src }:

let
  inherit (pkgs) lib;

  # eae-deploy writes .revisions/<name> into the build context; a local build
  # has none.
  rev = name:
    let file = ../../.revisions/${name};
    in if builtins.pathExists file then lib.fileContents file else "unknown";

  built = import ./packages.nix { inherit pkgs src rev; };
  inherit (built) paver paver-tests departer offroad-tools;

  eae-workers = pkgs.buildGoModule {
    pname = "eae-workers";
    version = "0";
    src = ../front;
    subPackages = [ "." ];
    vendorHash = null;
    env.CGO_ENABLED = 0;
    ldflags = [ "-s" ];
  };

  departer-build = pkgs.writeShellApplication {
    name = "departer-build";
    runtimeInputs = [ offroad-tools ];
    text = builtins.readFile ../departer-build.sh;
  };

  run-paver = pkgs.writeShellApplication {
    name = "run-paver";
    runtimeInputs = [ paver pkgs.gdal pkgs.jq pkgs.coreutils ];
    text = builtins.readFile ../run-paver.sh;
  };

  run-departer = pkgs.writeShellApplication {
    name = "run-departer";
    runtimeInputs = [ departer offroad-tools ];
    text = ''
      OFFROAD_SRC=${src.offroad}
      DEPARTER_BUILD=${departer-build}/bin/departer-build
    '' + builtins.readFile ../run-departer.sh;
  };

  eae-workers-start = pkgs.writeShellApplication {
    name = "eae-workers-start";
    runtimeInputs = [ eae-workers run-paver run-departer pkgs.coreutils ];
    text = ''
      export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
    '' + builtins.readFile ../start.sh;
  };

  # The scripts offroad and departer start carry #!/bin/sh and #!/usr/bin/env.
  workers-root = pkgs.symlinkJoin {
    name = "workers-root";
    paths = [ eae-workers-start ];
    postBuild = ''
      ln -s ${pkgs.bash}/bin/bash $out/bin/sh
      ln -s ${pkgs.coreutils}/bin/env $out/bin/env
    '';
  };

  workers-image = pkgs.dockerTools.streamLayeredImage {
    name = "eae-workers";
    tag = "latest";
    contents = [ workers-root ];
    extraCommands = ''
      mkdir -p usr/bin tmp
      ln -s ${pkgs.coreutils}/bin/env usr/bin/env
      chmod 1777 tmp
    '';
    config.Entrypoint = [ "${workers-root}/bin/eae-workers-start" ];
  };
in
{
  packages = {
    inherit paver paver-tests departer offroad-tools eae-workers workers-root workers-image;
  };
}
