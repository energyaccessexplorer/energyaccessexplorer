package main

// Resource accounting for paver's work: a process-wide sampler for the HTTP
// server and batch commands, and windows that tie process-wide samples to a
// single job or routine. A job isolated in a child process reports exact
// figures from that child's rusage; anything in-process reports process-wide
// figures named proc_*.

import (
	"fmt"
	"os"
	"runtime"
	"sync"
	"time"
)

var (
	metrics_sample_interval  = 2 * time.Second
	metrics_summary_interval = 30 * time.Second
)

type process_sample struct {
	At                time.Time `json:"at"`
	RSSBytes          int64     `json:"rss_bytes"`
	PeakRSSBytes      int64     `json:"peak_rss_bytes"`
	CPUUserS          float64   `json:"cpu_user_s"`
	CPUSysS           float64   `json:"cpu_sys_s"`
	MemAvailableBytes int64     `json:"mem_available_bytes,omitempty"`
	Running           int       `json:"running"`
}

// job_metrics is embedded in manifest entries: per-job figures when the job
// ran isolated, process-wide figures over the job's window otherwise.
type job_metrics struct {
	Isolated     bool    `json:"isolated"`
	WallS        float64 `json:"wall_s"`
	CPUUserS     float64 `json:"cpu_user_s,omitempty"`
	CPUSysS      float64 `json:"cpu_sys_s,omitempty"`
	PeakRSSBytes int64   `json:"peak_rss_bytes,omitempty"`

	ProcCPUUserS     float64 `json:"proc_cpu_user_s,omitempty"`
	ProcCPUSysS      float64 `json:"proc_cpu_sys_s,omitempty"`
	ProcPeakRSSBytes int64   `json:"proc_peak_rss_bytes,omitempty"`
	Concurrent       int     `json:"concurrent,omitempty"`
}

func (m *job_metrics) add(o job_metrics) {
	m.WallS += o.WallS
	if o.Isolated {
		m.Isolated = true
		m.CPUUserS += o.CPUUserS
		m.CPUSysS += o.CPUSysS
		if o.PeakRSSBytes > m.PeakRSSBytes {
			m.PeakRSSBytes = o.PeakRSSBytes
		}
		m.Concurrent = 1
	} else {
		m.ProcCPUUserS += o.ProcCPUUserS
		m.ProcCPUSysS += o.ProcCPUSysS
		if o.ProcPeakRSSBytes > m.ProcPeakRSSBytes {
			m.ProcPeakRSSBytes = o.ProcPeakRSSBytes
			m.Concurrent = o.Concurrent
		}
	}
}

func (m job_metrics) line() string {
	if m.Isolated {
		concurrent := m.Concurrent
		if concurrent < 1 {
			concurrent = 1
		}
		return fmt.Sprintf("isolated=true peak_rss=%s cpu_user=%.2fs cpu_sys=%.2fs wall=%.2fs concurrent=%d",
			format_bytes(m.PeakRSSBytes), m.CPUUserS, m.CPUSysS, m.WallS, concurrent)
	}

	return fmt.Sprintf("isolated=false proc_peak_rss=%s proc_cpu_user=%.2fs proc_cpu_sys=%.2fs wall=%.2fs concurrent=%d",
		format_bytes(m.ProcPeakRSSBytes), m.ProcCPUUserS, m.ProcCPUSysS, m.WallS, m.Concurrent)
}

func format_bytes(n int64) string {
	if n < 0 {
		n = 0
	}
	switch {
	case n >= 1<<30:
		return fmt.Sprintf("%.1fGiB", float64(n)/float64(1<<30))
	case n >= 1<<20:
		return fmt.Sprintf("%.1fMiB", float64(n)/float64(1<<20))
	case n >= 1<<10:
		return fmt.Sprintf("%.1fKiB", float64(n)/float64(1<<10))
	default:
		return fmt.Sprintf("%dB", n)
	}
}

func format_metrics_summary(s process_sample, cores float64, numcpu int) string {
	mem := "n/a"
	if s.MemAvailableBytes > 0 {
		mem = format_bytes(s.MemAvailableBytes)
	}
	return fmt.Sprintf("metrics rss=%s peak=%s cpu=%.1f/%d cores mem_available=%s running=%d",
		format_bytes(s.RSSBytes), format_bytes(s.PeakRSSBytes), cores, numcpu, mem, s.Running)
}

type work_track struct {
	start          time.Time
	startCPUUser   float64
	startCPUSys    float64
	peakRSS        int64
	peakConcurrent int
}

var work_tracks = struct {
	mu     sync.Mutex
	active map[*work_track]struct{}
}{active: map[*work_track]struct{}{}}

func metrics_track_start() *work_track {
	start := time.Now()
	s := process_now()
	tr := &work_track{start: start, startCPUUser: s.CPUUserS, startCPUSys: s.CPUSysS, peakRSS: s.RSSBytes}

	work_tracks.mu.Lock()
	work_tracks.active[tr] = struct{}{}
	tr.peakConcurrent = len(work_tracks.active)
	work_tracks.mu.Unlock()

	return tr
}

