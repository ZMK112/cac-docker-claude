package metrics

import (
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestReadStatusFileAndFreshnessCheck(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "status.json")

	col := NewCollector("copy", "copy", "", 16)
	col.SetReady(true)
	if err := col.WriteStatusFile(path); err != nil {
		t.Fatalf("WriteStatusFile: %v", err)
	}

	snap, err := ReadStatusFile(path)
	if err != nil {
		t.Fatalf("ReadStatusFile: %v", err)
	}
	if err := CheckStatusFreshness(snap, time.Now().UTC(), 10*time.Second); err != nil {
		t.Fatalf("expected fresh ready snapshot to pass, got: %v", err)
	}

	// Stale updated_at must fail even when ready=true.
	staleSnap := snap
	staleSnap.UpdatedAt = time.Now().UTC().Add(-30 * time.Second)
	if err := CheckStatusFreshness(staleSnap, time.Now().UTC(), 10*time.Second); err == nil || !strings.Contains(err.Error(), "stale") {
		t.Fatalf("expected stale error when updated_at is old, got: %v", err)
	}

	// ready=false must fail even when updated_at is fresh.
	unreadySnap := snap
	unreadySnap.Ready = false
	if err := CheckStatusFreshness(unreadySnap, time.Now().UTC(), 10*time.Second); err == nil || !strings.Contains(err.Error(), "ready=false") {
		t.Fatalf("expected ready=false error, got: %v", err)
	}
}
