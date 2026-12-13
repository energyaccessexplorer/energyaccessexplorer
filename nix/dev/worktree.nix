# Workmux hooks for preparing and cleaning up repository worktrees.
{ pkgs }:

let
  worktree-setup = pkgs.writeShellApplication {
    name = "worktree-setup";
    runtimeInputs = [ pkgs.coreutils pkgs.git pkgs.gnused ];
    text = builtins.readFile ./worktree-setup.sh;
  };

  worktree-teardown = pkgs.writeShellApplication {
    name = "worktree-teardown";
    runtimeInputs = [ pkgs.coreutils pkgs.git pkgs.gnugrep ];
    # TICKET deliberately expands locally inside the remote commands.
    excludeShellChecks = [ "SC2029" ];
    text = builtins.readFile ./worktree-teardown.sh;
  };
in
{
  packages = { inherit worktree-setup worktree-teardown; };
  shell = [ worktree-setup worktree-teardown ];
}
