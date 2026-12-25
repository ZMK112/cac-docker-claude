package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"image/color"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

type mockMacPasteboard struct {
	mu                 sync.Mutex
	session            MacSessionStatus
	changeCount        int64
	hasChangeCount     bool
	textWrites         []string
	pngWrites          [][]byte
	fileWrites         [][]string
	failWrite          bool
	failAfterClear     bool
	writeHook          func()
	sessionCheckCount  int
	failOnSessionCheck int // if >0, return unavailable on that check call number
}

func newMockMacPasteboard() *mockMacPasteboard {
	return &mockMacPasteboard{
		session: MacSessionStatus{
			Available: true,
			Path:      "agent",
			Reason:    "ok",
		},
		changeCount:    10,
		hasChangeCount: true,
	}
}

func (m *mockMacPasteboard) CheckSession() MacSessionStatus {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.sessionCheckCount++
	if m.failOnSessionCheck > 0 && m.sessionCheckCount == m.failOnSessionCheck {
		return MacSessionStatus{Available: false, Path: m.session.Path, Reason: "locked", Hint: "unlock screen"}
	}
	return m.session
}

func (m *mockMacPasteboard) CurrentChangeCount() (int64, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.changeCount, m.hasChangeCount
}

func (m *mockMacPasteboard) WriteText(text string) (int64, bool, error) {
	m.mu.Lock()
	hook := m.writeHook
	fail := m.failWrite
	cleared := m.failAfterClear
	m.mu.Unlock()
	if hook != nil {
		hook()
	}
	if fail {
		return 0, cleared, errors.New("mock write failure")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.changeCount++
	m.textWrites = append(m.textWrites, text)
	return m.changeCount, true, nil
}

func (m *mockMacPasteboard) WritePNG(pngData []byte) (int64, bool, error) {
	m.mu.Lock()
	fail := m.failWrite
	cleared := m.failAfterClear
	m.mu.Unlock()
	if fail {
		return 0, cleared, errors.New("mock png write failure")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.changeCount++
	cp := append([]byte(nil), pngData...)
	m.pngWrites = append(m.pngWrites, cp)
	return m.changeCount, true, nil
}

func (m *mockMacPasteboard) WriteFiles(absPaths []string) (int64, bool, error) {
	m.mu.Lock()
	hook := m.writeHook
	fail := m.failWrite
	cleared := m.failAfterClear
	m.mu.Unlock()
	if hook != nil {
		hook()
	}
	if fail {
		return 0, cleared, errors.New("mock files write failure")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.changeCount++
	cp := append([]string(nil), absPaths...)
	m.fileWrites = append(m.fileWrites, cp)
	return m.changeCount, true, nil
}

func invokeEngine(t *testing.T, eng *macReceiverEngine, hdr MacRequestHeader, payload []byte) MacReceipt {
	t.Helper()
	frame, err := encodeMacFrameHeader(hdr, MaxMacHeaderBytes)
	if err != nil {
		t.Fatalf("encode header: %v", err)
	}
	var in bytes.Buffer
	in.Write(frame)
	in.Write(payload)
	var out bytes.Buffer
	if err := eng.HandleStream(&in, &out); err != nil {
		t.Fatalf("HandleStream: %v", err)
	}
	rec, err := readMacReceiptBytes(out.Bytes())
	if err != nil {
		t.Fatalf("readMacReceiptBytes: %v", err)
	}
	return rec
}

func TestMacReceiverHelloTextAndImage(t *testing.T) {
	inbox := filepath.Join(t.TempDir(), "inbox")
	pb := newMockMacPasteboard()
	var logs []string
	var logMu sync.Mutex
	eng := newMacReceiverEngine(macReceiverConfig{
		InboxDir:    inbox,
		Limits:      DefaultMacLimits(),
		Platform:    "darwin",
		Arch:        "arm64",
		Version:     "0.2.47",
		SessionPath: "agent",
		Backend:     pb,
		LogFn: func(s string) {
			logMu.Lock()
			logs = append(logs, s)
			logMu.Unlock()
		},
	})

	// 1. Hello reports capabilities without mutating clipboard.
	hRec := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "hello",
		ClientVersion:   "0.2.47",
	}, nil)
	if !hRec.OK || hRec.Platform != "darwin" || hRec.SessionState != "available" || hRec.SessionPath != "agent" {
		t.Fatalf("unexpected hello receipt: %+v", hRec)
	}
	if len(pb.textWrites) != 0 || len(pb.pngWrites) != 0 || len(pb.fileWrites) != 0 {
		t.Fatalf("hello must not write to pasteboard")
	}

	// 2. Text commit with CJK, Emoji, newlines, and leading/trailing spaces.
	secretText := "  SUPER_SECRET_TEXT_42 中日文 🎉\n\t第二行  "
	reqID1 := "11111111111111111111111111111111"
	tRec := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       reqID1,
		Kind:            "text",
		Size:            int64(len(secretText)),
		SHA256:          sha256Hex([]byte(secretText)),
	}, []byte(secretText))
	if !tRec.OK || !tRec.Committed || tRec.VerifiedBytes != int64(len(secretText)) || tRec.Count != 1 {
		t.Fatalf("unexpected text receipt: %+v", tRec)
	}
	if len(pb.textWrites) != 1 || pb.textWrites[0] != secretText {
		t.Fatalf("pasteboard text = %#v, want [%q]", pb.textWrites, secretText)
	}

	// 3. Replaying same request_id returns duplicate=true without double-writing.
	dupRec := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       reqID1,
		Kind:            "text",
		Size:            int64(len(secretText)),
		SHA256:          sha256Hex([]byte(secretText)),
	}, []byte(secretText))
	if !dupRec.OK || !dupRec.Duplicate || len(pb.textWrites) != 1 {
		t.Fatalf("expected duplicate detection without re-write, got %+v writes=%d", dupRec, len(pb.textWrites))
	}

	// 4. Different request_id with IDENTICAL content MUST write again.
	reqID2 := "22222222222222222222222222222222"
	againRec := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       reqID2,
		Kind:            "text",
		Size:            int64(len(secretText)),
		SHA256:          sha256Hex([]byte(secretText)),
	}, []byte(secretText))
	if !againRec.OK || againRec.Duplicate || len(pb.textWrites) != 2 {
		t.Fatalf("expected new request_id to re-write pasteboard, got %+v writes=%d", againRec, len(pb.textWrites))
	}

	// 5. Bad SHA-256 fails before touching pasteboard.
	badRec := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       "33333333333333333333333333333333",
		Kind:            "text",
		Size:            5,
		SHA256:          strings.Repeat("0", 64),
	}, []byte("hello"))
	if badRec.OK || badRec.Code != MacErrIntegrityFailed || len(pb.textWrites) != 2 {
		t.Fatalf("expected INTEGRITY_FAILED without clipboard change, got %+v", badRec)
	}

	// 6. PNG image commit.
	pngBytes := makeTestPNG(6, 6, color.RGBA{R: 100, G: 200, B: 50, A: 128})
	imgRec := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       "44444444444444444444444444444444",
		Kind:            "image",
		Mime:            "image/png",
		Size:            int64(len(pngBytes)),
		SHA256:          sha256Hex(pngBytes),
	}, pngBytes)
	if !imgRec.OK || !imgRec.Committed || len(pb.pngWrites) != 1 || !bytes.Equal(pb.pngWrites[0], pngBytes) {
		t.Fatalf("unexpected PNG commit: %+v", imgRec)
	}

	// 7. Pasteboard write failure after clear reports clipboard_cleared=true.
	pb.failWrite = true
	pb.failAfterClear = true
	failRec := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       "55555555555555555555555555555555",
		Kind:            "text",
		Size:            2,
		SHA256:          sha256Hex([]byte("hi")),
	}, []byte("hi"))
	if failRec.OK || failRec.Code != MacErrClipboardWriteFailed || !failRec.ClipboardCleared {
		t.Fatalf("expected CLIPBOARD_WRITE_FAILED with clipboard_cleared=true, got %+v", failRec)
	}
	pb.failWrite = false

	// 8. Privacy check: logs must NEVER contain payload text or full SHA-256.
	joinedLogs := strings.Join(logs, "\n")
	if strings.Contains(joinedLogs, "SUPER_SECRET_TEXT_42") || strings.Contains(joinedLogs, sha256Hex([]byte(secretText))) {
		t.Fatalf("privacy violation: sensitive data leaked into receiver logs: %s", joinedLogs)
	}
}

