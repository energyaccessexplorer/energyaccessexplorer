{
  description = "Development environment for the EAE monorepo";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { nixpkgs, flake-utils, ... }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};

        keys = import ./nix/dev/keys.nix { inherit pkgs; };
        project = import ./nix/supabase/project.nix { inherit pkgs; };
        mail = import ./nix/supabase/mail-templates.nix { inherit pkgs; };
        local = import ./nix/supabase/local.nix {
          inherit pkgs project mail;
          keys = keys.keys;
        };
        stack = import ./nix/dev/stack.nix { inherit pkgs local; };
        worktree = import ./nix/dev/worktree.nix { inherit pkgs; };
        docs = import ./nix/docs/default.nix { inherit pkgs; };

        common = import ./common/nix/default.nix { inherit pkgs; };
        login = import ./login/nix/default.nix {
          inherit pkgs;
          common = common.packages.common;
        };
        workers = import ./workers/nix/default.nix {
          inherit pkgs;
          src = { paver = ./paver; departer = ./departer; offroad = ./offroad; };
        };
        deploy = import ./deploy/nix/default.nix {
          inherit pkgs;
          inherit (mail.packages) mail-templates mail-templates-cli;
          inherit (project.packages) supabase-project;
          common = common.packages.common;
        };
        migration = import ./nix/migration/default.nix {
          inherit pkgs local;
          inherit (project.packages) supabase-project;
          inherit (deploy.packages) eae-deploy;
        };

        modules = [ stack worktree local migration mail project docs ];
        merge = name: pkgs.lib.foldl'
          (result: module: result // (module.${name} or { })) { } modules;
        devShell = import ./nix/dev/shell.nix {
          inherit pkgs local;
          keys = keys.keys;
          inherit (deploy.packages) wrangler;
          shellInputs = builtins.concatMap (module: module.shell or [ ]) modules;
        };
      in
      {
        packages = merge "packages" // common.packages // deploy.packages
          // workers.packages // { deploy = deploy.packages.eae-deploy; };

        checks = common.checks // login.checks // deploy.checks // {
          paver = workers.packages.paver-tests;
        };

        apps.mail-templates = {
          type = "app";
          program = "${mail.packages.mail-templates-cli}/bin/mail-templates";
        };

        devShells.default = devShell.devShell;
      });
}
