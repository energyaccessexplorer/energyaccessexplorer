package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/energyaccessexplorer/gdal"
)

func TestIsolatedHelperProcess(t *testing.T) {
	mode := os.Getenv("PAVER_ISOLATE_HELPER")
	if mode == "" {
		return
	}

	switch mode {
	case "repave":
		if err := repave_child_main(); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
	case "infer":
		if err := infer_child_main(); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
	case "crash":
		io.Copy(io.Discard, os.Stdin)
		syscall.Kill(os.Getpid(), syscall.SIGKILL)
	case "exit":
		io.Copy(io.Discard, os.Stdin)
		os.Exit(2)
	case "garbage":
		io.Copy(io.Discard, os.Stdin)
		fmt.Print("not json")
	}

	os.Exit(0)
}

func use_isolate_helper(t *testing.T, mode string) {
	t.Helper()
	before := isolated_command
	isolated_command = func(string) (*exec.Cmd, error) {
		cmd := exec.Command(os.Args[0], "-test.run=^TestIsolatedHelperProcess$")
		cmd.Env = append(os.Environ(), "PAVER_ISOLATE_HELPER="+mode)
		return cmd, nil
	}
	t.Cleanup(func() { isolated_command = before })
}

func TestRusageMaxrssNormalises(t *testing.T) {
	if got := rusage_maxrss_bytes(1024, "linux"); got != 1024*1024 {
		t.Errorf("linux maxrss = %d, want %d", got, 1024*1024)
	}
	if got := rusage_maxrss_bytes(1048576, "darwin"); got != 1048576 {
		t.Errorf("darwin maxrss = %d, want %d", got, 1048576)
	}
}

func TestMetricsFormatting(t *testing.T) {
	for n, want := range map[int64]string{
		512:                    "512B",
		2 * 1024:               "2.0KiB",
		3 * 1024 * 1024:        "3.0MiB",
		5 * 1024 * 1024 * 1024: "5.0GiB",
	} {
		if got := format_bytes(n); got != want {
			t.Errorf("format_bytes(%d) = %s, want %s", n, got, want)
		}
	}

	isolated := job_metrics{Isolated: true, WallS: 12.3, CPUUserS: 20.1, CPUSysS: 1.5, PeakRSSBytes: 1400000000, Concurrent: 1}
	line := isolated.line()
	for _, want := range []string{"isolated=true", "peak_rss=1.3GiB", "cpu_user=20.10s", "cpu_sys=1.50s", "wall=12.30s", "concurrent=1"} {
		if !strings.Contains(line, want) {
			t.Errorf("isolated line %q missing %q", line, want)
		}
	}

	proc := job_metrics{Isolated: false, WallS: 3, ProcCPUUserS: 2, ProcCPUSysS: 0.5, ProcPeakRSSBytes: 2 << 30, Concurrent: 4}
	line = proc.line()
	for _, want := range []string{"isolated=false", "proc_peak_rss=2.0GiB", "proc_cpu_user=2.00s", "proc_cpu_sys=0.50s", "wall=3.00s", "concurrent=4"} {
		if !strings.Contains(line, want) {
			t.Errorf("process line %q missing %q", line, want)
		}
	}

	s := process_sample{RSSBytes: 1288490188, PeakRSSBytes: 2469606195, MemAvailableBytes: 5476083302, Running: 8}
	got := format_metrics_summary(s, 3.4, 4)
	want := "metrics rss=1.2GiB peak=2.3GiB cpu=3.4/4 cores mem_available=5.1GiB running=8"
	if got != want {
		t.Errorf("summary = %q, want %q", got, want)
	}
}

func TestProcParsers(t *testing.T) {
	status := []byte("Name:\tpaver\nVmPeak:\t 99999 kB\nVmHWM:\t  4096 kB\nVmRSS:\t  2048 kB\n")
	if got := parse_proc_status_kib(status, "VmRSS"); got != 2048 {
		t.Errorf("VmRSS = %d, want 2048", got)
	}
	if got := parse_proc_status_kib(status, "VmHWM"); got != 4096 {
		t.Errorf("VmHWM = %d, want 4096", got)
	}
	if got := parse_proc_status_kib(status, "Missing"); got != 0 {
		t.Errorf("missing field = %d, want 0", got)
	}

	stat := []byte("1234 (paver (child) weird) S 1 2 3 4 5 6 7 8 9 10 200 50 0 0\n")
	user, sys, err := parse_proc_stat_cpu_seconds(stat)
	if err != nil {
		t.Fatal(err)
	}
	if user != 2 || sys != 0.5 {
		t.Errorf("cpu = %v/%v, want 2/0.5", user, sys)
	}

	meminfo := []byte("MemTotal:       1000000 kB\nMemFree:         200000 kB\nMemAvailable:    300000 kB\n")
	if got := parse_meminfo_available_kib(meminfo); got != 300000 {
		t.Errorf("MemAvailable = %d, want 300000", got)
	}
}

