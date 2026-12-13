# Rendered Auth mail templates and their hosted-project comparison CLI.
{ pkgs }:

let
  # Every locale is checked by rendering it; see mail-templates.go.
  mail-templates = pkgs.runCommand "mail-templates" { nativeBuildInputs = [ pkgs.go ]; } ''
    export HOME=$TMPDIR GOCACHE=$TMPDIR/go-cache GOTOOLCHAIN=local
    go run ${./mail-templates.go} ${./mail-templates} $out
  '';

  # Compare or push templates with mail-templates diff|push <ref>.
  mail-templates-cli = pkgs.writeShellApplication {
    name = "mail-templates";
    runtimeInputs = [ pkgs.curl pkgs.jq pkgs.diffutils pkgs.coreutils ];
    text = "MAIL_TEMPLATES=${mail-templates}\n" + builtins.readFile ./mail-templates.sh;
  };
in
{
  packages = { inherit mail-templates mail-templates-cli; };
  shell = [ mail-templates-cli ];
}