func TestMacReceiverFilesPrepareCacheIsolationCollisionsAndSessionCheck(t *testing.T) {
	inbox := filepath.Join(t.TempDir(), "inbox")
	pb := newMockMacPasteboard()
	var logs []string
	eng := newMacReceiverEngine(macReceiverConfig{
		InboxDir:    inbox,
		Limits:      DefaultMacLimits(),
		Platform:    "darwin",
		Arch:        "arm64",
		Version:     "0.2.47",
		SessionPath: "agent",
		Backend:     pb,
		LogFn: func(s string) {
			logs = append(logs, s)
		},
	})

	dataA := []byte("file-A-payload-bytes")
	dataB := []byte("file-B-payload-bytes-longer")
	dataC := []byte("file-C-payload-bytes")

	manifest1 := []MacFileManifestItem{
		{Index: 0, Name: "SecretDoc.pdf", Size: int64(len(dataA)), SHA256: sha256Hex(dataA)},
		{Index: 1, Name: "secretdoc.pdf", Size: int64(len(dataB)), SHA256: sha256Hex(dataB)},
		{Index: 2, Name: "か\u3099.txt", Size: int64(len(dataC)), SHA256: sha256Hex(dataC)},
		{Index: 3, Name: "が.txt", Size: int64(len(dataC)), SHA256: sha256Hex(dataC)},
	}

	// Step 1: prepare batch 1 (all 4 missing).
	req1 := "aaaa1111111111111111111111111111"
	prep1 := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "prepare",
		RequestID:       req1,
		Kind:            "files",
		Files:           manifest1,
	}, nil)
	if !prep1.OK || !slices.Equal(prep1.MissingIndices, []int{0, 1, 2, 3}) || prep1.BatchID == "" {
		t.Fatalf("unexpected prep1: %+v", prep1)
	}

	// Commit batch 1.
	var stream1 bytes.Buffer
	stream1.Write(dataA)
	stream1.Write(dataB)
	stream1.Write(dataC)
	stream1.Write(dataC)
	com1 := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       req1,
		Kind:            "files",
		BatchID:         prep1.BatchID,
		Files:           manifest1,
		StreamIndices:   []int{0, 1, 2, 3},
	}, stream1.Bytes())
	if !com1.OK || !com1.Committed || com1.Count != 4 || com1.UploadedCount != 4 || com1.ReusedCount != 0 {
		t.Fatalf("unexpected com1: %+v", com1)
	}
	if len(pb.fileWrites) != 1 || len(pb.fileWrites[0]) != 4 {
		t.Fatalf("unexpected pasteboard fileWrites: %#v", pb.fileWrites)
	}

	// Verify unique non-colliding filenames & exact contents & 0600 perms.
	paths1 := pb.fileWrites[0]
	if filepath.Base(paths1[0]) != "SecretDoc.pdf" || filepath.Base(paths1[1]) != "secretdoc (2).pdf" {
		t.Fatalf("expected case-collision suffixing, got %q and %q", filepath.Base(paths1[0]), filepath.Base(paths1[1]))
	}
	if filepath.Base(paths1[2]) != "か\u3099.txt" || filepath.Base(paths1[3]) != "が (2).txt" {
		t.Fatalf("expected Unicode NFD/NFC collision suffixing, got %q and %q", filepath.Base(paths1[2]), filepath.Base(paths1[3]))
	}
	for i, want := range [][]byte{dataA, dataB, dataC, dataC} {
		got, err := os.ReadFile(paths1[i])
		if err != nil || !bytes.Equal(got, want) {
			t.Fatalf("file %d content mismatch: err=%v", i, err)
		}
		fi, _ := os.Stat(paths1[i])
		if fi.Mode().Perm() != 0600 {
			t.Fatalf("file %d perm = %o, want 0600", i, fi.Mode().Perm())
		}
	}

	// Step 2: Partial cache hit (dataA cached, dataD new) + verify Finder edit isolation.
	dataD := []byte("brand-new-file-D")
	manifest2 := []MacFileManifestItem{
		{Index: 0, Name: "SecretDoc.pdf", Size: int64(len(dataA)), SHA256: sha256Hex(dataA)},
		{Index: 1, Name: "new.txt", Size: int64(len(dataD)), SHA256: sha256Hex(dataD)},
	}
	req2 := "bbbb2222222222222222222222222222"
	prep2 := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "prepare",
		RequestID:       req2,
		Kind:            "files",
		Files:           manifest2,
	}, nil)
	if !prep2.OK || !slices.Equal(prep2.MissingIndices, []int{1}) {
		t.Fatalf("expected partial cache hit (missing=[1]), got %+v", prep2)
	}
	com2 := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       req2,
		Kind:            "files",
		BatchID:         prep2.BatchID,
		Files:           manifest2,
		StreamIndices:   []int{1},
	}, dataD)
	if !com2.OK || !com2.Committed || com2.ReusedCount != 1 || com2.UploadedCount != 1 {
		t.Fatalf("unexpected com2: %+v", com2)
	}
	paths2 := pb.fileWrites[1]
	// Mutating batch 1's file in Finder must NOT affect batch 2's isolated copy!
	if err := os.WriteFile(paths1[0], []byte("TAMPERED_IN_FINDER!!"), 0600); err != nil {
		t.Fatalf("tamper batch 1: %v", err)
	}
	got2A, _ := os.ReadFile(paths2[0])
	if !bytes.Equal(got2A, dataA) {
		t.Fatalf("batch 2 copy was polluted by editing batch 1!")
	}

	// Now tamper batch 2's copy too -> next prepare MUST verify full SHA-256 and report index 0 as MISSING!
	if err := os.WriteFile(paths2[0], []byte("TAMPERED_BATCH_2!!!!"), 0600); err != nil {
		t.Fatalf("tamper batch 2: %v", err)
	}
	req3 := "cccc3333333333333333333333333333"
	prep3 := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "prepare",
		RequestID:       req3,
		Kind:            "files",
		Files:           []MacFileManifestItem{manifest2[0]},
	}, nil)
	if !prep3.OK || !slices.Equal(prep3.MissingIndices, []int{0}) {
		t.Fatalf("expected tampered cache files to trigger cache miss, got %+v", prep3)
	}

	// Step 3: 100% cache hit (dataD is intact in batch 2) -> commit still writes pasteboard!
	req4 := "dddd4444444444444444444444444444"
	prep4 := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "prepare",
		RequestID:       req4,
		Kind:            "files",
		Files:           []MacFileManifestItem{{Index: 0, Name: "new.txt", Size: int64(len(dataD)), SHA256: sha256Hex(dataD)}},
	}, nil)
	if !prep4.OK || len(prep4.MissingIndices) != 0 {
		t.Fatalf("expected full cache hit, got %+v", prep4)
	}
	com4 := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       req4,
		Kind:            "files",
		BatchID:         prep4.BatchID,
		Files:           []MacFileManifestItem{{Index: 0, Name: "new.txt", Size: int64(len(dataD)), SHA256: sha256Hex(dataD)}},
		StreamIndices:   nil,
	}, nil)
	if !com4.OK || !com4.Committed || com4.ReusedCount != 1 || com4.UploadedCount != 0 || len(pb.fileWrites) != 3 {
		t.Fatalf("expected full-cache commit to still rewrite pasteboard, got %+v writes=%d", com4, len(pb.fileWrites))
	}

	// Step 4: Force bypasses cache even when dataD is cached.
	prepForce := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "prepare",
		RequestID:       "eeee5555555555555555555555555555",
		Kind:            "files",
		Force:           true,
		Files:           []MacFileManifestItem{{Index: 0, Name: "new.txt", Size: int64(len(dataD)), SHA256: sha256Hex(dataD)}},
	}, nil)
	if !prepForce.OK || !slices.Equal(prepForce.MissingIndices, []int{0}) {
		t.Fatalf("expected --force prepare to report all indices missing, got %+v", prepForce)
	}

	// Step 5: Session locks AFTER files staged -> returns SESSION_UNAVAILABLE, cleans batch dir, leaves pasteboard untouched.
	pb.mu.Lock()
	pb.sessionCheckCount = 0
	pb.failOnSessionCheck = 2 // 1st check passes on commit entry, 2nd check fails right before WriteFiles
	pb.mu.Unlock()
	writesBefore := len(pb.fileWrites)
	lockRec := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       "ffff6666666666666666666666666666",
		Kind:            "files",
		Files:           []MacFileManifestItem{{Index: 0, Name: "late.txt", Size: 4, SHA256: sha256Hex([]byte("late"))}},
		StreamIndices:   []int{0},
	}, []byte("late"))
	if lockRec.OK || lockRec.Code != MacErrSessionUnavailable || len(pb.fileWrites) != writesBefore {
		t.Fatalf("expected SESSION_UNAVAILABLE without pasteboard write, got %+v", lockRec)
	}

	// Privacy: filenames & paths must NOT appear in logs.
	joinedLogs := strings.Join(logs, "\n")
	if strings.Contains(joinedLogs, "SecretDoc.pdf") || strings.Contains(joinedLogs, inbox) {
		t.Fatalf("privacy violation: filename or path leaked into logs: %s", joinedLogs)
	}
}

