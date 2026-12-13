# Headless LibreOffice for document-conversion tools.
{ pkgs }:

let
  # libreoffice-bin's stock macOS app aborts without a WindowServer session;
  # tools/libreoffice-headless patches its NSApplicationLoad spellchecker path.
  soffice = pkgs.writeShellScriptBin "soffice" (
    if pkgs.stdenv.isDarwin
    then ''exec ${pkgs.callPackage ../../tools/libreoffice-headless { }}/bin/soffice "$@"''
    else ''exec ${pkgs.libreoffice}/bin/soffice "$@"''
  );
in
{
  shell = [ soffice ];
}
