# The sign-in, sign-up and recovery pages, served at /login/. They are static:
# the deploy copies the committed tree and writes config.js beside it.
{ pkgs, common }:

{
  checks.login = pkgs.runCommand "eae-login-check" {
    nativeBuildInputs = [ pkgs.nodejs pkgs.gnugrep pkgs.coreutils ];
    login = ../.;
    inherit common;
  } ''
    cd "$login"
    refs=$TMPDIR/refs

    for js in javascripts/*.js; do
      install -m 644 "$js" "$TMPDIR/parse-check.mjs"
      node --check "$TMPDIR/parse-check.mjs"
    done

    # Every path a page or module names exists; config.js is the one the
    # deploy writes.
    grep -ohE '"/(login|common/assets)/[^"?#]*' index.html */index.html javascripts/*.js | cut -c2- | sort -u > "$refs"
    missing=0
    while IFS= read -r ref; do
      case $ref in
        /login/config.js) ;;
        /login/*) [ -e ".''${ref#/login}" ] || { echo "missing $ref"; missing=1; } ;;
        /common/*) [ -e "$common/''${ref#/common/}" ] || { echo "missing $ref"; missing=1; } ;;
      esac
    done < "$refs"
    [ "$missing" -eq 0 ]

    for page in */index.html; do
      for part in nav footer; do
        diff <(sed -n "/<$part>/,/<\/$part>/p" index.html) <(sed -n "/<$part>/,/<\/$part>/p" "$page") ||
          { echo "$page: its $part differs from index.html's"; exit 1; }
      done
    done

    touch $out
  '';
}
