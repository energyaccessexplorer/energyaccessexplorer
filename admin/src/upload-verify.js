// Browsers only expose ETag when the storage host lists it in
// Access-Control-Expose-Headers, so a missing ETag is not a failed upload.

export function etag_checksum(etag) {
	if (!etag) return null;

	const m = String(etag).trim().replace(/^W\//, '').match(/^"?([0-9a-f]+)(?:-[0-9]+)?"?$/i);

	return m ? m[1] : null;
}

export async function verify_upload(url, { fetch = globalThis.fetch } = {}) {
	let response;

	try {
		response = await fetch(url, { "method": "HEAD" });
	} catch (error) {
		return { "ok": false, "reason": "network", error };
	}

	if (!response || !response.ok) {
		return { "ok": false, "reason": "status", "status": response?.status ?? 0 };
	}

	const headers = response.headers;

	return {
		"ok":       true,
		"status":   response.status ?? 200,
		"mimetype": headers?.get?.('content-type') ?? null,
		"checksum": etag_checksum(headers?.get?.('etag')),
		"size":     headers?.get?.('content-length') || 0,
	};
}

export async function register_upload({
	url,
	id,
	config,
	API,
	FLASH,
	fetch = globalThis.fetch,
	wait = async () => {},
	warn = (...args) => console.warn(...args),
}) {
	if (!url) return null;

	const u = new URL(url);
	u.search = "";

	FLASH.push({
		"type":    'info',
		"message": "Verifying file upload...",
	});

	await wait();

	const check = await verify_upload(u, { fetch });

	if (!check.ok) {
		warn("File was uploaded but check failed", check);

		FLASH.clear();
		FLASH.push({
			"type":    'warn',
			"title":   "Upload verification failed",
			"message": check.reason === 'status'
				? `The file uploaded, but its public URL returned ${check.status}. Verify it before saving.`
				: "The file uploaded, but its public URL could not be checked. Verify it before saving.",
		});

		return u;
	}

	const path     = u.pathname;
	const mimetype = check.mimetype;
	const checksum = check.checksum;
	const size     = check.size;

	if (!config.storage_track_files) {
		FLASH.clear();
		return path;
	}

	FLASH.clear();
	FLASH.push({
		"type":    'info',
		"message": "Registering file...",
	});

	return API.post('files', null, {
		"payload": { id, mimetype, checksum, size },
		"one":     true,
	}).then(r => {
		const t = {
			"type":    'error',
			"message": "Failed to register file",
		};

		if (r?.id) {
			t['type'] = 'success';
			t['timeout'] = 3000;
			t['message'] = "File registered";
		}

		FLASH.clear();
		FLASH.push(t);

		return path;
	});
}
