# paver and departer for local development and checks. The image that runs
# them is workers/Dockerfile, built by Fly's builders.
{ pkgs, src }:

let
  inherit (pkgs) lib;

  # eae-deploy writes .revisions/<name> into the build context; a local build
  # has none.
  rev = name:
    let file = ../../.revisions/${name};
    in if builtins.pathExists file then lib.fileContents file else "unknown";

  built = import ./packages.nix { inherit pkgs src rev; };
in
{
  packages = built;
}
