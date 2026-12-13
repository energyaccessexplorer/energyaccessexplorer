default: clean build

-include .env

# WebSocket Origin allowlist baked into the binary at build time (socket.go); .env overrides.
PAVER_SOCKET_ACCEPT_PATTERN ?= *.energyaccessexplorer.org

PAVER_CMD = paver \
	-pubkey ${PAVER_PUBKEY} \
	-socket ${PAVER_SOCKET} \
	-buckets ${PAVER_BUCKETS}

run:
	-@ pkill -9 paver
	./${PAVER_CMD}

build:
	go get
	go fmt

	CGO_LDFLAGS="-L/usr/local/lib -lgdal" \
	CGO_CFLAGS="-I/usr/local/include -I/usr/include/gdal" \
	go build -ldflags "-s \
		-X main.SOCKET_ACCEPT_PATTERN=${PAVER_SOCKET_ACCEPT_PATTERN} \
		-X main.COMMIT_SHA=$(shell git rev-parse --short HEAD)"

clean:
	-rm -f paver

all: clean build
