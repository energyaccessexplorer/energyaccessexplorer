package main

import (
	"crypto/rsa"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
)

func TestRoutineReplySaysWhatMadeTheOutputs(t *testing.T) {
	COMMIT_SHA = "0ffc1af"
	defer func() { COMMIT_SHA = "" }()

	crop := func(reporter, routine_params) (string, error) {
		return `{ "raster": "https://bucket/abc.tif" }`, nil
	}

	p := routine_params{
		Dataset:    "https://bucket/source.tif",
		Resolution: 1000,
		Config:     raster_config{Numbertype: "Float32", Nodata: -32767, Resample: "max"},
	}

	jsonstr, err := routine_reply("crop-raster", crop)(noop_reporter, p)
	if err != nil {
		t.Fatal(err)
	}

	var reply struct {
		Raster string `json:"raster"`
		Paver  struct {
			Routine string `json:"routine"`
			Version string `json:"version"`
			Params  struct {
				Resolution int           `json:"resolution"`
				Config     raster_config `json:"config"`
				Dataset    string        `json:"dataseturl"`
			} `json:"params"`
		} `json:"paver"`
	}
	if err := json.Unmarshal([]byte(jsonstr), &reply); err != nil {
		t.Fatal(err, jsonstr)
	}

	if reply.Raster != "https://bucket/abc.tif" {
		t.Fatalf("outputs lost: %s", jsonstr)
	}
	if reply.Paver.Routine != "crop-raster" || reply.Paver.Version != "0ffc1af" {
		t.Fatalf("paver %+v", reply.Paver)
	}
	if reply.Paver.Params.Resolution != 1000 || reply.Paver.Params.Config != p.Config {
		t.Fatalf("params %+v", reply.Paver.Params)
	}
	if reply.Paver.Params.Dataset != "" {
		t.Fatalf("the source endpoint is the dataset's, not a parameter: %s", jsonstr)
	}

	failing := func(reporter, routine_params) (string, error) { return "", errors.New("no") }
	if _, err := routine_reply("crop-raster", failing)(noop_reporter, p); err == nil {
		t.Fatal("a failed routine replied")
	}
}

// presign_buckets is what a deployed paver holds: the project's own Storage
// bucket and the external one admin uploads into.
const presign_buckets = `[
	{"name": "india", "provider": "s3.amazonaws.com", "bucket": "energyaccess-storage",
	 "region": "ap-south-1", "directory": "paver-outputs",
	 "key": "AKIAIOSFODNN7EXAMPLE", "secret": "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"},
	{"name": "world", "provider": "supabase", "bucket": "paver-outputs",
	 "region": "local", "service_key": "service"},
	{"name": "local", "provider": "supabase", "bucket": "geotiff-test",
	 "region": "local", "service_key": "service", "scratch": true}
]`

func presign_buckets_setup(t *testing.T) {
	t.Helper()

	before := buckets
	buckets = filepath.Join(t.TempDir(), "missing.json")
	t.Setenv(buckets_env, presign_buckets)
	t.Cleanup(func() { buckets = before })
}

// as is a token for a user whose role is role, or a self-registered one when it
// is empty.
func as(t *testing.T, key *rsa.PrivateKey, role string) string {
	t.Helper()

	claims := map[string]any{
		"sub":  "0b6b4a6f-2e26-4afa-a38e-c641d2ee9957",
		"role": "authenticated",
	}
	if role != "" {
		claims["app_metadata"] = map[string]any{"role": role}
	}

	return token(t, key, "", claims)
}

func routines_request(bearer string) *http.Request {
	r := httptest.NewRequest("POST", "/routines?routine=simplify", strings.NewReader("{}"))
	r.Header.Set("Authorization", "Bearer "+bearer)

	return r
}

func s3presigned_request(bearer, query string) *http.Request {
	r := httptest.NewRequest("GET", "/s3-presigned?"+query, nil)
	r.Header.Set("Authorization", "Bearer "+bearer)

	return r
}

// A self-registered user is an administrator of nothing: running paver's
// routines and signing its uploads are the admin_upload roles' alone.
func TestRoutinesNeedsAnAdminRole(t *testing.T) {
	key := auth_test_key(t)

	for _, role := range []string{"", "guest", "guest-admin"} {
		w := httptest.NewRecorder()
		_routines(w, routines_request(as(t, key, role)))

		if w.Code != http.StatusForbidden {
			t.Errorf("role %q: %d, want 403: %s", role, w.Code, w.Body)
		}
	}

	for _, role := range admin_roles {
		w := httptest.NewRecorder()
		_routines(w, routines_request(as(t, key, role)))

		if w.Code == http.StatusForbidden {
			t.Errorf("role %q refused: %s", role, w.Body)
		}
	}
}

func TestS3PresignedNeedsAnAdminRole(t *testing.T) {
	presign_buckets_setup(t)
	key := auth_test_key(t)

	const upload = "directory=EnergyAccess%2Fuploads&filename=abc.tif&s3=india&method=PUT"

	for _, role := range []string{"", "guest", "guest-admin"} {
		w := httptest.NewRecorder()
		_s3presigned_handler(w, s3presigned_request(as(t, key, role), upload))

		if w.Code != http.StatusForbidden {
			t.Errorf("role %q: %d, want 403: %s", role, w.Code, w.Body)
		}
	}

	for _, role := range admin_roles {
		w := httptest.NewRecorder()
		_s3presigned_handler(w, s3presigned_request(as(t, key, role), upload))

		if w.Code != http.StatusOK {
			t.Errorf("role %q: %d, want 200 for a valid upload: %s", role, w.Code, w.Body)
		}
	}
}

