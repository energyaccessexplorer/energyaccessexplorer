# Presentation assets shared by the website, the tool and admin, deployed as
# their own Worker at /common/. The tree is portable: every CSS reference is
# relative, so `assets/` behaves the same under any base path.
{ pkgs }:

let
  inherit (pkgs) lib;

  src = ../.;

  assets = [
    "assets/images/EAE Logo_Compact White.svg"
    "assets/images/EAE Logo_Emblem.svg"
    "assets/images/EAE Logo_Horizontal White.svg"
    "assets/images/nav-watermark.png"
    "assets/javascripts/locale-picker.js"
    "assets/javascripts/nav.js"
    "assets/javascripts/version-watch.js"
    "assets/lib/bootstrap-icons.css"
    "assets/lib/flash.js"
    "assets/lib/fonts/bootstrap-icons.woff"
    "assets/lib/fonts/bootstrap-icons.woff2"
    "assets/lib/fonts/lato-bold.woff2"
    "assets/lib/fonts/lato-light.woff2"
    "assets/lib/fonts/lato.woff2"
    "assets/lib/modal.js"
    "assets/lib/selectlist.js"
    "assets/stylesheets/env.css"
    "assets/stylesheets/nav.css"
    "assets/stylesheets/style.css"
    "assets/stylesheets/thumbnails.css"
  ];

  provenance = [
    "UPSTREAMS.tsv"
    "licenses/bootstrap-icons-MIT.txt"
    "licenses/lato-OFL.txt"
  ];

  packaged = assets ++ provenance;

  manifest = {
    name = "eae-common";
    files = map
      (path: {
        inherit path;
        sha256 = builtins.hashFile "sha256" (src + "/${path}");
      })
      (builtins.sort builtins.lessThan packaged);
  };

  manifestJson = pkgs.writeText "eae-common-manifest.json" (builtins.toJSON manifest + "\n");

  installFile = path: ''
    install -D -m 644 ${lib.escapeShellArg "${src}/${path}"} "$out"/${lib.escapeShellArg path}
  '';

  common = pkgs.stdenvNoCC.mkDerivation {
    name = "eae-common";

    dontUnpack = true;
    dontConfigure = true;
    dontBuild = true;
    dontFixup = true;

    installPhase = ''
      runHook preInstall

      ${lib.concatMapStrings installFile packaged}
      ${pkgs.jq}/bin/jq . ${manifestJson} > $out/manifest.json

      runHook postInstall
    '';
  };
in
{
  packages.common = common;

  checks.common-worker = pkgs.runCommand "eae-common-worker-check" {
    nativeBuildInputs = [ pkgs.nodejs ];
  } ''
    cp ${src}/worker.js worker.js
    cp ${src}/worker.js worker.mjs
    node --check worker.mjs
    cp ${src}/worker.test.mjs worker.test.mjs
    node --test worker.test.mjs
    touch $out
  '';

  checks.common = pkgs.stdenvNoCC.mkDerivation {
    name = "eae-common-check";

    dontUnpack = true;
    dontConfigure = true;
    dontBuild = true;
    dontFixup = true;

    srcTree = src;

    nativeBuildInputs = [
      pkgs.coreutils
      pkgs.diffutils
      pkgs.gnugrep
      pkgs.jq
      pkgs.nodejs
    ];

    installPhase = ''
      runHook preInstall

      # The manifest describes the packaged tree exactly: every file but itself,
      # no extras, and every sha256 still matches.
      ${pkgs.jq}/bin/jq -r '.files[].path' ${common}/manifest.json | sort > manifest-paths
      ( cd ${common} && find . -type f ! -name manifest.json | sed 's|^\./||' | sort ) > tree-paths
      diff -u tree-paths manifest-paths

      ${pkgs.jq}/bin/jq -r '.files[] | "\(.sha256)  \(.path)"' ${common}/manifest.json > manifest-sha256
      ( cd ${common} && ${pkgs.coreutils}/bin/sha256sum -c --quiet "$OLDPWD/manifest-sha256" )

      # No source asset is left behind unpackaged.
      ( cd $srcTree && find assets -type f | sort ) > source-assets
      ${pkgs.jq}/bin/jq -r '.files[].path | select(startswith("assets/"))' ${common}/manifest.json | sort > packaged-assets
      diff -u source-assets packaged-assets

      # JS parses as a module (the lib/*.js files are ES modules).
      ( cd ${common} && find assets -name '*.js' | sort ) | while read -r js; do
        install -m 644 ${common}/"$js" parse-check.mjs
        ${pkgs.nodejs}/bin/node --check parse-check.mjs
      done

      # Assets must resolve wherever the tree is deployed.
      if grep -nE 'url\((/|https?:)' ${common}/assets/stylesheets/*.css ${common}/assets/lib/*.css; then
        echo "absolute asset URL in CSS" >&2
        exit 1
      fi

      touch $out

      runHook postInstall
    '';
  };
}
