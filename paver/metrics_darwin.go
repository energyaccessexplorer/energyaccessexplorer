//go:build !linux

package main

import "time"

// Without /proc, getrusage's peak is the best available reading: there is no
// current RSS to sample separately.
func process_now() process_sample {
	self := rusage_snapshot_now()
	return process_sample{
		At:           time.Now(),
		RSSBytes:     self.SelfPeakRSSBytes,
		PeakRSSBytes: self.SelfPeakRSSBytes,
		CPUUserS:     self.SelfCPUUserS + self.ChildrenCPUUserS,
		CPUSysS:      self.SelfCPUSysS + self.ChildrenCPUSysS,
	}
}
