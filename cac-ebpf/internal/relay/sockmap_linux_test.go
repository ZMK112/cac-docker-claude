//go:build linux

package relay

import "testing"

func TestSnapshotTCPOutBaselineRetriesConcurrentACK(t *testing.T) {
	// Simulate an ACK advancing Bytes_acked between readAcked #1 and #2 on attempt 0,
	// then stabilizing on attempt 1.
	ackedSeq := []uint64{1000, 1500, 1500, 1500}
	outqSeq := []uint64{0, 200}
	ai, oi := 0, 0

	got, err := snapshotTCPOutBaselineWith(
		func() (uint64, error) {
			v := ackedSeq[ai]
			ai++
			return v, nil
		},
		func() (uint64, error) {
			v := outqSeq[oi]
			oi++
			return v, nil
		},
	)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if got != 1700 {
		t.Fatalf("got baseline %d, want 1700 (not under-counted 1000)", got)
	}

	// Persistently unstable ACK stream must fail rather than return an under-counted baseline.
	var seq uint64
	if _, err := snapshotTCPOutBaselineWith(
		func() (uint64, error) { seq += 100; return seq, nil },
		func() (uint64, error) { return 0, nil },
	); err == nil {
		t.Fatalf("expected error for persistently unstable baseline")
	}
}
