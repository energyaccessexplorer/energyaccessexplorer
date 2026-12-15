package main

// Isolated job execution: the paver binary re-executes itself in a hidden
// single-job mode so a job's rusage (including the GDAL tools it waits for)
// belongs to that job alone.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"os/exec"
	"runtime"
	"syscall"
	"time"
)

var isolated_command = func(subcommand string) (*exec.Cmd, error) {
	exe, err := os.Executable()
	if err != nil {
		return nil, err
	}
	return exec.Command(exe, subcommand), nil
}

type isolated_envelope struct {
	Entry json.RawMessage `json:"entry"`
	rusage_snapshot
}

type isolated_result struct {
	wall       float64
	waitUser   float64
	waitSys    float64
	waitPeak   int64
	entry      json.RawMessage
	children   rusage_snapshot
	childrenOK bool
}

func isolated_run(subcommand string, request any) (isolated_result, error) {
	payload, err := json.Marshal(request)
	if err != nil {
		return isolated_result{}, err
	}

	cmd, err := isolated_command(subcommand)
	if err != nil {
		return isolated_result{}, fmt.Errorf("isolated job: %w", err)
	}

	cmd.Stdin = bytes.NewReader(payload)
	var stdout bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = os.Stderr

	start := time.Now()
	runErr := cmd.Run()
	res := isolated_result{wall: time.Since(start).Seconds()}

	if cmd.ProcessState != nil {
		if ru, ok := cmd.ProcessState.SysUsage().(*syscall.Rusage); ok {
			res.waitUser = timeval_seconds(ru.Utime)
			res.waitSys = timeval_seconds(ru.Stime)
			res.waitPeak = rusage_maxrss_bytes(int64(ru.Maxrss), runtime.GOOS)
		}
	}
	if runErr != nil {
		return res, fmt.Errorf("isolated job: %w", runErr)
	}

	var env isolated_envelope
	if err := json.Unmarshal(bytes.TrimSpace(stdout.Bytes()), &env); err != nil {
		return res, fmt.Errorf("isolated job: bad result: %w", err)
	}
	res.entry = env.Entry
	res.children = env.rusage_snapshot
	res.childrenOK = true

	return res, nil
}

func (res isolated_result) metrics() job_metrics {
	m := job_metrics{Isolated: true, WallS: res.wall, Concurrent: 1, PeakRSSBytes: res.waitPeak}
	m.CPUUserS, m.CPUSysS = res.waitUser, res.waitSys

	if res.childrenOK {
		if c := res.children.ChildrenPeakRSSBytes; c > m.PeakRSSBytes {
			m.PeakRSSBytes = c
		}
		if c := res.children.SelfPeakRSSBytes; c > m.PeakRSSBytes {
			m.PeakRSSBytes = c
		}
		if c := res.children.SelfCPUUserS + res.children.ChildrenCPUUserS; c > m.CPUUserS {
			m.CPUUserS = c
		}
		if c := res.children.SelfCPUSysS + res.children.ChildrenCPUSysS; c > m.CPUSysS {
			m.CPUSysS = c
		}
	}

	return m
}

func write_isolated_envelope(entry any) error {
	b, err := json.Marshal(entry)
	if err != nil {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(isolated_envelope{Entry: b, rusage_snapshot: rusage_snapshot_now()})
}

type repave_isolated_request struct {
	Job     repave_job `json:"job"`
	Key     string     `json:"key"`
	Bucket  string     `json:"bucket"`
	Move    bool       `json:"move"`
	Buckets string     `json:"buckets"`
	Tmpdir  string     `json:"tmpdir"`
}

func repave_child_main() error {
	logger = log.New(os.Stderr, "", log.LstdFlags)

	var req repave_isolated_request
	if err := json.NewDecoder(os.Stdin).Decode(&req); err != nil {
		return err
	}

	buckets = req.Buckets
	tmpdir = req.Tmpdir

	var target *s3config
	if req.Bucket != "" {
		conf, err := s3config_get(req.Bucket)
		if err != nil {
			return err
		}
		target = &conf
	}

	return write_isolated_envelope(repave_one(req.Job, req.Key, target, req.Move))
}

func repave_isolated_one(j repave_job, key string, target *s3config, move bool, tmpdirPath, bucketsPath string) repave_entry {
	bucket := ""
	if target != nil {
		bucket = target.Name
	}

	res, err := isolated_run("_repave-job", repave_isolated_request{
		Job: j, Key: key, Bucket: bucket, Move: move, Buckets: bucketsPath, Tmpdir: tmpdirPath,
	})
	if err != nil {
		e := repave_entry{Old: j.Endpoint, Dataset: j.DatasetID, Geography: j.Geography, Root: j.Root, Routine: j.routine(), Key: key, Status: repave_failed, Error: err.Error()}
		e.job_metrics = res.metrics()
		return e
	}

	var e repave_entry
	if err := json.Unmarshal(res.entry, &e); err != nil {
		e = repave_entry{Old: j.Endpoint, Dataset: j.DatasetID, Geography: j.Geography, Root: j.Root, Routine: j.routine(), Key: key, Status: repave_failed, Error: fmt.Sprintf("isolated job: bad entry: %v", err)}
		e.job_metrics = res.metrics()
		return e
	}
	e.job_metrics = res.metrics()
	return e
}

type infer_isolated_request struct {
	Job     infer_job `json:"job"`
	Key     string    `json:"key"`
	Tmpdir  string    `json:"tmpdir"`
	Keep    string    `json:"keep,omitempty"`
	Explain bool      `json:"explain,omitempty"`
}

func infer_child_main() error {
	logger = log.New(os.Stderr, "", log.LstdFlags)

	var req infer_isolated_request
	if err := json.NewDecoder(os.Stdin).Decode(&req); err != nil {
		return err
	}

	tmpdir = req.Tmpdir
	infer_keep = req.Keep
	infer_explain = req.Explain
	infer_env_setup()

	return write_isolated_envelope(infer_one(req.Job, req.Key))
}

func infer_isolated_one(j infer_job, key, tmpdirPath, keepPath string, explain bool) infer_entry {
	res, err := isolated_run("_infer-job", infer_isolated_request{
		Job: j, Key: key, Tmpdir: tmpdirPath, Keep: keepPath, Explain: explain,
	})
	if err != nil {
		e := infer_entry{Dataset: j.Dataset, Geography: j.Geography, Routine: j.Routine, Origin: infer_origin(j), Key: key, At: infer_now(), Error: err.Error()}
		e.Check = infer_check{Status: infer_failed, Note: err.Error(), At: infer_now()}
		e.job_metrics = res.metrics()
		return e
	}

	var e infer_entry
	if err := json.Unmarshal(res.entry, &e); err != nil {
		e = infer_entry{Dataset: j.Dataset, Geography: j.Geography, Routine: j.Routine, Origin: infer_origin(j), Key: key, At: infer_now(), Error: fmt.Sprintf("isolated job: bad entry: %v", err)}
		e.Check = infer_check{Status: infer_failed, Note: e.Error, At: infer_now()}
		e.job_metrics = res.metrics()
		return e
	}
	e.job_metrics = res.metrics()
	return e
}
