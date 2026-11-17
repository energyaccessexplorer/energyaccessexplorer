# Headless LibreOffice for aarch64-darwin from the official dmg.
# nixpkgs' libreoffice is Linux-only; libreoffice-bin crashes sandboxed
# (open(1) wrapper + undmg drops symlinks). This pins 26.8.0, repairs links,
# and stubs the macOS spellchecker (its ctor calls NSApplicationLoad, which
# aborts without a WindowServer session).
#
# Build: nix build --impure --expr '(import (builtins.getFlake "nixpkgs") {}).callPackage ./. {}'
{ stdenvNoCC, lib, fetchurl, _7zz }:

stdenvNoCC.mkDerivation rec {
  pname = "libreoffice-headless";
  version = "26.8.0";
  build = "3";

  # stable/ only holds current releases; the archive keeps every build.
  src = fetchurl {
    url = "https://downloadarchive.documentfoundation.org/libreoffice/old/${version}.${build}/mac/aarch64/LibreOffice_${version}.${build}_MacOS_aarch64.dmg";
    sha256 = "sha256-iFjYBY2k+GL0dVlIaBTmXvwnKU2mfF5LtWsAax7ln4k=";
  };

  nativeBuildInputs = [ _7zz ];

  # 7zz exits 2 over the symlinks it refuses to extract (recreated below)
  unpackPhase = ''
    7zz x $src || test $? = 2
  '';

  sourceRoot = "LibreOffice/LibreOffice.app";

  postPatch = ''
    # symlinks 7z refuses to extract from the HFS image
    ln -sf ../Resources/senddoc              Contents/MacOS/senddoc
    ln -sf ../Resources/unoinfo              Contents/MacOS/unoinfo
    ln -sf ../Frameworks                     Contents/MacOS/urelibs
    ln -sf ../../Resources/firebird/fbintl.conf Contents/Frameworks/intl/fbintl.conf
    P=Contents/Frameworks/LibreOfficePython.framework/Versions/3.13
    ln -sf ../Resources/idle3.13             $P/bin/idle3.13
    ln -sf ../Resources/pydoc3.13            $P/bin/pydoc3.13
    ln -sf ../Resources/python3.13-config    $P/bin/python3.13-config
    ln -sf ../LibreOfficePython              $P/lib/libpython3.13.dylib
    ln -sf ../../../LibreOfficePython        $P/lib/python3.13/config-3.13-darwin/libpython3.13.a
    ln -sf ../../../LibreOfficePython        $P/lib/python3.13/config-3.13-darwin/libpython3.13.dylib

    # stub spellchecker ctor (same length, rdb stays valid)
    substituteInPlace Contents/Resources/services/services.rdb \
      --replace-fail \
        "lingucomponent_MacSpellChecker_get_implementation" \
        "lingucomponent_ZacSpellChecker_get_implementation"
  '';

  installPhase = ''
    mkdir -p $out/Applications
    cp -R . $out/Applications/LibreOffice.app

    mkdir -p $out/bin
    cat > $out/bin/soffice << EOF
    #!${stdenvNoCC.shell}
    exec $out/Applications/LibreOffice.app/Contents/MacOS/soffice "\$@"
    EOF
    chmod +x $out/bin/soffice
  '';

  meta = {
    description = "LibreOffice (official macOS binary) patched for headless conversion";
    license = lib.licenses.lgpl3;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    platforms = [ "aarch64-darwin" ];
  };
}
