package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	maxDedupTargets        = 16
	maxDedupFilesPerTarget = 64
	maxDedupCacheBytes     = 256 * 1024
	remoteVerifyCutoff     = 10 * time.Second
)

// fileDedupRecord remembers a regular file verified present on the remote target.
type fileDedupRecord struct {
	RemotePath    string `json:"remote_path"`
	SHA256        string `json:"sha256"`
	Bytes         int64  `json:"bytes"`
	UpdatedAtUnix int64  `json:"updated_at"`
}

// fileClipRecord remembers the last text/uri-list file clipboard set on a target.
type fileClipRecord struct {
	URIListSHA256 string   `json:"uri_list_sha256"`
	RemotePaths   []string `json:"remote_paths"`
	TotalBytes    int64    `json:"total_bytes"`
	Display       string   `json:"display"`
	UpdatedAtUnix int64    `json:"updated_at"`
}

// dedupRecord remembers both the last successfully synced PNG and recently synced
// remote files for a specific target. Keeping image and file metadata side-by-side
// ensures syncing a file never evicts image dedup state and vice versa.
type dedupRecord struct {
	Target            string                     `json:"target"`
	RawSHA256         string                     `json:"raw_sha256,omitempty"`
	CompressThreshold int                        `json:"compress_threshold,omitempty"`
	SentSHA256        string                     `json:"sent_sha256,omitempty"`
	SentBytes         int                        `json:"sent_bytes,omitempty"`
	Display           string                     `json:"display,omitempty"`
	UpdatedAtUnix     int64                      `json:"updated_at"`
	Files             map[string]fileDedupRecord `json:"files,omitempty"`
	LastFileClip      *fileClipRecord            `json:"last_file_clip,omitempty"`
}

type dedupCache struct {
	mu      sync.Mutex
	writeMu sync.Mutex
	path    string
	records map[string]dedupRecord
	dirty   bool
}

// imageDedupRecord is a lightweight, allocation-free image-only projection of dedupRecord
// used on image dedup lookups so callers avoid deep-cloning 64-entry file histories.
type imageDedupRecord struct {
	RawSHA256         string
	CompressThreshold int
	SentSHA256        string
	SentBytes         int
	Display           string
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

func cloneDedupRecord(r dedupRecord) dedupRecord {
	out := r
	if len(r.Files) > 0 {
		out.Files = make(map[string]fileDedupRecord, len(r.Files))
		for k, v := range r.Files {
			out.Files[k] = v
		}
	}
	if r.LastFileClip != nil {
		cp := *r.LastFileClip
		cp.RemotePaths = append([]string(nil), r.LastFileClip.RemotePaths...)
		out.LastFileClip = &cp
	}
	return out
}

func sanitizeLoadedDedupRecord(k string, v dedupRecord) (dedupRecord, bool) {
	if k == "" || v.Target != k {
		return dedupRecord{}, false
	}
	clean := dedupRecord{
		Target:        k,
		UpdatedAtUnix: v.UpdatedAtUnix,
	}
	hasValid := false

	if validSHA256Re.MatchString(v.SentSHA256) && v.SentBytes > 0 {
		clean.RawSHA256 = strings.ToLower(strings.TrimSpace(v.RawSHA256))
		clean.CompressThreshold = v.CompressThreshold
		clean.SentSHA256 = strings.ToLower(strings.TrimSpace(v.SentSHA256))
		clean.SentBytes = v.SentBytes
		clean.Display = v.Display
		hasValid = true
	}

	if len(v.Files) > 0 {
		validFiles := make(map[string]fileDedupRecord)
		for fp, fr := range v.Files {
			if fp == "" || fr.RemotePath != fp || fr.Bytes < 0 || !validSHA256Re.MatchString(fr.SHA256) {
				continue
			}
			fr.SHA256 = strings.ToLower(strings.TrimSpace(fr.SHA256))
			validFiles[fp] = fr
		}
		if len(validFiles) > 0 {
			clean.Files = validFiles
			hasValid = true
		}
	}

	if v.LastFileClip != nil &&
		validSHA256Re.MatchString(v.LastFileClip.URIListSHA256) &&
		len(v.LastFileClip.RemotePaths) > 0 &&
		v.LastFileClip.TotalBytes >= 0 {
		cp := *v.LastFileClip
		cp.URIListSHA256 = strings.ToLower(strings.TrimSpace(cp.URIListSHA256))
		cp.RemotePaths = append([]string(nil), v.LastFileClip.RemotePaths...)
		clean.LastFileClip = &cp
		hasValid = true
	}

	return clean, hasValid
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
		if clean, ok := sanitizeLoadedDedupRecord(k, v); ok {
			c.records[k] = clean
		}
	}
	return c
}