func TestS3PresignedSignsAnUploadUnderTheUploadPrefix(t *testing.T) {
	presign_buckets_setup(t)
	key := auth_test_key(t)

	w := httptest.NewRecorder()
	_s3presigned_handler(w, s3presigned_request(as(t, key, "director"),
		"directory=EnergyAccess%2Fuploads&filename=0b6b4a6f.tif&s3=india&method=PUT"))

	if w.Code != http.StatusOK {
		t.Fatalf("%d: %s", w.Code, w.Body)
	}

	signed := w.Body.String()
	for _, want := range []string{"/EnergyAccess/uploads/0b6b4a6f.tif", "X-Amz-Signature="} {
		if !strings.Contains(signed, want) {
			t.Errorf("%q missing from %s", want, signed)
		}
	}
}

// Nothing a caller can spell may name an object outside the upload prefix.
func TestS3PresignedRefusesPathsOutOfTheUploadPrefix(t *testing.T) {
	presign_buckets_setup(t)
	key := auth_test_key(t)

	for _, query := range []string{
		"directory=EnergyAccess%2Fuploads%2F..%2F..%2Fpaver-outputs&filename=abc.tif",
		"directory=EnergyAccess&filename=uploads%2Fabc.tif",
		"directory=EnergyAccess%2Fuploads&filename=..%2F..%2Fabc.tif",
		"directory=EnergyAccess%2Fuploads&filename=abc.tif%2F..%2F..%2Fdef.tif",
		"directory=EnergyAccess%2Fuploads&filename=%2Fetc%2Fpasswd",
		"directory=%2FEnergyAccess%2Fuploads&filename=abc.tif",
		"directory=EnergyAccess%2Fuploads&filename=..%5C..%5Cabc.tif",
		"directory=EnergyAccess%2Fuploads&filename=%252e%252e%252fabc.tif",
		"directory=EnergyAccess%2F%2Fuploads&filename=abc.tif",
		"directory=EnergyAccess%2Fuploadsfoo&filename=abc.tif",
		"directory=EnergyAccess%2Fuploads&filename=",
	} {
		w := httptest.NewRecorder()
		_s3presigned_handler(w, s3presigned_request(as(t, key, "root"), query+"&s3=india&method=PUT"))

		if w.Code == http.StatusOK {
			t.Errorf("%s signed: %s", query, w.Body)
		}
	}
}

// Only the buckets admin uploads into sign; the scratch bucket paver also
// holds, and a name it does not hold at all, do not.
func TestS3PresignedRefusesOtherBuckets(t *testing.T) {
	presign_buckets_setup(t)
	key := auth_test_key(t)

	for _, platform := range []string{"local", "docs"} {
		w := httptest.NewRecorder()
		_s3presigned_handler(w, s3presigned_request(as(t, key, "admin"),
			"directory=EnergyAccess%2Fuploads&filename=abc.tif&s3="+platform+"&method=PUT"))

		if w.Code != http.StatusBadRequest {
			t.Errorf("%s: %d, want 400: %s", platform, w.Code, w.Body)
		}
	}
}

// The buckets that take uploads are the environment's own list, whatever it
// names them, less the scratch ones paver fills itself.
func TestUploadBucketsFollowTheConfiguration(t *testing.T) {
	before := buckets
	buckets = filepath.Join(t.TempDir(), "missing.json")
	t.Setenv(buckets_env, `[
		{"name": "world", "provider": "s3.amazonaws.com", "bucket": "w", "key": "k", "secret": "s"},
		{"name": "india", "provider": "s3.amazonaws.com", "bucket": "i", "key": "k", "secret": "s"},
		{"name": "somewhere-else", "provider": "s3.amazonaws.com", "bucket": "n", "key": "k", "secret": "s"},
		{"name": "local", "provider": "supabase", "bucket": "geotiff-test", "service_key": "s", "scratch": true}
	]`)
	t.Cleanup(func() { buckets = before })

	for _, name := range []string{"world", "india", "somewhere-else"} {
		if !upload_bucket(name) {
			t.Errorf("%s takes no uploads", name)
		}
	}
	for _, name := range []string{"local", "docs"} {
		if upload_bucket(name) {
			t.Errorf("%s takes uploads", name)
		}
	}
}

func TestS3PresignedOnlySignsPuts(t *testing.T) {
	presign_buckets_setup(t)
	key := auth_test_key(t)

	w := httptest.NewRecorder()
	_s3presigned_handler(w, s3presigned_request(as(t, key, "admin"),
		"directory=EnergyAccess%2Fuploads&filename=abc.tif&s3=india&method=GET"))

	if w.Code != http.StatusMethodNotAllowed {
		t.Fatalf("%d, want 405: %s", w.Code, w.Body)
	}
}
