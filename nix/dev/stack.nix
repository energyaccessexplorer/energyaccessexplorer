# Local service launchers for the main checkout and worktrees.
{ pkgs, local }:

let
  run-dev-server = pkgs.writeShellApplication {
    name = "run-dev-server";
    runtimeInputs = [ pkgs.nodejs ];
    text = builtins.readFile ./run-dev-server.sh;
  };

  run-paver = pkgs.writeShellApplication {
    name = "run-paver";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ./run-paver.sh;
  };

  run-departer = pkgs.writeShellApplication {
    name = "run-departer";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ./run-departer.sh;
  };

  run = pkgs.writeShellApplication {
    name = "run";
    runtimeInputs = [ pkgs.coreutils pkgs.gnused ];
    text = ''
      export RUN_POSTGRES=${local.run-postgres}/bin/run-postgres
      export RUN_PAVER=${run-paver}/bin/run-paver
      export RUN_DEV_SERVER=${run-dev-server}/bin/run-dev-server
      export RUN_DEPARTER=${run-departer}/bin/run-departer
    '' + builtins.readFile ./run.sh;
  };

  stop = pkgs.writeShellApplication {
    name = "stop";
    runtimeInputs = [ local.postgresql pkgs.coreutils pkgs.gnused ];
    text = builtins.readFile ./stop.sh;
  };

  run-worktree = pkgs.writeShellApplication {
    name = "run-worktree";
    runtimeInputs = [ pkgs.coreutils pkgs.gnused pkgs.nodejs ];
    text = ''
      export RUN_PAVER=${run-paver}/bin/run-paver
    '' + builtins.readFile ./run-worktree.sh;
  };
in
{
  packages = { inherit run-paver run-worktree; };
  shell = [ run stop run-dev-server run-paver run-departer run-worktree ];
}