func (c *dedupCache) LookupImage(target string, rawSHA string, compressThreshold int) (imageDedupRecord, bool) {
	if c == nil || target == "" || rawSHA == "" {
		return imageDedupRecord{}, false
	}
	c.mu.Lock()
	rec, ok := c.records[target]
	c.mu.Unlock()
	if !ok || rec.SentSHA256 == "" || rec.SentBytes <= 0 {
		return imageDedupRecord{}, false
	}
	if (rec.RawSHA256 == rawSHA && rec.CompressThreshold == compressThreshold) ||
		(rec.SentSHA256 == rawSHA && (compressThreshold == 0 || rec.SentBytes <= compressThreshold)) {
		return imageDedupRecord{
			RawSHA256:         rec.RawSHA256,
			CompressThreshold: rec.CompressThreshold,
			SentSHA256:        rec.SentSHA256,
			SentBytes:         rec.SentBytes,
			Display:           rec.Display,
		}, true
	}
	return imageDedupRecord{}, false
}

func (c *dedupCache) LookupImageSent(target string, sentSHA string) (imageDedupRecord, bool) {
	if c == nil || target == "" || sentSHA == "" {
		return imageDedupRecord{}, false
	}
	c.mu.Lock()
	rec, ok := c.records[target]
	c.mu.Unlock()
	if !ok || rec.SentSHA256 == "" || rec.SentBytes <= 0 {
		return imageDedupRecord{}, false
	}
	if rec.SentSHA256 == strings.ToLower(strings.TrimSpace(sentSHA)) {
		return imageDedupRecord{
			RawSHA256:         rec.RawSHA256,
			CompressThreshold: rec.CompressThreshold,
			SentSHA256:        rec.SentSHA256,
			SentBytes:         rec.SentBytes,
			Display:           rec.Display,
		}, true
	}
	return imageDedupRecord{}, false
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
		return cloneDedupRecord(rec), true
	}
	if rec.SentSHA256 == rawSHA && (compressThreshold == 0 || rec.SentBytes <= compressThreshold) {
		return cloneDedupRecord(rec), true
	}
	return dedupRecord{}, false
}

func (c *dedupCache) LookupSent(target string, sentSHA string) (dedupRecord, bool) {
	if c == nil || target == "" || sentSHA == "" {
		return dedupRecord{}, false
	}
	c.mu.Lock()
	rec, ok := c.records[target]
	c.mu.Unlock()
	if !ok || rec.SentSHA256 == "" || rec.SentBytes <= 0 {
		return dedupRecord{}, false
	}
	if rec.SentSHA256 == strings.ToLower(strings.TrimSpace(sentSHA)) {
		return cloneDedupRecord(rec), true
	}
	return dedupRecord{}, false
}