func (tr *work_track) finish() job_metrics {
	end := time.Now()
	s := process_now()

	work_tracks.mu.Lock()
	active := len(work_tracks.active)
	if s.RSSBytes > tr.peakRSS {
		tr.peakRSS = s.RSSBytes
		tr.peakConcurrent = active
	}
	delete(work_tracks.active, tr)
	work_tracks.mu.Unlock()

	user := max(s.CPUUserS-tr.startCPUUser, 0)
	sys := max(s.CPUSysS-tr.startCPUSys, 0)

	return job_metrics{
		Isolated:         false,
		WallS:            end.Sub(tr.start).Seconds(),
		ProcCPUUserS:     user,
		ProcCPUSysS:      sys,
		ProcPeakRSSBytes: tr.peakRSS,
		Concurrent:       tr.peakConcurrent,
	}
}

type routine_maxima struct {
	Requests        int     `json:"requests"`
	Failed          int     `json:"failed"`
	MaxWallS        float64 `json:"max_wall_s"`
	MaxCPUS         float64 `json:"max_cpu_s"`
	MaxPeakRSSBytes int64   `json:"max_peak_rss_bytes"`
	MaxConcurrent   int     `json:"max_concurrent"`
}

var sampler_state = struct {
	mu       sync.Mutex
	refs     int
	stop     chan struct{}
	latest   process_sample
	routines map[string]*routine_maxima
}{routines: map[string]*routine_maxima{}}

func metrics_start() {
	sampler_state.mu.Lock()
	sampler_state.refs++
	if sampler_state.refs > 1 {
		sampler_state.mu.Unlock()
		return
	}
	stop := make(chan struct{})
	sampler_state.stop = stop
	sampler_state.mu.Unlock()

	metrics_tick()
	go sampler_loop(stop)
}

func metrics_stop() {
	sampler_state.mu.Lock()
	sampler_state.refs--
	if sampler_state.refs > 0 {
		sampler_state.mu.Unlock()
		return
	}
	stop := sampler_state.stop
	sampler_state.stop = nil
	sampler_state.mu.Unlock()

	if stop != nil {
		close(stop)
	}
}

func sampler_loop(stop <-chan struct{}) {
	t := time.NewTicker(metrics_sample_interval)
	defer t.Stop()

	for {
		select {
		case <-stop:
			return
		case <-t.C:
			metrics_tick()
		}
	}
}

func metrics_tick() process_sample {
	s := process_now()

	work_tracks.mu.Lock()
	active := len(work_tracks.active)
	for tr := range work_tracks.active {
		if s.RSSBytes > tr.peakRSS {
			tr.peakRSS = s.RSSBytes
			tr.peakConcurrent = active
		}
	}
	work_tracks.mu.Unlock()

	s.Running = active

	sampler_state.mu.Lock()
	if s.PeakRSSBytes < sampler_state.latest.PeakRSSBytes {
		s.PeakRSSBytes = sampler_state.latest.PeakRSSBytes
	}
	sampler_state.latest = s
	sampler_state.mu.Unlock()

	return s
}

func metrics_summary_loop(stop <-chan struct{}) {
	prev := metrics_tick()
	prevAt := time.Now()

	t := time.NewTicker(metrics_summary_interval)
	defer t.Stop()

	for {
		select {
		case <-stop:
			return
		case <-t.C:
			s := metrics_tick()
			now := time.Now()
			dt := now.Sub(prevAt).Seconds()
			cores := 0.0
			if dt > 0 {
				cores = ((s.CPUUserS + s.CPUSysS) - (prev.CPUUserS + prev.CPUSysS)) / dt
			}
			fmt.Fprintln(os.Stderr, format_metrics_summary(s, cores, runtime.NumCPU()))
			prev, prevAt = s, now
		}
	}
}

// metrics_run starts the sampler and the periodic summary line for a batch
// command; the returned stop waits for both.
func metrics_run() func() {
	metrics_start()
	stop := make(chan struct{})
	done := make(chan struct{})
	go func() {
		metrics_summary_loop(stop)
		close(done)
	}()

	var once sync.Once
	return func() {
		once.Do(func() {
			close(stop)
			<-done
			metrics_stop()
		})
	}
}

func metrics_record_routine(name string, failed bool, wall, cpuS float64, peakRSS int64, concurrent int) {
	sampler_state.mu.Lock()
	defer sampler_state.mu.Unlock()

	r := sampler_state.routines[name]
	if r == nil {
		r = &routine_maxima{}
		sampler_state.routines[name] = r
	}

	r.Requests++
	if failed {
		r.Failed++
	}
	if wall > r.MaxWallS {
		r.MaxWallS = wall
	}
	if cpuS > r.MaxCPUS {
		r.MaxCPUS = cpuS
	}
	if peakRSS > r.MaxPeakRSSBytes {
		r.MaxPeakRSSBytes = peakRSS
	}
	if concurrent > r.MaxConcurrent {
		r.MaxConcurrent = concurrent
	}
}

func metrics_status() map[string]any {
	sampler_state.mu.Lock()
	defer sampler_state.mu.Unlock()

	routines := make(map[string]routine_maxima, len(sampler_state.routines))
	for name, r := range sampler_state.routines {
		routines[name] = *r
	}

	return map[string]any{
		"latest":   sampler_state.latest,
		"routines": routines,
	}
}
