DIST = ./dist
BIN = ./bin

DT_BASE ?= "/"

lint:
	eslint --format unix --fix ./src

check-supabase:
	@ test -n "${SUPABASE_URL}" && test -n "${SUPABASE_ANON_KEY}" || { echo "SUPABASE_URL and SUPABASE_ANON_KEY must be set in the environment or CI variables" >&2; exit 1; }

build: check-supabase deps locales build-translations
	@mkdir -p src images templates views

	@rsync -r src ${DIST}/
	@rsync -r images ${DIST}/
	@rsync -r templates ${DIST}/
	@rsync -r views/ ${DIST}

	@mkdir -p ${DIST}/lib
	@cp ./src/duck-tape.js ${DIST}/lib/dt.js
	@cp ./src/sw.js ${DIST}/sw.js
	@cp ./src/style.css ${DIST}/lib/dt-style.css
	@cp ./src/locale-picker.css ${DIST}/lib/locale-picker.css

	@echo '{}' \
		| jq --arg supabase_url "${SUPABASE_URL}" --arg supabase_anon_key "${SUPABASE_ANON_KEY}" \
		'.api = ${DT_API} | .supabase_url = $$supabase_url | .supabase_anon_key = $$supabase_anon_key' \
		| jq '.logo = ${DT_LOGO}' \
		| jq '.production = ${DT_PRODUCTION}' \
		| jq '.upload = ${DT_UPLOAD}' \
		| jq '.src = ${DT_SRC}' \
		| jq '.base = ${DT_BASE}' \
		| jq '.project = ${DT_PROJECT}' \
		| jq '.paver_endpoint = ${PAVER_ENDPOINT}' \
		| jq '.offline_kit = ${OFFLINE_KIT}' \
		| jq '.world = ${DT_WORLD}' \
		| jq '.status = ${STATUS_ENDPOINT}' \
		| jq '.upload_bucket = ${UPLOAD_BUCKET}' \
		| jq '.upload_buckets = ${UPLOAD_BUCKETS}' \
		| jq '.upload_bucket_default = ${UPLOAD_BUCKET_DEFAULT}' \
		| jq '.upload_bucket_geographies = ${UPLOAD_BUCKET_GEOGRAPHIES}' \
		| jq '.upload_prefix = ${UPLOAD_PREFIX}' \
		| jq '.offroad_storage = ${OFFROAD_STORAGE}' \
		| jq '.email_reset = ${EMAIL_RESET}' \
		> tmpconfig

	@cat tmpconfig | jq

	@touch src/config-extras.js

	@printf "%s" "export const config = " | \
		cat - tmpconfig \
		src/config-extras.js \
		> ${DIST}/config.js

	@rm -f tmpconfig

	@if [ "${env}" = development ]; then \
		${BIN}/check-translations || echo "warning: translation coverage is incomplete" >&2; \
	else \
		${BIN}/check-translations; \
	fi

locales:
	@go build -C ../locales -o ${.CURDIR}/bin/locales .

build-translations: locales ../locales/translations.csv ../locales/units.csv
	@mkdir -p ${DIST}
	@${.CURDIR}/bin/locales \
		-translations=../locales/translations.csv \
		-units=../locales/units.csv \
		-format=esm \
		-include=admin. \
		-output=${DIST}/translations.js

check-translations:
	@${.CURDIR}/bin/check-translations

sync:
	@rsync -OPvr \
		--copy-links \
		--checksum \
		--delete-after \
		${DIST}/ \
		${DT_HOST}:${DT_DEST}

synced:
	@rsync -OPr \
		--info=FLIST0 \
		--dry-run \
		--copy-links \
		--checksum \
		--delete-after \
		${DIST}/ \
		${DT_HOST}:${DT_DEST}

deploy: envpatchreverse build sync envpatch
	bmake build env=development
