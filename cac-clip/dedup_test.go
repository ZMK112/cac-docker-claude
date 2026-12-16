package main

import (
	"context"
	"errors"
	"image/color"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

type dedupMockSender struct {
	name       string
	remoteSHA  string
	pushCount  int
	hasCount   int
	hasErr     error
	lastPushed []byte
}

func (s *dedupMockSender) Name() string {
	if s.name != "" {
		return s.name
	}
	return "ssh:cherny@10.0.0.2:2222"
}

func (s *dedupMockSender) Check(_ context.Context) (string, error) { return ":99", nil }
func (s *dedupMockSender) Close() error                            { return nil }

func (s *dedupMockSender) PushPNG(_ context.Context, pngData []byte) (PushResult, error) {
	s.pushCount++
	s.lastPushed = append([]byte(nil), pngData...)
	s.remoteSHA = sha256Hex(pngData)
	return PushResult{
		Display: ":99",
		Bytes:   len(pngData),
		SHA256:  s.remoteSHA,
	}, nil
}

func (s *dedupMockSender) HasPNG(_ context.Context, expectedSHA256 string) (string, bool, error) {
	s.hasCount++
	if s.hasErr != nil {
		return "", false, s.hasErr
	}
	return ":99", s.remoteSHA != "" && s.remoteSHA == strings.ToLower(expectedSHA256), nil
}

func TestSyncPNGWithDedup_SkipsDuplicateAndRecoversOnRemoteChange(t *testing.T) {
	sender := &dedupMockSender{}
	cache := newMemoryDedupCache()
	noisy := makeTestNoisyPNG(180, 180)
	opts := cliOptions{
		maxBytes:          MaxImageBytes,
		compressThreshold: 1024, // forces compression on first push
	}

	// 1. First push of a new image: 0 HasPNG round-trips, compresses & uploads once.
	r1 := daemonCompressAndPushPNGWithDedup(context.Background(), sender, opts, noisy, false, false, cache, time.Now())
	if !strings.HasPrefix(r1, "OK ") || strings.Contains(r1, "cached=true") {
		t.Fatalf("unexpected first push reply: %q", r1)
	}
	if sender.pushCount != 1 || sender.hasCount != 0 {
		t.Fatalf("expected pushCount=1 hasCount=0 on first push, got push=%d has=%d", sender.pushCount, sender.hasCount)
	}
	compressedBytes := len(sender.lastPushed)
	if compressedBytes == 0 || compressedBytes >= len(noisy) {
		t.Fatalf("expected first push to compress image, got %d vs %d", compressedBytes, len(noisy))
	}

	// 2. Second push of identical raw image: verifies remote via HasPNG (HIT) and skips upload.
	r2 := daemonCompressAndPushPNGWithDedup(context.Background(), sender, opts, noisy, false, false, cache, time.Now())
	if !strings.HasPrefix(r2, "OK ") || !strings.Contains(r2, "cached=true") {
		t.Fatalf("expected cached=true OK reply on duplicate push, got %q", r2)
	}
	if sender.pushCount != 1 || sender.hasCount != 1 {
		t.Fatalf("expected no re-upload on duplicate push, got push=%d has=%d", sender.pushCount, sender.hasCount)
	}

	// 3. Exact compressed bytes sent via push-png-exact also hit dedup without re-uploading.
	exactOpts := opts
	exactOpts.compressThreshold = 0
	r3 := daemonCompressAndPushPNGWithDedup(context.Background(), sender, exactOpts, sender.lastPushed, true, false, cache, time.Now())
	if !strings.HasPrefix(r3, "OK ") || !strings.Contains(r3, "cached=true") {
		t.Fatalf("expected cached=true on exact compressed bytes duplicate, got %q", r3)
	}
	if sender.pushCount != 1 || sender.hasCount != 2 {
		t.Fatalf("expected no re-upload on exact duplicate, got push=%d has=%d", sender.pushCount, sender.hasCount)
	}

	// 4. Remote clipboard cleared/overwritten (e.g. xsel -b -c or Xvfb restart): HasPNG MISS -> seamlessly re-uploads.
	sender.remoteSHA = ""
	r4 := daemonCompressAndPushPNGWithDedup(context.Background(), sender, opts, noisy, false, false, cache, time.Now())
	if !strings.HasPrefix(r4, "OK ") || strings.Contains(r4, "cached=true") {
		t.Fatalf("expected real upload after remote clipboard clear, got %q", r4)
	}
	if sender.pushCount != 2 || sender.hasCount != 3 {
		t.Fatalf("expected pushCount=2 hasCount=3 after remote MISS, got push=%d has=%d", sender.pushCount, sender.hasCount)
	}

	// 5. Explicit force=true bypasses cache and HasPNG, always uploading.
	r5 := daemonCompressAndPushPNGWithDedup(context.Background(), sender, opts, noisy, false, true, cache, time.Now())
	if !strings.HasPrefix(r5, "OK ") || strings.Contains(r5, "cached=true") {
		t.Fatalf("expected non-cached OK on force push, got %q", r5)
	}
	if sender.pushCount != 3 || sender.hasCount != 3 {
		t.Fatalf("expected force push to skip HasPNG and upload, got push=%d has=%d", sender.pushCount, sender.hasCount)
	}

	// 6. Changing compressThreshold invalidates raw match so new quality/size is uploaded.
	optsHigher := opts
	optsHigher.compressThreshold = 0
	r6 := daemonCompressAndPushPNGWithDedup(context.Background(), sender, optsHigher, noisy, false, false, cache, time.Now())
	if !strings.HasPrefix(r6, "OK ") || strings.Contains(r6, "cached=true") {
		t.Fatalf("expected upload when compressThreshold changed, got %q", r6)
	}
	if sender.pushCount != 4 || sender.hasCount != 3 {
		t.Fatalf("expected pushCount=4 hasCount=3 on threshold change, got push=%d has=%d", sender.pushCount, sender.hasCount)
	}

	// 7. HasPNG transient error fails open to normal PushPNG instead of aborting push.
	sender.hasErr = errors.New("probe error")
	r7 := daemonCompressAndPushPNGWithDedup(context.Background(), sender, optsHigher, noisy, false, false, cache, time.Now())
	if !strings.HasPrefix(r7, "OK ") || strings.Contains(r7, "cached=true") {
		t.Fatalf("expected fail-open upload on HasPNG error, got %q", r7)
	}
	if sender.pushCount != 5 || sender.hasCount != 4 {
		t.Fatalf("expected pushCount=5 hasCount=4 after HasPNG error fallback, got push=%d has=%d", sender.pushCount, sender.hasCount)
	}
}

func TestDedupCacheDiskPersistenceAcrossInvocations(t *testing.T) {
	cachePath := filepath.Join(t.TempDir(), "last-sync.json")
	img := makeTestPNG(16, 16, color.RGBA{R: 50, G: 120, B: 210, A: 255})
	sender := &dedupMockSender{name: "docker:boris-main"}

	cache1 := loadDedupCache(cachePath)
	out1, err := syncPNGWithDedup(context.Background(), sender, img, false, DefaultCompressThresholdBytes, MaxImageBytes, false, cache1)
	if err != nil || out1.Deduplicated {
		t.Fatalf("first invocation unexpected result: out=%+v err=%v", out1, err)
	}
	st, err := os.Stat(cachePath)
	if err != nil {
		t.Fatalf("expected dedup cache file to be written: %v", err)
	}
	if runtime.GOOS != "windows" && st.Mode().Perm()&0077 != 0 {
		t.Fatalf("expected 0600 permissions on dedup cache file, got %o", st.Mode().Perm())
	}

	// Simulate a second standalone `cac-clip push` process reloading the cache file.
	cache2 := loadDedupCache(cachePath)
	out2, err := syncPNGWithDedup(context.Background(), sender, img, false, DefaultCompressThresholdBytes, MaxImageBytes, false, cache2)
	if err != nil || !out2.Deduplicated {
		t.Fatalf("second invocation should hit disk cache + remote HasPNG, got out=%+v err=%v", out2, err)
	}
	if sender.pushCount != 1 || sender.hasCount != 1 {
		t.Fatalf("expected pushCount=1 hasCount=1 across processes, got push=%d has=%d", sender.pushCount, sender.hasCount)
	}
}

func TestParseRemoteHasPNGLineAndScript(t *testing.T) {
	sha := strings.Repeat("a", 64)
	script, err := BuildRemoteHasPNGScript(":99", sha)
	if err != nil {
		t.Fatalf("BuildRemoteHasPNGScript: %v", err)
	}
	if !strings.Contains(script, "TARGETS") || !strings.Contains(script, sha) {
		t.Fatalf("unexpected HasPNG script content")
	}
	if _, err := BuildRemoteHasPNGScript(":99", "not-a-sha"); err == nil {
		t.Fatalf("expected invalid SHA error")
	}

	disp, hit, err := parseRemoteHasPNGLine("HIT :99 "+sha+"\n", sha)
	if err != nil || !hit || disp != ":99" {
		t.Fatalf("expected HIT :99, got disp=%q hit=%v err=%v", disp, hit, err)
	}
	disp, hit, err = parseRemoteHasPNGLine("MISS :99\n", sha)
	if err != nil || hit || disp != ":99" {
		t.Fatalf("expected MISS :99, got disp=%q hit=%v err=%v", disp, hit, err)
	}
	_, hit, err = parseRemoteHasPNGLine("HIT :99 "+strings.Repeat("b", 64)+"\n", sha)
	if err != nil || hit {
		t.Fatalf("expected mismatched SHA HIT to return hit=false, got hit=%v err=%v", hit, err)
	}
}

type splitTimeoutMockSender struct {
	dedupMockSender
	connectHadDeadline bool
	probeTimeout       time.Duration
}

func (s *splitTimeoutMockSender) HasPNGWithTimeout(connectCtx context.Context, probeTimeout time.Duration, expectedSHA256 string) (string, bool, error) {
	_, s.connectHadDeadline = connectCtx.Deadline()
	s.probeTimeout = probeTimeout
	return s.HasPNG(connectCtx, expectedSHA256)
}

func TestSyncPNGWithDedup_UsesSplitTimeoutForInteractiveSSH(t *testing.T) {
	img := makeTestPNG(8, 8, color.RGBA{R: 50, G: 100, B: 150, A: 255})
	sender := &splitTimeoutMockSender{}
	cache := loadDedupCache(filepath.Join(t.TempDir(), "last-sync.json"))

	// Populate cache on first push.
	if _, err := syncPNGWithDedup(context.Background(), sender, img, false, DefaultCompressThresholdBytes, MaxImageBytes, false, cache); err != nil {
		t.Fatalf("first push failed: %v", err)
	}
	// Second push with deadline-free outer connectCtx (interactive push mode):
	// SplitTimeoutClipboardChecker must receive the outer ctx without a premature 10s cutoff.
	out, err := syncPNGWithDedup(context.Background(), sender, img, false, DefaultCompressThresholdBytes, MaxImageBytes, false, cache)
	if err != nil || !out.Deduplicated {
		t.Fatalf("expected deduplicated hit, got out=%+v err=%v", out, err)
	}
	if sender.connectHadDeadline {
		t.Fatalf("expected outer connectCtx without deadline during interactive auth phase")
	}
	if sender.probeTimeout != remoteVerifyCutoff {
		t.Fatalf("expected probeTimeout=%v, got %v", remoteVerifyCutoff, sender.probeTimeout)
	}
}

func TestSyncPNGWithDedup_AbortsOnFatalConnectErrorWithoutRedial(t *testing.T) {
	img := makeTestPNG(8, 8, color.RGBA{R: 20, G: 80, B: 140, A: 255})
	sender := &splitTimeoutMockSender{}
	cache := newMemoryDedupCache()

	if _, err := syncPNGWithDedup(context.Background(), sender, img, false, DefaultCompressThresholdBytes, MaxImageBytes, false, cache); err != nil {
		t.Fatalf("first push failed: %v", err)
	}
	sender.hasErr = &fatalConnectError{err: errors.New("dial tcp 10.0.0.2:2222: i/o timeout")}
	_, err := syncPNGWithDedup(context.Background(), sender, img, false, DefaultCompressThresholdBytes, MaxImageBytes, false, cache)
	if err == nil || !strings.Contains(err.Error(), "i/o timeout") {
		t.Fatalf("expected fatal connect error to propagate, got %v", err)
	}
	if sender.pushCount != 1 {
		t.Fatalf("expected PushPNG not to redial after fatal HasPNG connect error, got pushCount=%d", sender.pushCount)
	}
}

func TestSyncPNGWithDedup_CompressesRawImageExceedingWireMaxBytes(t *testing.T) {
	noisy := makeTestNoisyPNG(240, 240)
	if len(noisy) < 40000 {
		t.Fatalf("expected noisy test PNG >= 40KB, got %d", len(noisy))
	}
	// Wire maxBytes is smaller than raw PNG, but adaptive compression can shrink it below maxBytes.
	wireMax := len(noisy) - 10000
	sender := &dedupMockSender{}
	cache := newMemoryDedupCache()
	out, err := syncPNGWithDedup(context.Background(), sender, noisy, true, 16*1024, wireMax, false, cache)
	if err != nil {
		t.Fatalf("expected adaptive compression to shrink raw PNG below wire maxBytes=%d (raw=%d): %v", wireMax, len(noisy), err)
	}
	if out.Result.Bytes > wireMax {
		t.Fatalf("expected compressed output <= %d, got %d", wireMax, out.Result.Bytes)
	}
}

func TestSyncPNGWithDedup_FatalConnectErrorAfterCompressionAbortsWithoutSecondDial(t *testing.T) {
	noisy := makeTestNoisyPNG(160, 160)
	cache := newMemoryDedupCache()

	// Pre-populate cache with the compressed output hash of noisy under a DIFFERENT raw hash
	// so raw lookup misses, compression runs, and then compressed-hash lookup triggers HasPNG.
	probeSender := &dedupMockSender{}
	firstOut, err := syncPNGWithDedup(context.Background(), probeSender, noisy, false, 1024, MaxImageBytes, false, cache)
	if err != nil {
		t.Fatalf("seed push failed: %v", err)
	}
	// Overwrite rawHash in cache so raw lookup misses while compressedSHA still matches.
	rec, ok := cache.Lookup(probeSender.Name(), sha256Hex(noisy), 1024)
	if !ok {
		t.Fatal("expected seeded dedup record")
	}
	cache.Record(dedupRecord{
		Target:            probeSender.Name(),
		RawSHA256:         "0000000000000000000000000000000000000000000000000000000000000000",
		SentSHA256:        firstOut.Result.SHA256,
		CompressThreshold: 1024,
		Display:           rec.Display,
		SentBytes:         rec.SentBytes,
		UpdatedAtUnix:     time.Now().Unix(),
	})

	// Now HasPNG fails with fatalConnectError -> syncPNGWithDedup must abort immediately without PushPNG.
	deadSender := &dedupMockSender{
		name:   probeSender.Name(),
		hasErr: &fatalConnectError{err: errors.New("connection refused")},
	}
	_, err = syncPNGWithDedup(context.Background(), deadSender, noisy, false, 1024, MaxImageBytes, false, cache)
	if err == nil || !isFatalConnectError(err) {
		t.Fatalf("expected fatalConnectError from post-compression verify, got: %v", err)
	}
	if deadSender.hasCount != 1 || deadSender.pushCount != 0 {
		t.Fatalf("expected exactly 1 HasPNG and 0 PushPNG on fatalConnectError, got has=%d push=%d", deadSender.hasCount, deadSender.pushCount)
	}
}
