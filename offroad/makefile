# A local runme binary for the machine running make. The offline kit (all
# export platforms, website and tool) is built by deploy/offroad.sh.

os ?= linux
BINARY = runme

.if ${os} == "windows"
BINARY = runme.exe
.endif

gobuild:
	rm -f ${BINARY}*
	GOOS=${os} go build -o ${BINARY}

clean:
	-rm -f runme*

.PHONY: gobuild clean
