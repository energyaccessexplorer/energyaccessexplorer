# Common presentation assets for the website, the tool and admin, built here and
# deployed with the tool. The tree is portable: every CSS reference is relative,
# so `assets/` behaves the same under any base path.
#
# Each consumer copies `assets/` into its own dist root (website/assets,
# tool/dist, admin/dist) or reads the store path; the website, being a separate
# repository, references the deployed tool's copy over HTTP.
{ pkgs }:

let
  inherit (pkgs) lib;

  src = ../.;

  assets = [
    "assets/images/EAE Logo_Emblem.svg"
    "assets/images/EAE Logo_Horizontal White.svg"
    "assets/images/nav-watermark.png"
    "assets/javascripts/locale-picker.js"
    "assets/javascripts/nav.js"
    "assets/lib/bootstrap-icons.css"
    "assets/lib/flash.js"
    "assets/lib/fonts/bootstrap-icons.woff"
    "assets/lib/fonts/bootstrap-icons.woff2"
    "assets/lib/fonts/lato-bold.woff2"
    "assets/lib/fonts/lato-light.woff2"
    "assets/lib/fonts/lato.woff2"
    "assets/lib/modal.js"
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
    name = "eae-web-assets";
    files = map
      (path: {
        inherit path;
        sha256 = builtins.hashFile "sha256" (src + "/${path}");
      })
      (builtins.sort builtins.lessThan packaged);
  };

  manifestJson = pkgs.writeText "eae-web-assets-manifest.json" (builtins.toJSON manifest + "\n");

  installFile = path: ''
    install -D -m 644 ${lib.escapeShellArg "${src}/${path}"} "$out"/${lib.escapeShellArg path}
  '';

  web-assets = pkgs.stdenvNoCC.mkDerivation {
    name = "eae-web-assets";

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
  packages.web-assets = web-assets;

  checks.web-assets = pkgs.stdenvNoCC.mkDerivation {
    name = "eae-web-assets-check";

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
      ${pkgs.jq}/bin/jq -r '.files[].path' ${web-assets}/manifest.json | sort > manifest-paths
      ( cd ${web-assets} && find . -type f ! -name manifest.json | sed 's|^\./||' | sort ) > tree-paths
      diff -u tree-paths manifest-paths

      ${pkgs.jq}/bin/jq -r '.files[] | "\(.sha256)  \(.path)"' ${web-assets}/manifest.json > manifest-sha256
      ( cd ${web-assets} && ${pkgs.coreutils}/bin/sha256sum -c --quiet "$OLDPWD/manifest-sha256" )

      # No source asset is left behind unpackaged.
      ( cd $srcTree && find assets -type f | sort ) > source-assets
      ${pkgs.jq}/bin/jq -r '.files[].path | select(startswith("assets/"))' ${web-assets}/manifest.json | sort > packaged-assets
      diff -u source-assets packaged-assets

      # JS parses as a module (the lib/*.js files are ES modules).
      ( cd ${web-assets} && find assets -name '*.js' | sort ) | while read -r js; do
        install -m 644 ${web-assets}/"$js" parse-check.mjs
        ${pkgs.nodejs}/bin/node --check parse-check.mjs
      done

      # Assets must resolve wherever the tree is deployed.
      if grep -nE 'url\((/|https?:)' ${web-assets}/assets/stylesheets/*.css ${web-assets}/assets/lib/*.css; then
        echo "absolute asset URL in CSS" >&2
        exit 1
      fi

      touch $out

      runHook postInstall
    '';
  };
}
