// Which paver bucket a geography's files go to. The environment routes a
// country with a bucket of its own to it by the id of its root geography
// (deploy.sh reads those out of workers.paver_buckets and
// workers.external_buckets); every other geography takes the default bucket.
export function country_bucket(root, config) {
	return (root && config.upload_bucket_geographies?.[root]) || null;
};

export function bucket_for_root(root, config) {
	return country_bucket(root, config) || config.upload_bucket_default;
};
