package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	maxDedupTargets    = 16
	maxDedupCacheBytes = 64 * 1024
	remoteVerifyCutoff = 10 * time.Second
)

// dedupRecord remembers the last successfully synced PNG for a specific target.
// RawSHA256 identifies the pre-compression PNG so repeated syncs can skip both
// PNG re-compression and network re-upload when the remote clipboard still holds SentSHA256.
type dedupRecord struct {
	Target            string `json:"target"`
	RawSHA256         string `json:"raw_sha256"`
	CompressThreshold int    `json:"compress_threshold"`
	SentSHA256        string `json:"sent_sha256"`
	SentBytes         int    `json:"sent_bytes"`
	Display           string `json:"display"`
	UpdatedAtUnix     int64  `json:"updated_at"`
}

type dedupCache struct {
	mu      sync.Mutex
	path    string
	records map[string]dedupRecord
}

func defaultDedupCachePath() string {
	if raw := strings.TrimSpace(os.Getenv("CAC_CLIP_CACHE_DIR")); raw != "" {
		switch strings.ToLower(raw) {
		case "off", "none", "0", "false", "disabled":
			return ""
		default:
			return filepath.Join(raw, "last-sync.json")
		}
	}
	base, err := os.UserCacheDir()
	if err != nil || strings.TrimSpace(base) == "" {
		return ""
	}
	return filepath.Join(base, "cac-clip", "last-sync.json")
}

func newMemoryDedupCache() *dedupCache {
	return &dedupCache{records: make(map[string]dedupRecord)}
}

func loadDefaultDedupCache() *dedupCache {
	return loadDedupCache(defaultDedupCachePath())
}

func loadDedupCache(path string) *dedupCache {
	c := &dedupCache{
		path:    path,
		records: make(map[string]dedupRecord),
	}
	if path == "" {
		return c
	}
	raw, err := readFileBounded(path, maxDedupCacheBytes)
	if err != nil || len(raw) == 0 {
		return c
	}
	var loaded map[string]dedupRecord
	if err := json.Unmarshal(raw, &loaded); err != nil || loaded == nil {
		return c
	}
	for k, v := range loaded {
		if k != "" && v.Target == k && validSHA256Re.MatchString(v.SentSHA256) && v.SentBytes > 0 {
			c.records[k] = v
		}
	}
	return c
}

func (c *dedupCache) Lookup(target string, rawSHA string, compressThreshold int) (dedupRecord, bool) {
	if c == nil || target == "" || rawSHA == "" {
		return dedupRecord{}, false
	}
	c.mu.Lock()
	rec, ok := c.records[target]
	c.mu.Unlock()
	if !ok || rec.SentSHA256 == "" || rec.SentBytes <= 0 {
		return dedupRecord{}, false
	}
	if rec.RawSHA256 == rawSHA && rec.CompressThreshold == compressThreshold {
		return rec, true
	}
	if rec.SentSHA256 == rawSHA && (compressThreshold == 0 || rec.SentBytes <= compressThreshold) {
		return rec, true
	}
	return dedupRecord{}, false
}

func (c *dedupCache) Record(rec dedupRecord) {
	if c == nil || rec.Target == "" || rec.SentSHA256 == "" || rec.SentBytes <= 0 {
		return
	}
	if rec.UpdatedAtUnix == 0 {
		rec.UpdatedAtUnix = time.Now().Unix()
	}
	c.mu.Lock()
	c.records[rec.Target] = rec
	if len(c.records) > maxDedupTargets {
		type kv struct {
			k  string
			ts int64
		}
		items := make([]kv, 0, len(c.records))
		for k, v := range c.records {
			items = append(items, kv{k: k, ts: v.UpdatedAtUnix})
		}
		sort.Slice(items, func(i, j int) bool { return items[i].ts > items[j].ts })
		for _, drop := range items[maxDedupTargets:] {
			delete(c.records, drop.k)
		}
	}
	snapshot := make(map[string]dedupRecord, len(c.records))
	for k, v := range c.records {
		snapshot[k] = v
	}
	path := c.path
	c.mu.Unlock()

	if path != "" {
		_ = writeDedupCacheFile(path, snapshot)
	}
}

func writeDedupCacheFile(path string, records map[string]dedupRecord) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	data, err := json.Marshal(records)
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, "last-sync-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if err := tmp.Chmod(0600); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

type syncOutcome struct {
	Result       PushResult
	OrigBytes    int
	Compressed   bool
	Deduplicated bool
}

func syncPNGWithDedup(
	ctx context.Context,
	sender Sender,
	rawPNG []byte,
	needNormalize bool,
	compressThreshold int,
	maxBytes int,
	force bool,
	cache *dedupCache,
) (syncOutcome, error) {
	pngData := rawPNG
	if needNormalize {
		normalized, err := NormalizeToPNGWithLimit(pngData, maxBytes)
		if err != nil {
			return syncOutcome{}, err
		}
		pngData = normalized
	}
	origBytes := len(pngData)
	rawSHA := sha256Hex(pngData)

	if !force && cache != nil {
		if rec, ok := cache.Lookup(sender.Name(), rawSHA, compressThreshold); ok {
			if splitChecker, hasSplit := sender.(SplitTimeoutClipboardChecker); hasSplit {
				disp, hit, err := splitChecker.HasPNGWithTimeout(ctx, remoteVerifyCutoff, rec.SentSHA256)
				if err == nil && hit {
					if disp == "" {
						disp = rec.Display
					}
					return syncOutcome{
						Result: PushResult{
							Display: disp,
							Bytes:   rec.SentBytes,
							SHA256:  rec.SentSHA256,
						},
						OrigBytes:    origBytes,
						Deduplicated: true,
					}, nil
				}
				if ctx.Err() != nil {
					return syncOutcome{}, ctx.Err()
				}
			} else if checker, hasChecker := sender.(ClipboardChecker); hasChecker {
				checkCtx, cancelCheck := context.WithTimeout(ctx, remoteVerifyCutoff)
				disp, hit, err := checker.HasPNG(checkCtx, rec.SentSHA256)
				cancelCheck()
				if err == nil && hit {
					if disp == "" {
						disp = rec.Display
					}
					return syncOutcome{
						Result: PushResult{
							Display: disp,
							Bytes:   rec.SentBytes,
							SHA256:  rec.SentSHA256,
						},
						OrigBytes:    origBytes,
						Deduplicated: true,
					}, nil
				}
				if ctx.Err() != nil {
					return syncOutcome{}, ctx.Err()
				}
			}
		}
	}

	compressed, didCompress, err := CompressPNGIfNeeded(pngData, compressThreshold, maxBytes)
	if err != nil {
		return syncOutcome{}, err
	}

	res, err := sender.PushPNG(ctx, compressed)
	if err != nil {
		return syncOutcome{}, err
	}

	if cache != nil {
		cache.Record(dedupRecord{
			Target:            sender.Name(),
			RawSHA256:         rawSHA,
			CompressThreshold: compressThreshold,
			SentSHA256:        res.SHA256,
			SentBytes:         res.Bytes,
			Display:           res.Display,
			UpdatedAtUnix:     time.Now().Unix(),
		})
	}
	return syncOutcome{
		Result:     res,
		OrigBytes:  origBytes,
		Compressed: didCompress,
	}, nil
}
