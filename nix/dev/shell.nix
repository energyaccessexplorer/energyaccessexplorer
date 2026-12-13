# Development toolchain, environment setup and command help.
{ pkgs, keys, local, shellInputs, wrangler }:

{
  devShell = pkgs.mkShell {
    SANDBOX_ALLOW_SOCKETS = "/tmp/eae-postgres/.s.PGSQL.5432";

    # Keep the real workmux out of this PATH: sandboxed agents must use the bridge shim.
    buildInputs = with pkgs; [
      go
      bmake
      curl
      rsync
      local.postgresql
      postgrest
      nodejs
      eslint
      jq
      patch
      gnused
      diffutils
      zsh
      pkg-config
      gdal
      typescript
      zip
      supabase-cli
      flyctl
      wrangler
    ] ++ shellInputs;

    shellHook = ''
      export EAE_ZSH=${pkgs.zsh}/bin/zsh
      export EAE_POSTGRESQL=${local.postgresql}
      export EAE_DEV_JWK_PRIVATE=${keys.devJwkPrivate}
      export EAE_DEV_JWK_PUBLIC=${keys.devJwkPublic}
      export EAE_DEV_PUBKEY_PEM=${keys.devPubkeyPem}
      export EAE_SIGN_JWT=${keys.signJwt}
    '' + builtins.readFile ./shell-hook.sh;
  };
}
