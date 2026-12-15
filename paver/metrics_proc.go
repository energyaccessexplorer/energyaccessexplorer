package main

import (
	"errors"
	"runtime"
	"strconv"
	"strings"
	"syscall"
)

// rusage_maxrss_bytes normalises ru_maxrss: KiB on Linux, bytes on darwin.
func rusage_maxrss_bytes(maxrss int64, goos string) int64 {
	if goos == "linux" {
		return maxrss * 1024
	}
	return maxrss
}

func timeval_seconds(t syscall.Timeval) float64 {
	return float64(t.Sec) + float64(t.Usec)/1e6
}

type rusage_snapshot struct {
	SelfPeakRSSBytes     int64   `json:"self_peak_rss_bytes"`
	ChildrenPeakRSSBytes int64   `json:"children_peak_rss_bytes"`
	SelfCPUUserS         float64 `json:"self_cpu_user_s"`
	SelfCPUSysS          float64 `json:"self_cpu_sys_s"`
	ChildrenCPUUserS     float64 `json:"children_cpu_user_s"`
	ChildrenCPUSysS      float64 `json:"children_cpu_sys_s"`
}

func rusage_snapshot_now() rusage_snapshot {
	var self, children syscall.Rusage
	syscall.Getrusage(syscall.RUSAGE_SELF, &self)
	syscall.Getrusage(syscall.RUSAGE_CHILDREN, &children)

	return rusage_snapshot{
		SelfPeakRSSBytes:     rusage_maxrss_bytes(int64(self.Maxrss), runtime.GOOS),
		ChildrenPeakRSSBytes: rusage_maxrss_bytes(int64(children.Maxrss), runtime.GOOS),
		SelfCPUUserS:         timeval_seconds(self.Utime),
		SelfCPUSysS:          timeval_seconds(self.Stime),
		ChildrenCPUUserS:     timeval_seconds(children.Utime),
		ChildrenCPUSysS:      timeval_seconds(children.Stime),
	}
}

// parse_proc_status_kib reads a "Name:\t  1234 kB" field from /proc/self/status.
func parse_proc_status_kib(data []byte, field string) int64 {
	for _, line := range strings.Split(string(data), "\n") {
		if !strings.HasPrefix(line, field+":") {
			continue
		}
		f := strings.Fields(strings.TrimPrefix(line, field+":"))
		if len(f) == 0 {
			return 0
		}
		n, err := strconv.ParseInt(f[0], 10, 64)
		if err != nil {
			return 0
		}
		return n
	}
	return 0
}

// /proc/<pid>/stat is "pid (comm) state ppid ..." where comm may contain spaces
// and parentheses; the fields that matter follow the last ')'.
func parse_proc_stat_cpu_seconds(data []byte) (user, sys float64, err error) {
	s := string(data)
	end := strings.LastIndexByte(s, ')')
	if end < 0 {
		return 0, 0, errors.New("no comm terminator")
	}
	f := strings.Fields(s[end+1:])
	// f[0] is field 3 (state); utime and stime are fields 14 and 15.
	if len(f) < 13 {
		return 0, 0, errors.New("short stat")
	}
	utime, err := strconv.ParseFloat(f[11], 64)
	if err != nil {
		return 0, 0, err
	}
	stime, err := strconv.ParseFloat(f[12], 64)
	if err != nil {
		return 0, 0, err
	}
	// Linux USER_HZ is 100 on every supported architecture.
	const user_hz = 100
	return utime / user_hz, stime / user_hz, nil
}

func parse_meminfo_available_kib(data []byte) int64 {
	for _, line := range strings.Split(string(data), "\n") {
		if !strings.HasPrefix(line, "MemAvailable:") {
			continue
		}
		f := strings.Fields(strings.TrimPrefix(line, "MemAvailable:"))
		if len(f) == 0 {
			return 0
		}
		n, err := strconv.ParseInt(f[0], 10, 64)
		if err != nil {
			return 0
		}
		return n
	}
	return 0
}