func TestMacReceiverConcurrencyBusyAndGCQuota(t *testing.T) {
	inbox := filepath.Join(t.TempDir(), "inbox")
	pb := newMockMacPasteboard()
	now := time.Date(2026, 12, 25, 12, 0, 0, 0, time.UTC)
	var nowMu sync.Mutex

	eng := newMacReceiverEngine(macReceiverConfig{
		InboxDir:   inbox,
		Limits:     DefaultMacLimits(),
		Retention:  24 * time.Hour,
		QuotaBytes: 1000, // tight 1000-byte quota for deterministic GC & QUOTA_EXCEEDED tests
		Platform:   "darwin",
		Arch:       "arm64",
		Version:    "0.2.47",
		Backend:    pb,
		NowFn: func() time.Time {
			nowMu.Lock()
			defer nowMu.Unlock()
			return now
		},
	})

	// 1. Concurrent commit serialization -> second caller gets BUSY immediately.
	started := make(chan struct{})
	release := make(chan struct{})
	pb.writeHook = func() {
		select {
		case started <- struct{}{}:
		default:
		}
		<-release
	}

	var wg sync.WaitGroup
	wg.Add(1)
	var recA MacReceipt
	go func() {
		defer wg.Done()
		recA = invokeEngine(t, eng, MacRequestHeader{
			ProtocolVersion: 1,
			Op:              "commit",
			RequestID:       "aaaa0000000000000000000000000001",
			Kind:            "text",
			Size:            3,
			SHA256:          sha256Hex([]byte("one")),
		}, []byte("one"))
	}()
	<-started

	recB := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       "bbbb0000000000000000000000000002",
		Kind:            "text",
		Size:            3,
		SHA256:          sha256Hex([]byte("two")),
	}, []byte("two"))
	close(release)
	wg.Wait()
	pb.writeHook = nil

	if !recA.OK || !recA.Committed {
		t.Fatalf("expected first commit to succeed, got %+v", recA)
	}
	if recB.OK || recB.Code != MacErrBusy {
		t.Fatalf("expected concurrent second commit to get BUSY, got %+v", recB)
	}

	// 2. Quota protection: commit a 600-byte batch (becomes current_batch_id).
	blob600 := bytes.Repeat([]byte("A"), 600)
	c1 := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       "cccc0000000000000000000000000001",
		Kind:            "files",
		Files:           []MacFileManifestItem{{Index: 0, Name: "a.bin", Size: 600, SHA256: sha256Hex(blob600)}},
		StreamIndices:   []int{0},
	}, blob600)
	if !c1.OK {
		t.Fatalf("commit 600B batch failed: %+v", c1)
	}

	// While pasteboard still points to c1 (changeCount unchanged), pushing another 600B exceeds 1000B quota
	// AND cannot evict active c1 -> must return QUOTA_EXCEEDED!
	blob600b := bytes.Repeat([]byte("B"), 600)
	c2 := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       "cccc0000000000000000000000000002",
		Kind:            "files",
		Files:           []MacFileManifestItem{{Index: 0, Name: "b.bin", Size: 600, SHA256: sha256Hex(blob600b)}},
		StreamIndices:   []int{0},
	}, blob600b)
	if c2.OK || c2.Code != MacErrQuotaExceeded {
		t.Fatalf("expected QUOTA_EXCEEDED while active batch is protected, got %+v", c2)
	}
	// Verify c1 directory still intact!
	if _, err := os.Stat(filepath.Join(inbox, c1.BatchID, "a.bin")); err != nil {
		t.Fatalf("active batch was unexpectedly deleted: %v", err)
	}

	// Even when pasteboard changeCount cannot be read (hasChangeCount=false), retain most recent batch!
	pb.mu.Lock()
	pb.hasChangeCount = false
	pb.mu.Unlock()
	c2b := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       "cccc0000000000000000000000000003",
		Kind:            "files",
		Files:           []MacFileManifestItem{{Index: 0, Name: "b.bin", Size: 600, SHA256: sha256Hex(blob600b)}},
		StreamIndices:   []int{0},
	}, blob600b)
	if c2b.OK || c2b.Code != MacErrQuotaExceeded {
		t.Fatalf("expected QUOTA_EXCEEDED when changeCount unreadable (must retain most recent batch), got %+v", c2b)
	}

	// Once user copies something else on Mac (changeCount increments), c1 is confirmed unreferenced -> GC reclaims it!
	pb.mu.Lock()
	pb.hasChangeCount = true
	pb.changeCount++
	pb.mu.Unlock()
	nowMu.Lock()
	now = now.Add(25 * time.Hour)
	nowMu.Unlock()

	c3 := invokeEngine(t, eng, MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       "cccc0000000000000000000000000004",
		Kind:            "files",
		Files:           []MacFileManifestItem{{Index: 0, Name: "b.bin", Size: 600, SHA256: sha256Hex(blob600b)}},
		StreamIndices:   []int{0},
	}, blob600b)
	if !c3.OK || !c3.Committed {
		t.Fatalf("expected expired unreferenced batch to be reclaimed, got %+v", c3)
	}
	if _, err := os.Stat(filepath.Join(inbox, c1.BatchID)); !os.IsNotExist(err) {
		t.Fatalf("expected expired batch %s to be deleted", c1.BatchID)
	}
}

