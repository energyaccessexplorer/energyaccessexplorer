default: clean build

-include ".env"

COMMIT_SHA != git rev-parse --short HEAD

build:
	go get
	go fmt
	go build -ldflags "-s -X main.COMMIT_SHA=${COMMIT_SHA}"

clean:
	-rm -f departer
