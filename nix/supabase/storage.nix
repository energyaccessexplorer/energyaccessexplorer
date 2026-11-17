{ pkgs, node24 ? pkgs.nodejs_24 }:

# Supabase Storage, at the tag the Supabase CLI's local stack pins
# (apps/cli-go/pkg/config/templates/Dockerfile). The native fs-xattr addon ties
# build and runtime to one node.
pkgs.buildNpmPackage {
  pname = "supabase-storage";
  version = "1.67.20";
  nodejs = node24;

  src = pkgs.fetchFromGitHub {
    owner = "supabase";
    repo = "storage";
    rev = "v1.67.20";
    hash = "sha256-wflqR5LRg5ubsm/+mDeTasfKgfuen6Nqoshr56dS8Dk=";
  };

  npmDepsHash = "sha256-6UJ7uz6NGjDAMqif9Sw1O/tEjs5IGeZSRPiliiPmFAY=";

  makeCacheWritable = true;

  # engine-strict rejects nodejs_24's bundled npm, older than the declared floor.
  postPatch = ''
    sed -i '/engine-strict/d' .npmrc
  '';

  nativeBuildInputs = [ pkgs.makeWrapper ];

  installPhase = ''
    runHook preInstall
    mkdir -p "$out"
    cp -r dist migrations node_modules "$out/"
    cp package.json "$out/package.json"

    makeWrapper ${node24}/bin/node "$out/bin/supabase-storage" \
      --run "cd $out" \
      --add-flags "$out/dist/start/server.js"
    makeWrapper ${node24}/bin/node "$out/bin/supabase-storage-migrate" \
      --run "cd $out" \
      --add-flags "$out/dist/scripts/migrate-call.js"
    runHook postInstall
  '';

  meta = {
    description = "Supabase Storage API server (file backend)";
    homepage = "https://github.com/supabase/storage";
    license = pkgs.lib.licenses.isc;
    mainProgram = "supabase-storage";
  };
}
