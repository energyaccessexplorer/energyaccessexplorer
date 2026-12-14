# Default configuration values
DT_BASE = "/admin"
DT_PRODUCTION = false
DT_LOGO = "/common/assets/images/EAE Logo_Emblem.svg"
DT_UPLOAD = "s3"
DT_SRC = "development"
DT_PROJECT = "eae"

# Service endpoints — empty means "use this host" (config-extras.js falls back to
# location.origin), so worktrees keep talking to their own origin. production.mk
# sets the real cross-host endpoints.
PAVER_ENDPOINT = ""
OFFLINE_KIT = ""
DT_WORLD = "https://world.energyaccessexplorer.org"
STATUS_ENDPOINT = "http://eae.localhost/status"

# Uploads go to Supabase Storage: the object is written under UPLOAD_PREFIX in
# UPLOAD_BUCKET, and duck-tape.js builds its public URL from the two.
UPLOAD_BUCKET = "wri-public-data"
UPLOAD_PREFIX = "EnergyAccess/uploads"
OFFROAD_STORAGE = ""

# Paver bucket names (admin's upload_platform) mapped to a Supabase bucket of
# their own; a platform missing here is outside Supabase, signed by paver.
UPLOAD_BUCKETS = {}

# The paver bucket every geography without one of its own goes to, and the
# root geography ids whose files go to a bucket of their own: the environment's
# workers.paver_buckets and workers.external_buckets, as deploy.sh reads them.
UPLOAD_BUCKET_DEFAULT = "world"
UPLOAD_BUCKET_GEOGRAPHIES = {}

# Password recovery stays in the deployment that asked for it.
EMAIL_RESET ?= "/login/password-reset/"
