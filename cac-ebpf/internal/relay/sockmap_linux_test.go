//go:build linux

package relay

import (
	"context"
	"strings"
	"testing"
	"time"
)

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

func TestWaitDirectionDrainWithAcceptsEnqueuedTIOCOUTQWithoutRemoteACK(t *testing.T) {
	// Simulate slow remote reader: Bytes_acked stays 0, but TIOCOUTQ reaches 2 MiB
	// (enqueued = acked + outq = 2 MiB >= want = 2 MiB). Drain must finish immediately
	// without stalling for remote ACKs.
	want := uint64(2 * 1024 * 1024)
	err := waitDirectionDrainWith(
		context.Background(),
		want,
		100*time.Millisecond,
		func() (uint64, bool, error) { return want, false, nil },
		func() (int, error) { return 0, nil },
	)
	if err != nil {
		t.Fatalf("expected immediate drain completion when enqueued >= want, got: %v", err)
	}

	// Stalled enqueue progress below want must time out cleanly.
	err = waitDirectionDrainWith(
		context.Background(),
		want,
		30*time.Millisecond,
		func() (uint64, bool, error) { return want - 1, false, nil },
		func() (int, error) { return 0, nil },
	)
	if err == nil || !strings.Contains(err.Error(), "sockmap dst drain stalled") {
		t.Fatalf("expected stall error, got: %v", err)
	}
}
