# Fly's remote builder only builds from a Dockerfile, so this one just runs
# the flake on Linux and copies the closure of its result into an empty image.
# Everything in the image is decided by flake.lock; the context is the
# committed tree eae-deploy stages.
FROM nixos/nix:2.36.0@sha256:746280551ddc1c72177d1a597c05eacac86dfaa18d5d649bf86411278bcd5470 AS build

COPY . /src

RUN nix --extra-experimental-features 'nix-command flakes' \
      build 'path:/src#workers-root' --out-link /result \
 && root=$(readlink /result) \
 && mkdir -p /rootfs/nix/store /rootfs/tmp /rootfs/bin /rootfs/usr/bin \
 && cp -a $(nix-store -qR /result) /rootfs/nix/store/ \
 && ln -s "$root/bin/eae-workers-start" /rootfs/start \
 && ln -s "$root/bin/sh" /rootfs/bin/sh \
 && ln -s "$root/bin/env" /rootfs/usr/bin/env \
 && chmod 1777 /rootfs/tmp

FROM scratch
COPY --from=build /rootfs /
ENTRYPOINT ["/start"]
