.include ".env"

os ?= linux
# The countries fetch.sh bundles; environments with their own countries
# (supabase/seeds/) point WORLD at their project's REST API, WORLD_KEY at its
# publishable key.
WORLD ?= https://world.energyaccessexplorer.org
WORLD_KEY ?=
# The project the export is fetched from; a Supabase project's REST API also
# wants its publishable key as API_KEY.
API ?= https://api.energyaccessexplorer.org
API_KEY ?=
STORAGE_URL ?= https://wri-public-data.s3.amazonaws.com/EnergyAccess/

BINARY = runme

.if ${os} == "windows"
BINARY = runme.exe
.endif

gobuild:
	rm -f ${BINARY}*
	GOOS=${os} go build -o ${BINARY}

website:
	mkdir -p build

	test -d website || \
		git clone --quiet "https://github.com/energyaccessexplorer/website"

	sed -r -i.orig \
		'/\/(get-involved|subscribe|login)/d' \
		website/routes.tsv

	sed -r -i.orig \
		'/\/(get-involved)/,+4d' \
		website/templates/nav.mustache

	(cd website; \
		git reset --hard; \
		git pull;)

	cp website.mk website/.env

	(cd website; \
		patch -p1 <offroad.diff; \
		go mod tidy; \
		bmake clean build; \
		cp -r dist/* ../build/; \
		cp -r assets/lib ../build/;)

	./images.sh

tool:
	mkdir -p build

	test -d tool || \
		git clone --quiet "https://github.com/energyaccessexplorer/tool"

	(cd tool; \
		git reset --hard; \
		git pull;)

	cp tool.mk tool/.env

	(cd tool; \
		patch -p1 <offroad.diff; \
		bmake reconfig env=local; \
		bmake clean deps build; \
		mkdir -p ../build/tool; \
		cp -r dist/* ../build/tool;)

all: clean gobuild website tool fetch zip os=${os}

bundle: gobuild fetch zip success os=${os}

fetch:
	mkdir -p data/{geographies,files,datasets}

	@ echo "Running fetch.sh"

	@ TOKEN=${OFFROAD_TOKEN} \
	WORLD=${WORLD} \
	WORLD_KEY=${WORLD_KEY} \
	API=${API} \
	API_KEY=${API_KEY} \
	STORAGE_URL=${STORAGE_URL} \
	IDSFILE=${IDSFILE} \
	./fetch.sh ${ids}

zip:
.ifdef ID
	zip -q -r energyaccessexplorer-${ID}.zip build data runme*
.else
	zip -q -r energyaccessexplorer-${os}.zip build data runme*
.endif

success:
.ifdef ID
	@ echo "Download build at https://paver.energyaccessexplorer.org/departer/builds/energyaccessexplorer-${ID}.zip"
.endif

clean:
	-rm -Rf build data runme*

deploy:
	rsync -OPrv --checksum \
		--files-from=.RSYNC-INCLUDE \
		./ ${EAE_PAVER}:/var/cache/offroad

.PHONY: website tool
