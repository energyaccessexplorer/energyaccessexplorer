# Hosted Supabase project operations and the database subflake launcher.
{ pkgs }:

let
  supabase-project = pkgs.writeShellApplication {
    name = "supabase-project";
    runtimeInputs = [ pkgs.jq pkgs.curl pkgs.coreutils ];
    text = builtins.readFile ./project.sh;
  };

  # database/ has its own flake and inputs; locate it from any subdirectory.
  db = pkgs.writeShellApplication {
    name = "db";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ./db.sh;
  };
in
{
  inherit db;
  packages = { inherit supabase-project db; };
  shell = [ db supabase-project ];
}