func TestMacReceiverSocketServerAndForwarder(t *testing.T) {
	shortDir, err := os.MkdirTemp("/tmp", "ccmacsock")
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(shortDir) })

	inbox := filepath.Join(shortDir, "inbox")
	sockPath := filepath.Join(shortDir, "sub", "receiver.sock")
	pb := newMockMacPasteboard()
	eng := newMacReceiverEngine(macReceiverConfig{
		InboxDir:    inbox,
		Limits:      DefaultMacLimits(),
		Platform:    "darwin",
		Arch:        "arm64",
		Version:     "0.2.47",
		SessionPath: "agent",
		Backend:     pb,
	})

	ctx, cancel := context.WithCancel(context.Background())
	errCh := make(chan error, 1)
	go func() {
		errCh <- serveMacReceiverSocket(ctx, sockPath, eng)
	}()

	// Wait for socket to appear.
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Lstat(sockPath); err == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}

	dirInfo, err := os.Stat(filepath.Dir(sockPath))
	if err != nil || dirInfo.Mode().Perm() != 0700 {
		t.Fatalf("expected socket parent dir perm 0700, got %v err=%v", dirInfo, err)
	}
	sockInfo, err := os.Lstat(sockPath)
	if err != nil || sockInfo.Mode().Perm() != 0600 {
		t.Fatalf("expected socket perm 0600, got %v err=%v", sockInfo, err)
	}

	// Forward a framed commit over the Path B Unix socket.
	msg := "hello via Path B agent socket"
	hdrFrame, _ := encodeMacFrameHeader(MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       "99990000000000000000000000000001",
		Kind:            "text",
		Size:            int64(len(msg)),
		SHA256:          sha256Hex([]byte(msg)),
	}, MaxMacHeaderBytes)
	var out bytes.Buffer
	forwarded, err := forwardMacStreamToSocket(sockPath, io.MultiReader(bytes.NewReader(hdrFrame), strings.NewReader(msg)), &out)
	if !forwarded || err != nil {
		t.Fatalf("forwardMacStreamToSocket failed: forwarded=%v err=%v", forwarded, err)
	}
	rec, err := readMacReceiptBytes(out.Bytes())
	if err != nil || !rec.OK || !rec.Committed {
		t.Fatalf("unexpected forwarded receipt: %+v err=%v", rec, err)
	}
	if len(pb.textWrites) != 1 || pb.textWrites[0] != msg {
		t.Fatalf("agent backend textWrites = %#v, want [%q]", pb.textWrites, msg)
	}

	cancel()
	if err := <-errCh; err != nil {
		t.Fatalf("serveMacReceiverSocket returned error: %v", err)
	}
}