func (c *dedupCache) pruneTargetsLocked() {
	if len(c.records) <= maxDedupTargets {
		return
	}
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

func pruneTargetFiles(files map[string]fileDedupRecord) {
	if len(files) <= maxDedupFilesPerTarget {
		return
	}
	type kv struct {
		k  string
		ts int64
	}
	items := make([]kv, 0, len(files))
	for k, v := range files {
		items = append(items, kv{k: k, ts: v.UpdatedAtUnix})
	}
	sort.Slice(items, func(i, j int) bool { return items[i].ts > items[j].ts })
	for _, drop := range items[maxDedupFilesPerTarget:] {
		delete(files, drop.k)
	}
}

func (c *dedupCache) snapshotLocked() (map[string]dedupRecord, string) {
	snapshot := make(map[string]dedupRecord, len(c.records))
	for k, v := range c.records {
		snapshot[k] = cloneDedupRecord(v)
	}
	return snapshot, c.path
}

func (c *dedupCache) flushSerialized() {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	c.mu.Lock()
	if !c.dirty || c.path == "" {
		c.mu.Unlock()
		return
	}
	snapshot, path := c.snapshotLocked()
	c.dirty = false
	c.mu.Unlock()

	if err := writeDedupCacheFile(path, snapshot); err != nil {
		// Mark dirty again so the next identical operation retries persistence.
		c.mu.Lock()
		c.dirty = true
		c.mu.Unlock()
	}
}

// Record persists the last synced image record for rec.Target while preserving
// any tracked file records for the same target.
func (c *dedupCache) Record(rec dedupRecord) {
	if c == nil || rec.Target == "" || rec.SentSHA256 == "" || rec.SentBytes <= 0 {
		return
	}
	if rec.UpdatedAtUnix == 0 {
		rec.UpdatedAtUnix = time.Now().Unix()
	}
	c.mu.Lock()
	existing := c.records[rec.Target]
	merged := cloneDedupRecord(existing)
	merged.Target = rec.Target
	merged.RawSHA256 = strings.ToLower(strings.TrimSpace(rec.RawSHA256))
	merged.CompressThreshold = rec.CompressThreshold
	merged.SentSHA256 = strings.ToLower(strings.TrimSpace(rec.SentSHA256))
	merged.SentBytes = rec.SentBytes
	merged.Display = rec.Display
	merged.UpdatedAtUnix = rec.UpdatedAtUnix
	c.records[rec.Target] = merged
	c.pruneTargetsLocked()
	c.dirty = true
	c.mu.Unlock()

	c.flushSerialized()
}

// RecordFiles persists verified remote files and the active file-list clipboard
// for target while preserving any tracked image dedup state for the same target.
func (c *dedupCache) RecordFiles(target string, display string, uriListSHA256 string, specs []RemoteFileSpec, totalBytes int64) {
	if c == nil || target == "" || len(specs) == 0 || !validSHA256Re.MatchString(uriListSHA256) {
		return
	}
	normURI := strings.ToLower(strings.TrimSpace(uriListSHA256))
	now := time.Now().Unix()
	c.mu.Lock()
	existing := c.records[target]
	remotePaths := make([]string, 0, len(specs))
	changed := c.dirty || existing.LastFileClip == nil ||
		existing.LastFileClip.URIListSHA256 != normURI ||
		existing.LastFileClip.Display != display ||
		existing.LastFileClip.TotalBytes != totalBytes
	for _, s := range specs {
		if s.RemotePath == "" || !validSHA256Re.MatchString(s.SHA256) || s.Size < 0 {
			continue
		}
		remotePaths = append(remotePaths, s.RemotePath)
		normSHA := strings.ToLower(strings.TrimSpace(s.SHA256))
		if cur, ok := existing.Files[s.RemotePath]; !ok || cur.SHA256 != normSHA || cur.Bytes != s.Size {
			changed = true
		}
	}
	if !changed && !slices.Equal(existing.LastFileClip.RemotePaths, remotePaths) {
		changed = true
	}
	if !changed {
		c.mu.Unlock()
		return
	}

	merged := cloneDedupRecord(existing)
	merged.Target = target
	merged.UpdatedAtUnix = now
	if merged.Files == nil {
		merged.Files = make(map[string]fileDedupRecord, len(specs))
	}
	for _, s := range specs {
		if s.RemotePath == "" || !validSHA256Re.MatchString(s.SHA256) || s.Size < 0 {
			continue
		}
		merged.Files[s.RemotePath] = fileDedupRecord{
			RemotePath:    s.RemotePath,
			SHA256:        strings.ToLower(strings.TrimSpace(s.SHA256)),
			Bytes:         s.Size,
			UpdatedAtUnix: now,
		}
	}
	pruneTargetFiles(merged.Files)
	merged.LastFileClip = &fileClipRecord{
		URIListSHA256: normURI,
		RemotePaths:   remotePaths,
		TotalBytes:    totalBytes,
		Display:       display,
		UpdatedAtUnix: now,
	}
	c.records[target] = merged
	c.pruneTargetsLocked()
	c.dirty = true
	c.mu.Unlock()

	c.flushSerialized()
}

func trimRecordsToByteBudget(records map[string]dedupRecord, maxBytes int) ([]byte, error) {
	data, err := json.Marshal(records)
	if err != nil || len(data) <= maxBytes {
		return data, err
	}
	// Work on a shallow copy so we can evict oldest file records (then oldest targets)
	// until serialized JSON fits safely within maxDedupCacheBytes.
	trimmed := make(map[string]dedupRecord, len(records))
	for k, v := range records {
		trimmed[k] = cloneDedupRecord(v)
	}
	for len(data) > maxBytes {
		var oldestTarget, oldestFile string
		var oldestTS int64 = 1<<63 - 1
		for tk, rec := range trimmed {
			for fk, fr := range rec.Files {
				if fr.UpdatedAtUnix < oldestTS {
					oldestTS = fr.UpdatedAtUnix
					oldestTarget = tk
					oldestFile = fk
				}
			}
		}
		if oldestFile != "" {
			rec := trimmed[oldestTarget]
			delete(rec.Files, oldestFile)
			if len(rec.Files) == 0 {
				rec.Files = nil
			}
			trimmed[oldestTarget] = rec
		} else if len(trimmed) > 1 {
			var dropTarget string
			var dropTS int64 = 1<<63 - 1
			for tk, rec := range trimmed {
				if rec.UpdatedAtUnix < dropTS {
					dropTS = rec.UpdatedAtUnix
					dropTarget = tk
				}
			}
			delete(trimmed, dropTarget)
		} else {
			break
		}
		data, err = json.Marshal(trimmed)
		if err != nil {
			return nil, err
		}
	}
	return data, nil
}

func writeDedupCacheFile(path string, records map[string]dedupRecord) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	data, err := trimRecordsToByteBudget(records, maxDedupCacheBytes)
	if err != nil {
		return err
	}
	if len(data) > maxDedupCacheBytes {
		return fmt.Errorf("dedup cache exceeds %d byte limit", maxDedupCacheBytes)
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

// fatalConnectError marks transport-level dial/auth/host-key failures returned during
// remote dedup probes so callers abort immediately instead of redialing on PushPNG.
type fatalConnectError struct {
	err error
}

func (e *fatalConnectError) Error() string {
	if e == nil || e.err == nil {
		return ""
	}
	return e.err.Error()
}

func (e *fatalConnectError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.err
}

func isFatalConnectError(err error) bool {
	var fe *fatalConnectError
	return errors.As(err, &fe)
}

type syncOutcome struct {
	Result       PushResult
	OrigBytes    int
	Compressed   bool
	Deduplicated bool
}

func probeRemoteHasPNG(ctx context.Context, sender Sender, expectedSHA string) (disp string, hit bool, probed bool, err error) {
	if splitChecker, hasSplit := sender.(SplitTimeoutClipboardChecker); hasSplit {
		disp, hit, err = splitChecker.HasPNGWithTimeout(ctx, remoteVerifyCutoff, expectedSHA)
		return disp, hit, true, err
	}
	if checker, hasChecker := sender.(ClipboardChecker); hasChecker {
		checkCtx, cancelCheck := context.WithTimeout(ctx, remoteVerifyCutoff)
		disp, hit, err = checker.HasPNG(checkCtx, expectedSHA)
		cancelCheck()
		return disp, hit, true, err
	}
	return "", false, false, nil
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
		normLimit := maxBytes
		if compressThreshold > 0 {
			normLimit = int(rawInputCapBytes(maxBytes))
		}
		normalized, err := NormalizeToPNGWithLimit(pngData, normLimit)
		if err != nil {
			return syncOutcome{}, err
		}
		pngData = normalized
	}
	origBytes := len(pngData)
	rawSHA := sha256Hex(pngData)

	probedSentSHA := ""
	if !force && cache != nil {
		if rec, ok := cache.LookupImage(sender.Name(), rawSHA, compressThreshold); ok {
			probedSentSHA = rec.SentSHA256
			disp, hit, probed, err := probeRemoteHasPNG(ctx, sender, rec.SentSHA256)
			if probed {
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
				if err != nil && isFatalConnectError(err) {
					return syncOutcome{}, err
				}
			}
		}
	}

	compressed, didCompress, err := CompressPNGIfNeeded(pngData, compressThreshold, maxBytes)
	if err != nil {
		return syncOutcome{}, err
	}

	sendSHA := rawSHA
	if didCompress {
		sendSHA = sha256Hex(compressed)
	}

	// Post-compression dedup check: handles cases where an image was previously pushed
	// as pre-compressed bytes (e.g. push-png-exact) and later synced from raw source.
	if didCompress && !force && cache != nil {
		if sendSHA != rawSHA && sendSHA != probedSentSHA {
			if rec, ok := cache.LookupImageSent(sender.Name(), sendSHA); ok {
				disp, hit, probed, perr := probeRemoteHasPNG(ctx, sender, rec.SentSHA256)
				if probed {
					if perr == nil && hit {
						if disp == "" {
							disp = rec.Display
						}
						cache.Record(dedupRecord{
							Target:            sender.Name(),
							RawSHA256:         rawSHA,
							CompressThreshold: compressThreshold,
							SentSHA256:        rec.SentSHA256,
							SentBytes:         rec.SentBytes,
							Display:           disp,
							UpdatedAtUnix:     time.Now().Unix(),
						})
						return syncOutcome{
							Result: PushResult{
								Display: disp,
								Bytes:   rec.SentBytes,
								SHA256:  rec.SentSHA256,
							},
							OrigBytes:    origBytes,
							Compressed:   didCompress,
							Deduplicated: true,
						}, nil
					}
					if ctx.Err() != nil {
						return syncOutcome{}, ctx.Err()
					}
					if isFatalConnectError(perr) {
						return syncOutcome{}, perr
					}
				}
			}
		}
	}

	var res PushResult
	if prehashed, ok := sender.(PrehashedPNGSender); ok {
		res, err = prehashed.PushPNGWithSHA(ctx, compressed, sendSHA)
	} else {
		res, err = sender.PushPNG(ctx, compressed)
	}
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

// fileSyncOutcome summarizes a deduplicated file transfer + remote X11 text/uri-list sync.
type fileSyncOutcome struct {
	Display       string
	RemotePaths   []string
	TotalBytes    int64
	UploadedFiles int
	UploadedBytes int64
	ReusedFiles   int
	Deduplicated  bool
}

func probeRemoteFiles(ctx context.Context, sender Sender, specs []RemoteFileSpec, expectedURIListSHA string) (RemoteFilesStatus, bool, error) {
	if splitChecker, hasSplit := sender.(SplitTimeoutFileChecker); hasSplit {
		st, err := splitChecker.CheckFilesWithTimeout(ctx, remoteVerifyCutoff, specs, expectedURIListSHA)
		return st, true, err
	}
	if fileSender, ok := sender.(FileSender); ok {
		checkCtx, cancelCheck := context.WithTimeout(ctx, remoteVerifyCutoff)
		st, err := fileSender.CheckFiles(checkCtx, specs, expectedURIListSHA)
		cancelCheck()
		return st, true, err
	}
	return RemoteFilesStatus{}, false, nil
}

// syncFilesWithDedup uploads only files not already verified on remote disk,
// then ensures the remote X11 CLIPBOARD holds the exact RFC 2483 text/uri-list.
// When all files already exist with matching SHA-256 and the remote X11 clipboard
// already matches, zero file bytes are uploaded and the clipboard is left untouched.
func syncFilesWithDedup(
	ctx context.Context,
	sender Sender,
	remoteDir string,
	files []PreparedFile,
	maxFileBytes int64,
	force bool,
	cache *dedupCache,
) (fileSyncOutcome, error) {
	fileSender, ok := sender.(FileSender)
	if !ok {
		return fileSyncOutcome{}, errors.New("target transport does not support file clipboard sync")
	}
	cleanDir, err := validateRemoteDir(remoteDir)
	if err != nil {
		return fileSyncOutcome{}, err
	}
	if len(files) == 0 {
		return fileSyncOutcome{}, ErrNoImage
	}
	if len(files) > MaxFilesPerSync {
		return fileSyncOutcome{}, fmt.Errorf("%w (%d > %d)", ErrTooManyFiles, len(files), MaxFilesPerSync)
	}

	effMaxFile := effectiveMaxFileBytes(maxFileBytes)
	workFiles := make([]PreparedFile, len(files))
	copy(workFiles, files)

	specs := make([]RemoteFileSpec, len(workFiles))
	remotePaths := make([]string, len(workFiles))
	var totalBytes int64
	for i, f := range workFiles {
		safeName := sanitizeRemoteFilename(f.Name)
		workFiles[i].Name = safeName
		rp := remoteFilePathFor(cleanDir, f.SHA256, safeName)
		specs[i] = RemoteFileSpec{
			RemotePath: rp,
			Size:       f.Size,
			SHA256:     strings.ToLower(strings.TrimSpace(f.SHA256)),
		}
		remotePaths[i] = rp
		totalBytes += f.Size
	}
	uriList := buildURIList(remotePaths)
	uriSHA := sha256Hex(uriList)

	var (
		probeOK bool
		status  RemoteFilesStatus
	)
	if !force {
		st, probed, perr := probeRemoteFiles(ctx, sender, specs, uriSHA)
		if probed {
			if perr == nil && len(st.Present) == len(specs) {
				probeOK = true
				status = st
			} else if ctx.Err() != nil {
				return fileSyncOutcome{}, ctx.Err()
			} else if isFatalConnectError(perr) {
				return fileSyncOutcome{}, perr
			}
		}
	}

	if !force && probeOK && status.ClipboardMatch {
		allPresent := true
		for _, p := range status.Present {
			if !p {
				allPresent = false
				break
			}
		}
		if allPresent {
			if cache != nil {
				cache.RecordFiles(sender.Name(), status.Display, uriSHA, specs, totalBytes)
			}
			return fileSyncOutcome{
				Display:      status.Display,
				RemotePaths:  remotePaths,
				TotalBytes:   totalBytes,
				ReusedFiles:  len(workFiles),
				Deduplicated: true,
			}, nil
		}
	}

	var (
		uploadedFiles int
		uploadedBytes int64
		reusedFiles   int
		changedPath   bool
		uploadIndices []int
	)
	totalBytes = 0
	for i, f := range workFiles {
		if !force && probeOK && status.Present[i] {
			reusedFiles++
			totalBytes += f.Size
			continue
		}
		uploadIndices = append(uploadIndices, i)
	}

	openForStream := func(idx int, forceRehash bool) (*os.File, PreparedFile, error) {
		f := workFiles[idx]
		fh, info, err := openRegularFileNonBlock(f.LocalPath)
		if err != nil {
			return nil, f, err
		}
		if info.Size() > effMaxFile {
			_ = fh.Close()
			return nil, f, fmt.Errorf("%w (%s: %d > %d bytes)", ErrFileTooLarge, filepath.Base(f.LocalPath), info.Size(), effMaxFile)
		}
		// Re-hash in streaming mode whenever size OR mtime changed (catches same-size in-place
		// modifications between preparePayloadFromPaths and streaming upload) or on explicit retry.
		modChanged := f.ModTimeUnixNano != 0 && info.ModTime().UnixNano() != f.ModTimeUnixNano
		if forceRehash || info.Size() != f.Size || modChanged || !validSHA256Re.MatchString(f.SHA256) {
			h := sha256.New()
			n, cerr := io.Copy(h, io.LimitReader(fh, effMaxFile+1))
			if cerr != nil {
				_ = fh.Close()
				return nil, f, cerr
			}
			if n > effMaxFile {
				_ = fh.Close()
				return nil, f, fmt.Errorf("%w (%s: > %d bytes)", ErrFileTooLarge, filepath.Base(f.LocalPath), effMaxFile)
			}
			if _, skerr := fh.Seek(0, io.SeekStart); skerr != nil {
				_ = fh.Close()
				return nil, f, skerr
			}
			f.Size = n
			f.SHA256 = hex.EncodeToString(h.Sum(nil))
			f.ModTimeUnixNano = info.ModTime().UnixNano()
			newRP := remoteFilePathFor(cleanDir, f.SHA256, f.Name)
			workFiles[idx] = f
			specs[idx] = RemoteFileSpec{
				RemotePath: newRP,
				Size:       f.Size,
				SHA256:     f.SHA256,
			}
			remotePaths[idx] = newRP
			changedPath = true
		}
		return fh, f, nil
	}

	batchSender, canBatch := sender.(BatchFileSender)
	streamSender, canStream := sender.(StreamingFileSender)
	isDigestMismatchErr := func(err error) bool {
		return err != nil && strings.Contains(err.Error(), "SHA-256 mismatch")
	}

	switch {
	case len(uploadIndices) >= 2 && canBatch:
		baseTotalBytes := totalBytes
		for attempt := 0; attempt < 2; attempt++ {
			forceRehash := attempt > 0
			totalBytes = baseTotalBytes
			uploads := make([]BatchFileUpload, 0, len(uploadIndices))
			openHandles := make([]*os.File, 0, len(uploadIndices))
			closeHandles := func() {
				for _, fh := range openHandles {
					_ = fh.Close()
				}
			}
			for _, idx := range uploadIndices {
				fh, f, oerr := openForStream(idx, forceRehash)
				if oerr != nil {
					closeHandles()
					return fileSyncOutcome{}, oerr
				}
				openHandles = append(openHandles, fh)
				totalBytes += f.Size
				if totalBytes > MaxTotalFileSyncBytes {
					closeHandles()
					return fileSyncOutcome{}, fmt.Errorf("%w (total batch %d > %d bytes)", ErrFileTooLarge, totalBytes, MaxTotalFileSyncBytes)
				}
				uploads = append(uploads, BatchFileUpload{File: f, Reader: fh})
			}
			results, berr := batchSender.PushFilesBatch(ctx, cleanDir, effMaxFile, uploads)
			closeHandles()
			if berr != nil {
				if attempt == 0 && isDigestMismatchErr(berr) {
					continue
				}
				return fileSyncOutcome{}, berr
			}
			for k, idx := range uploadIndices {
				res := results[k]
				uploadedFiles++
				uploadedBytes += res.Bytes
				if res.RemotePath != remotePaths[idx] {
					changedPath = true
				}
				remotePaths[idx] = res.RemotePath
				specs[idx].RemotePath = res.RemotePath
				specs[idx].Size = res.Bytes
				specs[idx].SHA256 = res.SHA256
			}
			break
		}

	case len(uploadIndices) >= 1 && canStream:
		for _, idx := range uploadIndices {
			baseBytes := totalBytes
			var res FilePushResult
			for attempt := 0; attempt < 2; attempt++ {
				totalBytes = baseBytes
				fh, f, oerr := openForStream(idx, attempt > 0)
				if oerr != nil {
					return fileSyncOutcome{}, oerr
				}
				totalBytes += f.Size
				if totalBytes > MaxTotalFileSyncBytes {
					_ = fh.Close()
					return fileSyncOutcome{}, fmt.Errorf("%w (total batch %d > %d bytes)", ErrFileTooLarge, totalBytes, MaxTotalFileSyncBytes)
				}
				var perr error
				res, perr = streamSender.PushFileReader(ctx, cleanDir, effMaxFile, f, fh)
				_ = fh.Close()
				if perr != nil {
					if attempt == 0 && isDigestMismatchErr(perr) {
						continue
					}
					return fileSyncOutcome{}, perr
				}
				break
			}
			uploadedFiles++
			uploadedBytes += res.Bytes
			if res.RemotePath != remotePaths[idx] {
				changedPath = true
			}
			remotePaths[idx] = res.RemotePath
			specs[idx].RemotePath = res.RemotePath
			specs[idx].Size = res.Bytes
			specs[idx].SHA256 = res.SHA256
		}

	default:
		for _, idx := range uploadIndices {
			f := workFiles[idx]
			data, actualSHA, rerr := readRegularFileBounded(f.LocalPath, effMaxFile)
			if rerr != nil {
				return fileSyncOutcome{}, rerr
			}
			actualSize := int64(len(data))
			totalBytes += actualSize
			if totalBytes > MaxTotalFileSyncBytes {
				return fileSyncOutcome{}, fmt.Errorf("%w (total batch %d > %d bytes)", ErrFileTooLarge, totalBytes, MaxTotalFileSyncBytes)
			}

			if actualSHA != specs[idx].SHA256 || actualSize != specs[idx].Size {
				f.SHA256 = actualSHA
				f.Size = actualSize
				newRP := remoteFilePathFor(cleanDir, actualSHA, f.Name)
				specs[idx] = RemoteFileSpec{
					RemotePath: newRP,
					Size:       actualSize,
					SHA256:     actualSHA,
				}
				remotePaths[idx] = newRP
				changedPath = true
			}

			res, perr := fileSender.PushFile(ctx, cleanDir, effMaxFile, f, data)
			if perr != nil {
				return fileSyncOutcome{}, perr
			}
			uploadedFiles++
			uploadedBytes += res.Bytes
			remotePaths[idx] = res.RemotePath
			specs[idx].RemotePath = res.RemotePath
			specs[idx].Size = res.Bytes
			specs[idx].SHA256 = res.SHA256
		}
	}

	if changedPath {
		uriList = buildURIList(remotePaths)
		uriSHA = sha256Hex(uriList)
	}

	clipRes, err := fileSender.SetFilesClipboard(ctx, remotePaths, uriList)
	if err != nil {
		return fileSyncOutcome{}, err
	}

	if cache != nil {
		cache.RecordFiles(sender.Name(), clipRes.Display, uriSHA, specs, totalBytes)
	}
	return fileSyncOutcome{
		Display:       clipRes.Display,
		RemotePaths:   remotePaths,
		TotalBytes:    totalBytes,
		UploadedFiles: uploadedFiles,
		UploadedBytes: uploadedBytes,
		ReusedFiles:   reusedFiles,
		Deduplicated:  false,
	}, nil
}
