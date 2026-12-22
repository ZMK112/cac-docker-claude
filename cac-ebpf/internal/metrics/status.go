package metrics

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"time"
)

// Snapshot is the JSON-serializable runtime status written for health checks & benchmarks.
type Snapshot struct {
	ConfiguredMode       string            `json:"configured_mode"`
	EffectiveMode        string            `json:"effective_mode"`
	FallbackReason       string            `json:"fallback_reason,omitempty"`
	Ready                bool              `json:"ready"`
	StartedAt            time.Time         `json:"started_at"`
	UpdatedAt            time.Time         `json:"updated_at"`
	MaxActiveSessions    int               `json:"max_active_sessions"`
	ActiveSessions       int64             `json:"active_sessions"`
	TotalAccepted        uint64            `json:"total_accepted"`
	TotalRejectedPolicy  uint64            `json:"total_rejected_policy"`
	TotalRejectedLimit   uint64            `json:"total_rejected_limit"`
	TotalHandshakeErrors uint64            `json:"total_handshake_errors"`
	TotalRelayErrors     uint64            `json:"total_relay_errors,omitempty"`
	TotalCompleted       uint64            `json:"total_completed"`
	BytesCopy            uint64            `json:"bytes_copy"`
	BytesSplice          uint64            `json:"bytes_splice"`
	BytesSockmap         uint64            `json:"bytes_sockmap"`
	SockmapAttached      uint64            `json:"sockmap_attached"`
	SockmapFallbackPreQ  uint64            `json:"sockmap_fallback_prequeued"`
	SockmapFallbackRace  uint64            `json:"sockmap_fallback_race"`
	SockmapFallbackErr   uint64            `json:"sockmap_fallback_err"`
	SockmapRedirectErr   uint64            `json:"sockmap_redirect_err"`
	RejectReasons        map[string]uint64 `json:"reject_reasons,omitempty"`
}

// Collector tracks atomic runtime counters and writes atomic status files.
type Collector struct {
	configuredMode string
	effectiveMode  string
	fallbackReason string
	maxSessions    int
	startedAt      time.Time
	ready          atomic.Bool

	ActiveSessions       atomic.Int64
	TotalAccepted        atomic.Uint64
	TotalRejectedPolicy  atomic.Uint64
	TotalRejectedLimit   atomic.Uint64
	TotalHandshakeErrors atomic.Uint64
	TotalRelayErrors     atomic.Uint64
	TotalCompleted       atomic.Uint64
	BytesCopy            atomic.Uint64
	BytesSplice          atomic.Uint64
	BytesSockmap         atomic.Uint64
	SockmapAttached      atomic.Uint64
	SockmapFallbackPreQ  atomic.Uint64
	SockmapFallbackRace  atomic.Uint64
	SockmapFallbackErr   atomic.Uint64
	SockmapRedirectErr   atomic.Uint64

	mu            sync.Mutex
	rejectReasons map[string]uint64
}

func NewCollector(configuredMode, effectiveMode, fallbackReason string, maxSessions int) *Collector {
	return &Collector{
		configuredMode: configuredMode,
		effectiveMode:  effectiveMode,
		fallbackReason: fallbackReason,
		maxSessions:    maxSessions,
		startedAt:      time.Now().UTC(),
		rejectReasons:  make(map[string]uint64),
	}
}

func (c *Collector) SetReady(ready bool) {
	c.ready.Store(ready)
}

func (c *Collector) SetModeInfo(effectiveMode, fallbackReason string) {
	c.mu.Lock()
	c.effectiveMode = effectiveMode
	c.fallbackReason = fallbackReason
	c.mu.Unlock()
}

func (c *Collector) IncRejectReason(reason string) {
	c.TotalRejectedPolicy.Add(1)
	c.mu.Lock()
	c.rejectReasons[reason]++
	c.mu.Unlock()
}

func (c *Collector) Snapshot() Snapshot {
	c.mu.Lock()
	effectiveMode := c.effectiveMode
	fallbackReason := c.fallbackReason
	reasons := make(map[string]uint64, len(c.rejectReasons))
	for k, v := range c.rejectReasons {
		reasons[k] = v
	}
	c.mu.Unlock()

	return Snapshot{
		ConfiguredMode:       c.configuredMode,
		EffectiveMode:        effectiveMode,
		FallbackReason:       fallbackReason,
		Ready:                c.ready.Load(),
		StartedAt:            c.startedAt,
		UpdatedAt:            time.Now().UTC(),
		MaxActiveSessions:    c.maxSessions,
		ActiveSessions:       c.ActiveSessions.Load(),
		TotalAccepted:        c.TotalAccepted.Load(),
		TotalRejectedPolicy:  c.TotalRejectedPolicy.Load(),
		TotalRejectedLimit:   c.TotalRejectedLimit.Load(),
		TotalHandshakeErrors: c.TotalHandshakeErrors.Load(),
		TotalRelayErrors:     c.TotalRelayErrors.Load(),
		TotalCompleted:       c.TotalCompleted.Load(),
		BytesCopy:            c.BytesCopy.Load(),
		BytesSplice:          c.BytesSplice.Load(),
		BytesSockmap:         c.BytesSockmap.Load(),
		SockmapAttached:      c.SockmapAttached.Load(),
		SockmapFallbackPreQ:  c.SockmapFallbackPreQ.Load(),
		SockmapFallbackRace:  c.SockmapFallbackRace.Load(),
		SockmapFallbackErr:   c.SockmapFallbackErr.Load(),
		SockmapRedirectErr:   c.SockmapRedirectErr.Load(),
		RejectReasons:        reasons,
	}
}

// WriteStatusFile atomically writes the JSON snapshot to path.
func (c *Collector) WriteStatusFile(path string) error {
	if path == "" {
		return nil
	}
	return c.WriteSnapshotFile(path, c.Snapshot())
}

// WriteSnapshotFile atomically writes a pre-captured Snapshot as compact JSON to path.
func (c *Collector) WriteSnapshotFile(path string, snap Snapshot) error {
	if path == "" {
		return nil
	}
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	data, err := json.Marshal(snap)
	if err != nil {
		return err
	}
	data = append(data, '\n')
	tmpFile, err := os.CreateTemp(dir, ".cac-ebpf-status-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmpFile.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := tmpFile.Write(data); err != nil {
		_ = tmpFile.Close()
		return err
	}
	if err := tmpFile.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tmpPath, 0o644); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

// ReadStatusFile reads and decodes a JSON status snapshot written by WriteStatusFile.
func ReadStatusFile(path string) (Snapshot, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return Snapshot{}, err
	}
	var snap Snapshot
	if err := json.Unmarshal(data, &snap); err != nil {
		return Snapshot{}, err
	}
	return snap, nil
}

// CheckStatusFreshness validates both readiness and updated_at freshness so external
// health monitors do not trust a stale ready=true snapshot after write failures.
func CheckStatusFreshness(snap Snapshot, now time.Time, maxAge time.Duration) error {
	if !snap.Ready {
		return fmt.Errorf("status snapshot reports ready=false")
	}
	if snap.UpdatedAt.IsZero() {
		return fmt.Errorf("status snapshot is missing updated_at timestamp")
	}
	if maxAge > 0 {
		age := now.Sub(snap.UpdatedAt)
		if age > maxAge {
			return fmt.Errorf("status snapshot is stale (updated_at age %s exceeds %s)", age.Round(time.Millisecond), maxAge)
		}
	}
	return nil
}