func TestMacReceiverGCOnlyOwnBatches(t *testing.T) {
	root := t.TempDir()
	inbox := filepath.Join(root, "inbox")
	now := time.Now()
	e := newMacReceiverEngine(macReceiverConfig{InboxDir: inbox, NowFn: func() time.Time { return now }})
	current := strings.Repeat("a", 32)
	abandoned := strings.Repeat("b", 32)
	for _, id := range []string{"../outside", "user-files", current, abandoned} {
		d := filepath.Join(inbox, id)
		if err := os.MkdirAll(d, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(d, ".inflight"), nil, 0600); err != nil {
			t.Fatal(err)
		}
	}
	now = now.Add(72 * time.Hour)
	state := macInboxState{CurrentBatchID: current, Batches: []macInboxBatchRecord{{BatchID: current}, {BatchID: "../outside"}}}
	if err := e.runOpportunisticGC(&state, 0, ""); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"../outside", "user-files", current} {
		if _, err := os.Stat(filepath.Join(inbox, id)); err != nil {
			t.Errorf("incorrectly removed %s", id)
		}
	}
	if _, err := os.Stat(filepath.Join(inbox, abandoned)); !os.IsNotExist(err) {
		t.Fatal("orphan not removed")
	}
}

func BenchmarkMacCachedCommit(b *testing.B) {
	e := newMacReceiverEngine(macReceiverConfig{InboxDir: b.TempDir(), Backend: newMockMacPasteboard()})
	data := bytes.Repeat([]byte("x"), 8<<20)
	h := MacRequestHeader{ProtocolVersion: 1, Op: "commit", Kind: "files", Files: []MacFileManifestItem{{Name: "sample.bin", Size: int64(len(data)), SHA256: sha256Hex(data)}}, StreamIndices: []int{0}}
	if r := e.commitFiles(&h, bufio.NewReader(bytes.NewReader(data))); !r.OK {
		b.Fatal(r)
	}
	h.StreamIndices = nil
	b.SetBytes(int64(len(data)))
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if r := e.commitFiles(&h, bufio.NewReader(bytes.NewReader(nil))); !r.OK || r.ReusedCount != 1 {
			b.Fatal(r)
		}
	}
}