func TestIsolatedChildRoundTrip(t *testing.T) {
	test_tmpdir(t)
	use_isolate_helper(t, "repave")

	const w, h = 120, 90
	raster := filepath.Join(tmpdir, "raster.tif")
	write_raster(t, raster, w, h, gdal.Int16, []test_band{{values: smooth(w, h, func(x, y int) float64 { return float64(x + y) })}})

	s := serve_files(t, map[string]string{"/r": raster})
	j := repave_job{Endpoint: s.URL + "/r"}
	key, err := repave_key(j)
	if err != nil {
		t.Fatal(err)
	}

	e := repave_isolated_one(j, key, nil, false, tmpdir, "")
	if e.Status != repave_verified {
		t.Fatalf("dry-run child job: %+v", e)
	}
	if !e.Isolated || e.PeakRSSBytes <= 0 || e.WallS <= 0 || e.Concurrent != 1 {
		t.Errorf("isolated metrics missing: %+v", e.job_metrics)
	}
	if e.OldBytes == 0 {
		t.Error("child entry lost old_bytes")
	}

	// The manifest entry carries metrics at top level, not nested.
	b, err := json.Marshal(e)
	if err != nil {
		t.Fatal(err)
	}
	var raw map[string]any
	if err := json.Unmarshal(b, &raw); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"peak_rss_bytes", "cpu_user_s", "cpu_sys_s", "wall_s", "isolated"} {
		if _, ok := raw[k]; !ok {
			t.Errorf("manifest JSON missing %q: %s", k, b)
		}
	}
	if raw["isolated"] != true {
		t.Errorf("manifest isolated = %v", raw["isolated"])
	}
}

func TestIsolatedChildFailureAndCrash(t *testing.T) {
	test_tmpdir(t)

	use_isolate_helper(t, "repave")
	j := repave_job{Endpoint: "http://127.0.0.1:1/missing.tif"}
	e := repave_isolated_one(j, "key", nil, false, tmpdir, "")
	if e.Status != repave_failed {
		t.Fatalf("failing child job: %+v", e)
	}
	if !transient(e.Error) {
		t.Errorf("child failure not retryable: %q", e.Error)
	}
	if !e.Isolated || e.WallS <= 0 {
		t.Errorf("failed child metrics missing: %+v", e.job_metrics)
	}

	for _, mode := range []string{"crash", "exit", "garbage"} {
		t.Run(mode, func(t *testing.T) {
			use_isolate_helper(t, mode)
			e := repave_isolated_one(j, "key", nil, false, tmpdir, "")
			if e.Status != repave_failed {
				t.Fatalf("crashed child was not failed: %+v", e)
			}
			if !transient(e.Error) {
				t.Errorf("crashed child not retryable: %q", e.Error)
			}
			if !e.Isolated {
				t.Errorf("crashed child metrics not isolated: %+v", e.job_metrics)
			}
		})
	}
}

func TestIsolatedInferChildFailure(t *testing.T) {
	test_tmpdir(t)
	use_isolate_helper(t, "infer")

	j := infer_job{
		Dataset:    "00000000-0000-0000-0000-000000000001",
		Routine:    "simplify",
		DatasetURL: "http://127.0.0.1:1/source.geojson",
		Outputs:    map[string]string{"vectors": "http://127.0.0.1:1/out.geojson"},
	}

	e := infer_isolated_one(j, "key", tmpdir, "", false)
	if e.Check.Status != infer_failed {
		t.Fatalf("failing infer child: %+v", e)
	}
	if !transient(e.Check.Note) {
		t.Errorf("infer child failure not retryable: %q", e.Check.Note)
	}
	if !e.Isolated || e.WallS <= 0 {
		t.Errorf("infer child metrics missing: %+v", e.job_metrics)
	}
}

func TestRoutineMetricsLine(t *testing.T) {
	var logged bytes.Buffer
	before := logger
	logger = log.New(&logged, "", 0)
	t.Cleanup(func() { logger = before })

	fn := routine_metrics("crop-raster", func(reporter, routine_params) (string, error) {
		return `{}`, nil
	})
	p := routine_params{Dataset: "https://example.com/source.tif"}
	if _, err := fn(noop_reporter, p); err != nil {
		t.Fatal(err)
	}

	line := logged.String()
	for _, want := range []string{"[ROUTINE] routine=crop-raster dataset=https://example.com/source.tif wall=", "cpu=", "peak_rss=", "concurrent=1 status=ok"} {
		if !strings.Contains(line, want) {
			t.Errorf("routine log %q missing %q", line, want)
		}
	}
}

func TestMetricsSummaryLinePrinted(t *testing.T) {
	before := metrics_summary_interval
	metrics_summary_interval = 20 * time.Millisecond
	t.Cleanup(func() { metrics_summary_interval = before })

	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	oldStderr := os.Stderr
	os.Stderr = w

	stop := make(chan struct{})
	done := make(chan struct{})
	go func() {
		metrics_summary_loop(stop)
		close(done)
	}()
	time.Sleep(70 * time.Millisecond)
	close(stop)
	<-done

	os.Stderr = oldStderr
	w.Close()
	out, err := io.ReadAll(r)
	r.Close()
	if err != nil {
		t.Fatal(err)
	}

	line := string(out)
	if !strings.Contains(line, "metrics rss=") {
		t.Fatalf("no metrics summary line: %q", line)
	}
	for _, want := range []string{"peak=", "cpu=", "mem_available=", "running="} {
		if !strings.Contains(line, want) {
			t.Errorf("summary line %q missing %q", line, want)
		}
	}
}

func TestStatusIncludesMetrics(t *testing.T) {
	metrics_record_routine("crop-raster", false, 12.3, 20.1, 1<<30, 1)
	metrics_tick()

	req := httptest.NewRequest(http.MethodGet, "/status", nil)
	rec := httptest.NewRecorder()
	_status(rec, req)

	var body struct {
		Metrics struct {
			Latest   process_sample            `json:"latest"`
			Routines map[string]routine_maxima `json:"routines"`
		} `json:"metrics"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
		t.Fatal(err, rec.Body.String())
	}
	if body.Metrics.Latest.At.IsZero() {
		t.Error("status has no latest sampler reading")
	}
	r := body.Metrics.Routines["crop-raster"]
	if r.Requests < 1 || r.MaxPeakRSSBytes < 1<<30 {
		t.Errorf("routine maxima = %+v", r)
	}
}
