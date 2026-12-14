package main

import (
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func fakeUpstream(t *testing.T) (string, *http.Server) {
	t.Helper()
	// Unix socket paths are short, and t.TempDir() carries the test name.
	dir, err := os.MkdirTemp("", "p")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	socket := filepath.Join(dir, "s.sock")
	ln, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, r.URL.Path)
	})
	srv := &http.Server{Handler: mux}
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Close() })
	return socket, srv
}

func TestRoutesArePaverOnly(t *testing.T) {
	socket, _ := fakeUpstream(t)
	paver := newService("paver", socket)
	mux := routes(paver)

	for _, path := range []string{"/departer", "/departer/", "/departer/status/x", "/departer/builds/1.zip"} {
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, httptest.NewRequest("GET", path, nil))
		if rec.Code != http.StatusNotFound {
			t.Fatalf("%s: got %d, want 404", path, rec.Code)
		}
	}

	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, httptest.NewRequest("GET", "/healthz", nil))
	if rec.Code != http.StatusOK || rec.Body.String() != "ok\n" {
		t.Fatalf("healthz: %d %q", rec.Code, rec.Body.String())
	}
}

func TestPaverPrefixIsStripped(t *testing.T) {
	socket, _ := fakeUpstream(t)
	paver := newService("paver", socket)
	mux := routes(paver)

	for _, tc := range []struct{ in, want string }{
		{"/paver/check?x=1", "/check"},
		{"/paver/", "/"},
		{"/paver/status", "/status"},
	} {
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, httptest.NewRequest("GET", tc.in, nil))
		if rec.Code != http.StatusOK {
			t.Fatalf("%s: %d %s", tc.in, rec.Code, rec.Body.String())
		}
		if got := rec.Body.String(); got != tc.want {
			t.Fatalf("%s reached paver as %q, want %q", tc.in, got, tc.want)
		}
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func statusClient(body string, err error) *http.Client {
	return &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if err != nil {
			return nil, err
		}
		return &http.Response{
			StatusCode: 200,
			Body:       io.NopCloser(strings.NewReader(body)),
			Header:     make(http.Header),
		}, nil
	})}
}

func TestPaverBusy(t *testing.T) {
	if !paverBusy(statusClient(`{"in_flight": 1}`, nil)) {
		t.Fatal("in_flight 1 should be busy")
	}
	if paverBusy(statusClient(`{"in_flight": 0}`, nil)) {
		t.Fatal("in_flight 0 should be idle")
	}
	if !paverBusy(statusClient("", io.EOF)) {
		t.Fatal("an unreachable paver should count as busy")
	}
	if !paverBusy(statusClient("not json", nil)) {
		t.Fatal("an unreadable answer should count as busy")
	}
}