func TestMacReceiverRechecksPreparedCache(t *testing.T) {
	pb := newMockMacPasteboard()
	e := newMacReceiverEngine(macReceiverConfig{InboxDir: t.TempDir(), Backend: pb})
	data := []byte("1234")
	h := MacRequestHeader{ProtocolVersion: 1, Op: "commit", RequestID: strings.Repeat("1", 32), Kind: "files", Files: []MacFileManifestItem{{Name: "sample.txt", Size: 4, SHA256: sha256Hex(data)}}, StreamIndices: []int{0}}
	if r := invokeEngine(t, e, h, data); !r.OK {
		t.Fatal(r)
	}
	h.Op = "prepare"
	h.RequestID = strings.Repeat("2", 32)
	h.StreamIndices = nil
	prep := invokeEngine(t, e, h, nil)
	if !prep.OK || len(prep.MissingIndices) != 0 {
		t.Fatal(prep)
	}
	h.Op = "commit"
	h.BatchID = prep.BatchID
	h.RequestID = strings.Repeat("3", 32)
	if r := invokeEngine(t, e, h, nil); r.Code != MacErrInvalidFrame {
		t.Fatalf("wrong request accepted: %+v", r)
	}
	h.RequestID = prep.RequestID
	if err := os.WriteFile(pb.fileWrites[0][0], []byte("4321"), 0600); err != nil {
		t.Fatal(err)
	}
	if r := invokeEngine(t, e, h, nil); r.Code != MacErrIntegrityFailed || len(pb.fileWrites) != 1 {
		t.Fatalf("cache edited after prepare: %+v", r)
	}
}
