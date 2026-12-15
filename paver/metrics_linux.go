//go:build linux

package main

import (
	"os"
	"syscall"
	"time"
)

func process_now() process_sample {
	s := process_sample{At: time.Now()}

	if b, err := os.ReadFile("/proc/self/status"); err == nil {
		s.RSSBytes = parse_proc_status_kib(b, "VmRSS") * 1024
		s.PeakRSSBytes = parse_proc_status_kib(b, "VmHWM") * 1024
	}
	if b, err := os.ReadFile("/proc/self/stat"); err == nil {
		if user, sys, err := parse_proc_stat_cpu_seconds(b); err == nil {
			s.CPUUserS, s.CPUSysS = user, sys
		}
	}
	var children syscall.Rusage
	if syscall.Getrusage(syscall.RUSAGE_CHILDREN, &children) == nil {
		s.CPUUserS += timeval_seconds(children.Utime)
		s.CPUSysS += timeval_seconds(children.Stime)
	}
	if b, err := os.ReadFile("/proc/meminfo"); err == nil {
		s.MemAvailableBytes = parse_meminfo_available_kib(b) * 1024
	}

	var ru syscall.Rusage
	if syscall.Getrusage(syscall.RUSAGE_SELF, &ru) == nil {
		if peak := rusage_maxrss_bytes(int64(ru.Maxrss), "linux"); peak > s.PeakRSSBytes {
			s.PeakRSSBytes = peak
		}
	}
	if s.RSSBytes == 0 {
		s.RSSBytes = s.PeakRSSBytes
	}

	return s
}
