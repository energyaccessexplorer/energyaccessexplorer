# The workers image: paver and departer behind eae-workers (workers/front) on
# one Fly Machine, built by Fly's remote builders from the committed tree.
# deploy/deploy.sh builds and pushes it; deploy/README.md has the details.
#
# The apk packages are unpinned (hadolint DL3018): the Alpine release below and
# its own APKINDEX are the version, and a security rebuild is not a build break.

ARG ALPINE=alpine:3.23
ARG GOLANG=golang:1.25.14-alpine3.23

# paver reaches GDAL through cgo, which go-gdal drives with pkg-config.
FROM ${GOLANG} AS paver-build

# hadolint ignore=DL3018
RUN apk add --no-cache build-base gdal-dev pkgconf

WORKDIR /src
COPY paver/go.mod paver/go.sum ./
RUN go mod download
COPY paver/ ./

ARG PAVER_COMMIT_SHA=unknown
# -origins names the allowed origins at run time, so what is baked in is *.
RUN CGO_ENABLED=1 go build -trimpath -ldflags "-s \
      -X main.COMMIT_SHA=${PAVER_COMMIT_SHA} \
      -X main.SOCKET_ACCEPT_PATTERN=*" \
    -o /out/paver .

FROM ${GOLANG} AS departer-build

WORKDIR /src
COPY departer/go.mod departer/go.sum ./
RUN go mod download
COPY departer/ ./

ARG DEPARTER_COMMIT_SHA=unknown
RUN CGO_ENABLED=0 go build -trimpath \
    -ldflags "-s -X main.COMMIT_SHA=${DEPARTER_COMMIT_SHA}" -o /out/departer .

FROM ${GOLANG} AS front-build

WORKDIR /src
COPY workers/front/ ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags -s -o /out/eae-workers .

# Only where the GDAL command line tools come from: gdal-tools depends on
# py3-gdal (python and numpy) for its python entry points, which nothing here
# runs. The binaries paver execs link libgdal and system libraries alone;
# gdalinfo is paver's tests' alone and stays out.
FROM ${ALPINE} AS gdal-tools

# hadolint ignore=DL3018
RUN apk add --no-cache gdal-tools
RUN set -eu; for tool in gdal_translate gdalbuildvrt ogr2ogr gdaltransform; do \
      ldd "/usr/bin/${tool}" > "/tmp/${tool}.ldd"; \
      if grep -Eq 'not found|python' "/tmp/${tool}.ldd"; then \
        echo "${tool} links what it must not" >&2; \
        exit 1; \
      fi; \
    done; \
    rm -f /tmp/*.ldd

FROM ${ALPINE}

# gdal itself carries the formats paver always needs (GTiff, VRT, GeoJSON,
# ESRI Shapefile, GPKG, CSV, KML); these driver plugins are dlopened.
# hadolint ignore=DL3018
RUN apk add --no-cache \
    gdal \
    gdal-driver-png \
    gdal-driver-jpeg \
    gdal-driver-netcdf \
    gdal-driver-hdf5 \
    bash \
    ca-certificates \
    jq

COPY --from=paver-build /out/paver /usr/local/bin/paver
COPY --from=departer-build /out/departer /usr/local/bin/departer
COPY --from=front-build /out/eae-workers /usr/local/bin/eae-workers
COPY --from=gdal-tools \
    /usr/bin/gdal_translate \
    /usr/bin/gdalbuildvrt \
    /usr/bin/ogr2ogr \
    /usr/bin/gdaltransform \
    /usr/bin/

COPY workers/start.sh /usr/local/bin/eae-workers-start
COPY workers/run-paver.sh /usr/local/bin/run-paver
COPY workers/run-departer.sh /usr/local/bin/run-departer
COPY workers/departer-build.sh /usr/local/bin/departer-build

RUN set -eu; chmod 0755 /usr/local/bin/*; mkdir -p /tmp; chmod 1777 /tmp

# Everything below belongs to departer: the toolchain its build script drives
# offroad's makefile with, and offroad's own source. Both go when departer does.
ENV OFFROAD_SRC=/usr/local/share/eae/offroad
ENV DEPARTER_BUILD=/usr/local/bin/departer-build

# hadolint ignore=DL3018
RUN set -eu; apk add --no-cache \
      bmake \
      coreutils \
      curl \
      git \
      go \
      grep \
      nodejs \
      npm \
      patch \
      rsync \
      sed \
      which \
      xxd \
      zip \
    && npm install --global --quiet typescript@5.9.3 \
    && npm cache clean --force

COPY offroad/ /usr/local/share/eae/offroad/

# What the Machine needs from this image: the commands the scripts start, the
# CLIs paver shells out to, and the formats it reads and writes.
RUN set -eu; \
    for command in env eae-workers paver departer run-paver run-departer departer-build; do \
      command -v "$command" >/dev/null; \
    done; \
    gdal_translate --version; \
    ogr2ogr --formats > /tmp/formats; \
    for format in GeoJSON 'ESRI Shapefile' GPKG CSV KML; do \
      grep -iFe "$format" /tmp/formats; \
    done; \
    gdal_translate --formats > /tmp/formats; \
    for format in GTiff COG VRT PNG JPEG netCDF HDF5; do \
      grep -iFe "$format" /tmp/formats; \
    done; \
    rm -f /tmp/formats

RUN set -eu; addgroup -g 1000 eae; adduser -u 1000 -G eae -H -D eae

USER 1000:1000
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/eae-workers-start"]
