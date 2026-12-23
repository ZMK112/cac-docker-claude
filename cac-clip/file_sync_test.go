package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"image/color"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode/utf16"
	"unicode/utf8"
)

func TestParseURIListAndGnomeCopiedFiles(t *testing.T) {
	raw := []byte("# comment line\r\n" +
		"file:///tmp/hello%20world.pdf\r\n" +
		"file://localhost/tmp/%E6%96%87%E6%A1%A3%231.txt\n" +
		"https://example.com/ignored.png\r\n" +
		"file://otherhost/share/remote.bin\r\n" +
		"file:///tmp/hello%20world.pdf\r\n" +
		"\r\n")
	got := parseURIListFilePaths(raw)
	want := []string{"/tmp/hello world.pdf", "/tmp/文档#1.txt"}
	if !slices.Equal(got, want) {
		t.Fatalf("parseURIListFilePaths = %#v, want %#v", got, want)
	}

	gnome := []byte("copy\nfile:///tmp/a.txt\nfile:///tmp/b%202.pdf\n")
	gotGnome := parseGnomeCopiedFiles(gnome)
	wantGnome := []string{"/tmp/a.txt", "/tmp/b 2.pdf"}
	if !slices.Equal(gotGnome, wantGnome) {
		t.Fatalf("parseGnomeCopiedFiles = %#v, want %#v", gotGnome, wantGnome)
	}
	if bad := parseGnomeCopiedFiles([]byte("invalid\nfile:///tmp/a.txt\n")); len(bad) != 0 {
		t.Fatalf("expected invalid gnome action to return empty, got %#v", bad)
	}

	nullSep := []byte("/tmp/one.txt\x00/tmp/two.pdf\x00/tmp/one.txt\x00")
	gotNull := parseNullSeparatedPaths(nullSep)
	if !slices.Equal(gotNull, []string{"/tmp/one.txt", "/tmp/two.pdf"}) {
		t.Fatalf("parseNullSeparatedPaths = %#v", gotNull)
	}
}

func makeTestHDropWide(paths []string) []byte {
	var buf bytes.Buffer
	hdr := make([]byte, 20)
	binary.LittleEndian.PutUint32(hdr[0:4], 20) // pFiles
	binary.LittleEndian.PutUint32(hdr[16:20], 1) // fWide = 1
	buf.Write(hdr)
	for _, p := range paths {
		for _, u := range utf16.Encode([]rune(p)) {
			var b [2]byte
			binary.LittleEndian.PutUint16(b[:], u)
			buf.Write(b[:])
		}
		buf.Write([]byte{0, 0})
	}
	buf.Write([]byte{0, 0})
	return buf.Bytes()
}

func TestParseWindowsHDrop(t *testing.T) {
	wide := makeTestHDropWide([]string{`C:\Users\cherny\report.pdf`, `C:\Users\cherny\文档 1.txt`, `C:\Users\cherny\report.pdf`})
	got, err := parseWindowsHDrop(wide)
	if err != nil {
		t.Fatalf("parseWindowsHDrop(wide): %v", err)
	}
	want := []string{`C:\Users\cherny\report.pdf`, `C:\Users\cherny\文档 1.txt`}
	if !slices.Equal(got, want) {
		t.Fatalf("parseWindowsHDrop(wide) = %#v, want %#v", got, want)
	}

	// ANSI CF_HDROP (fWide=0)
	var ansi bytes.Buffer
	hdr := make([]byte, 20)
	binary.LittleEndian.PutUint32(hdr[0:4], 20)
	binary.LittleEndian.PutUint32(hdr[16:20], 0)
	ansi.Write(hdr)
	ansi.WriteString("C:\\temp\\a.txt\x00C:\\temp\\b.log\x00\x00")
	gotAnsi, err := parseWindowsHDrop(ansi.Bytes())
	if err != nil {
		t.Fatalf("parseWindowsHDrop(ansi): %v", err)
	}
	if !slices.Equal(gotAnsi, []string{`C:\temp\a.txt`, `C:\temp\b.log`}) {
		t.Fatalf("parseWindowsHDrop(ansi) = %#v", gotAnsi)
	}

	// Non-ASCII ANSI CF_HDROP (e.g. GBK / CP936 bytes) must delegate to code page decoder instead of corrupting UTF-8.
	gbkPathBytes := []byte{'C', ':', '\\', 0xCE, 0xC4, 0xB5, 0xB5, '.', 't', 'x', 't'} // C:\文档.txt in GBK
	var ansiNonASCII bytes.Buffer
	ansiNonASCII.Write(hdr)
	ansiNonASCII.Write(gbkPathBytes)
	ansiNonASCII.Write([]byte{0, 0})
	if runtime.GOOS != "windows" {
		if _, err := parseWindowsHDrop(ansiNonASCII.Bytes()); err == nil {
			t.Fatalf("expected non-UTF-8 ANSI CF_HDROP without Windows code page decoder to fail")
		}
	}
	gotDecoded, err := parseWindowsHDropWithANSIDecoder(ansiNonASCII.Bytes(), func(raw []byte) (string, error) {
		if !bytes.Equal(raw, gbkPathBytes) {
			return "", fmt.Errorf("unexpected raw ANSI bytes: %x", raw)
		}
		return `C:\文档.txt`, nil
	})
	if err != nil {
		t.Fatalf("parseWindowsHDropWithANSIDecoder: %v", err)
	}
	if !slices.Equal(gotDecoded, []string{`C:\文档.txt`}) {
		t.Fatalf("parseWindowsHDropWithANSIDecoder = %#v", gotDecoded)
	}

	if _, err := parseWindowsHDrop([]byte("short")); err == nil {
		t.Fatalf("expected truncated CF_HDROP error")
	}
	badOff := make([]byte, 24)
	binary.LittleEndian.PutUint32(badOff[0:4], 999)
	if _, err := parseWindowsHDrop(badOff); err == nil {
		t.Fatalf("expected out-of-range pFiles offset error")
	}
}

func TestValidateRemoteDirAndSanitizeFilenameAndURI(t *testing.T) {
	if got, err := validateRemoteDir(""); err != nil || got != DefaultRemoteFileDir {
		t.Fatalf("empty remoteDir = %q, %v", got, err)
	}
	if got, err := validateRemoteDir("/tmp/my-files/"); err != nil || got != "/tmp/my-files" {
		t.Fatalf("valid remoteDir = %q, %v", got, err)
	}
	for _, bad := range []string{"/", "relative/path", "/tmp/../etc", "/tmp/a\nb", "/tmp/a\x00b", "/" + strings.Repeat("a", 600)} {
		if _, err := validateRemoteDir(bad); err == nil {
			t.Fatalf("validateRemoteDir(%q): expected error", bad)
		}
	}

	if got := sanitizeRemoteFilename("../../etc/passwd"); got != "passwd" {
		t.Fatalf("sanitizeRemoteFilename(traversal) = %q", got)
	}
	if got := sanitizeRemoteFilename(`C:\Users\bob\my doc.pdf`); got != "my doc.pdf" {
		t.Fatalf("sanitizeRemoteFilename(win) = %q", got)
	}
	if got := sanitizeRemoteFilename("bad\r\nname.txt"); got != "bad__name.txt" {
		t.Fatalf("sanitizeRemoteFilename(ctrl) = %q", got)
	}
	if got := sanitizeRemoteFilename(".."); got != "file" {
		t.Fatalf("sanitizeRemoteFilename(..) = %q", got)
	}
	longUTF8 := strings.Repeat("中", 100) + ".pdf"
	trunc := sanitizeRemoteFilename(longUTF8)
	if len(trunc) > MaxRemoteFilenameBytes || !utf8.ValidString(trunc) || !strings.HasSuffix(trunc, ".pdf") {
		t.Fatalf("overlong UTF-8 filename sanitization failed: len=%d valid=%v got=%q", len(trunc), utf8.ValidString(trunc), trunc)
	}

	uri := encodeFileURI("/tmp/cac-clip/files/0123456789abcdef/a b#c?d%e 中.pdf")
	if !strings.HasPrefix(uri, "file:///tmp/cac-clip/files/0123456789abcdef/") {
		t.Fatalf("encodeFileURI missing triple slash: %q", uri)
	}
	if strings.ContainsAny(uri, " #?") {
		t.Fatalf("encodeFileURI left unescaped characters: %q", uri)
	}
	list := buildURIList([]string{"/tmp/a.txt", "/tmp/b c.pdf"})
	if string(list) != "file:///tmp/a.txt\r\nfile:///tmp/b%20c.pdf\r\n" {
		t.Fatalf("unexpected RFC 2483 uri list: %q", string(list))
	}
}

func TestPreparePayloadFromPaths_ClassificationAndDirectorySkipping(t *testing.T) {
	td := t.TempDir()
	img1 := filepath.Join(td, "pic1.png")
	img2 := filepath.Join(td, "pic2.png")
	fakePNG := filepath.Join(td, "not-really.png")
	doc := filepath.Join(td, "report.pdf")
	emptyFile := filepath.Join(td, "empty.txt")
	subDir := filepath.Join(td, "folderA")

	pngBytes := makeTestPNG(6, 6, color.RGBA{R: 10, G: 120, B: 220, A: 255})
	if err := os.WriteFile(img1, pngBytes, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(img2, pngBytes, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(fakePNG, []byte("plain text inside fake png"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(doc, []byte("%PDF-1.7 sample"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(emptyFile, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(subDir, 0700); err != nil {
		t.Fatal(err)
	}

	// 1. Single image file -> ClipboardKindImage.
	p1, err := preparePayloadFromPaths([]string{img1}, MaxImageBytes, DefaultMaxFileBytes)
	if err != nil || p1.Kind != ClipboardKindImage || !bytes.Equal(p1.PNGData, pngBytes) {
		t.Fatalf("single image file failed: kind=%v err=%v", p1.Kind, err)
	}

	// 2. Single fake .png -> falls back to ClipboardKindFiles.
	pFake, err := preparePayloadFromPaths([]string{fakePNG}, MaxImageBytes, DefaultMaxFileBytes)
	if err != nil || pFake.Kind != ClipboardKindFiles || len(pFake.Files) != 1 || pFake.Files[0].Name != "not-really.png" {
		t.Fatalf("fake png fallback failed: payload=%+v err=%v", pFake, err)
	}

	// 3. Single non-image file + empty 0-byte file -> ClipboardKindFiles.
	pDoc, err := preparePayloadFromPaths([]string{doc, emptyFile}, MaxImageBytes, DefaultMaxFileBytes)
	if err != nil || pDoc.Kind != ClipboardKindFiles || len(pDoc.Files) != 2 {
		t.Fatalf("multi non-image files failed: payload=%+v err=%v", pDoc, err)
	}
	if pDoc.Files[1].Size != 0 || pDoc.Files[1].SHA256 != sha256Hex(nil) {
		t.Fatalf("empty file metadata mismatch: %+v", pDoc.Files[1])
	}

	// 4. Multiple image files -> ClipboardKindFiles (not collapsed to single image/png).
	pMultiImg, err := preparePayloadFromPaths([]string{img1, img2}, MaxImageBytes, DefaultMaxFileBytes)
	if err != nil || pMultiImg.Kind != ClipboardKindFiles || len(pMultiImg.Files) != 2 {
		t.Fatalf("multiple image files should sync as files: payload=%+v err=%v", pMultiImg, err)
	}

	// 5. Mixed directory + regular file -> directory skipped and reported, regular file kept.
	pMixed, err := preparePayloadFromPaths([]string{subDir, doc}, MaxImageBytes, DefaultMaxFileBytes)
	if err != nil || pMixed.Kind != ClipboardKindFiles || len(pMixed.Files) != 1 || !slices.Equal(pMixed.SkippedDirs, []string{"folderA"}) {
		t.Fatalf("mixed dir+file failed: payload=%+v err=%v", pMixed, err)
	}

	// 6. Directory only -> ErrOnlyDirectories with skipped dir listed.
	pDirOnly, err := preparePayloadFromPaths([]string{subDir}, MaxImageBytes, DefaultMaxFileBytes)
	if !errors.Is(err, ErrOnlyDirectories) || !slices.Equal(pDirOnly.SkippedDirs, []string{"folderA"}) {
		t.Fatalf("dir-only failed: payload=%+v err=%v", pDirOnly, err)
	}

	// 7. Oversized file -> ErrFileTooLarge.
	if _, err := preparePayloadFromPaths([]string{doc}, MaxImageBytes, 4); !errors.Is(err, ErrFileTooLarge) {
		t.Fatalf("expected ErrFileTooLarge, got %v", err)
	}
}

// The remote script rejects symlink ancestors. macOS normally puts TMPDIR
// under /var, a symlink to /private/var. Resolve only the test fixture root.
func remoteScriptTestDir(t *testing.T) string {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return dir
}

func TestBuildRemoteFileScripts_EndToEndIntegrityAndSymlinkGuard(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX sh test runs on Unix hosts")
	}
	shBin, err := exec.LookPath("sh")
	if err != nil {
		t.Skip("sh not found")
	}

	tmp := remoteScriptTestDir(t)
	binDir := filepath.Join(tmp, "bin")
	clipStore := filepath.Join(tmp, "x11-store.bin")
	clipTypeFile := filepath.Join(tmp, "x11-type.txt")
	if err := os.MkdirAll(binDir, 0755); err != nil {
		t.Fatal(err)
	}

	mockXclip := filepath.Join(binDir, "xclip")
	xclipScript := `#!/bin/sh
set -eu
mode=""
target="STRING"
file=""
while [ $# -gt 0 ]; do
  case "$1" in
    -i) mode="in"; shift; if [ $# -gt 0 ]; then file="$1"; shift; fi ;;
    -o) mode="out"; shift ;;
    -t) target="$2"; shift 2 ;;
    -display|-selection) shift 2 ;;
    *) shift ;;
  esac
done
if [ "$mode" = "in" ]; then
  cp "$file" "$MOCK_XCLIP_STORE"
  printf '%s\n' "$target" > "$MOCK_XCLIP_TYPE"
  exit 0
elif [ "$mode" = "out" ]; then
  if [ "$target" = "TARGETS" ]; then
    [ -f "$MOCK_XCLIP_TYPE" ] || exit 1
    printf 'TARGETS\n'
    cat "$MOCK_XCLIP_TYPE"
    exit 0
  fi
  [ -f "$MOCK_XCLIP_STORE" ] || exit 1
  cat "$MOCK_XCLIP_STORE"
  exit 0
fi
exit 1
`
	if err := os.WriteFile(mockXclip, []byte(xclipScript), 0755); err != nil {
		t.Fatal(err)
	}

	runRemote := func(script string, stdin []byte) (string, error) {
		cmd := exec.Command(shBin, "-c", script)
		cmd.Stdin = bytes.NewReader(stdin)
		cmd.Env = append(os.Environ(),
			"PATH="+binDir+string(os.PathListSeparator)+os.Getenv("PATH"),
			"MOCK_XCLIP_STORE="+clipStore,
			"MOCK_XCLIP_TYPE="+clipTypeFile,
			"XDG_RUNTIME_DIR="+tmp,
		)
		out, err := cmd.CombinedOutput()
		return string(out), err
	}

	remoteDir := filepath.Join(tmp, "remote-files")
	// Test special characters in filename: spaces, dollar sign (must NOT expand!), CJK.
	payload1 := []byte("hello synced file contents\nline2\n")
	sha1 := sha256Hex(payload1)
	name1 := "report $USER 文档 (1).txt"
	rp1 := remoteFilePathFor(remoteDir, sha1, name1)

	pushScript1, err := BuildRemotePushFileScript(remoteDir, sha1[:16], name1, int64(len(payload1)), sha1, DefaultMaxFileBytes)
	if err != nil {
		t.Fatalf("BuildRemotePushFileScript: %v", err)
	}
	out1, err := runRemote(pushScript1, payload1)
	if err != nil {
		t.Fatalf("push file 1 failed: %v\nout=%s", err, out1)
	}
	res1, err := parseRemoteOKFileLine(out1, rp1, int64(len(payload1)), sha1)
	if err != nil || res1.Bytes != int64(len(payload1)) || res1.SHA256 != sha1 {
		t.Fatalf("parseRemoteOKFileLine: res=%+v err=%v", res1, err)
	}
	gotDisk1, err := os.ReadFile(rp1)
	if err != nil || !bytes.Equal(gotDisk1, payload1) {
		t.Fatalf("remote file content mismatch: got=%q err=%v", string(gotDisk1), err)
	}
	if st, err := os.Stat(rp1); err != nil || st.Mode().Perm()&0077 != 0 {
		t.Fatalf("expected 0600 permissions on uploaded file, got %v err=%v", st.Mode().Perm(), err)
	}

	// Test 0-byte empty file upload.
	shaEmpty := sha256Hex(nil)
	rpEmpty := remoteFilePathFor(remoteDir, shaEmpty, "empty.txt")
	pushEmpty, err := BuildRemotePushFileScript(remoteDir, shaEmpty[:16], "empty.txt", 0, shaEmpty, DefaultMaxFileBytes)
	if err != nil {
		t.Fatalf("BuildRemotePushFileScript(empty): %v", err)
	}
	outEmpty, err := runRemote(pushEmpty, []byte{})
	if err != nil {
		t.Fatalf("push empty file failed: %v\nout=%s", err, outEmpty)
	}
	if _, err := parseRemoteOKFileLine(outEmpty, rpEmpty, 0, shaEmpty); err != nil {
		t.Fatalf("parseRemoteOKFileLine(empty): %v", err)
	}

	// Test corrupted payload fails and leaves no temp files.
	corrupted := []byte("wrong bytes of matching len!!!!\n")
	if _, err := runRemote(pushScript1, corrupted); err == nil {
		t.Fatalf("expected SHA mismatch to fail")
	}
	leftovers, _ := filepath.Glob(filepath.Join(filepath.Dir(rp1), ".cac-clip-part.*"))
	if len(leftovers) != 0 {
		t.Fatalf("leaked partial upload temp files: %v", leftovers)
	}

	// Test symlinked remoteDir is refused.
	realTarget := filepath.Join(tmp, "real-target")
	symDir := filepath.Join(tmp, "symlink-dir")
	if err := os.MkdirAll(realTarget, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(realTarget, symDir); err != nil {
		t.Fatal(err)
	}
	symScript, err := BuildRemotePushFileScript(symDir, sha1[:16], "ok.txt", int64(len(payload1)), sha1, DefaultMaxFileBytes)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := runRemote(symScript, payload1); err == nil {
		t.Fatalf("expected symlinked remoteDir to be rejected")
	}

	// Set remote X11 text/uri-list clipboard for both uploaded files.
	remotePaths := []string{rp1, rpEmpty}
	uriList := buildURIList(remotePaths)
	uriSHA := sha256Hex(uriList)
	setClipScript, err := BuildRemoteSetFilesClipboardScript(":99", remotePaths, len(uriList), uriSHA)
	if err != nil {
		t.Fatalf("BuildRemoteSetFilesClipboardScript: %v", err)
	}
	clipOut, err := runRemote(setClipScript, uriList)
	if err != nil {
		t.Fatalf("set files clipboard failed: %v\nout=%s", err, clipOut)
	}
	clipRes, err := parseRemoteOKClipLine(clipOut, len(uriList), uriSHA)
	if err != nil || clipRes.Display != ":99" || clipRes.SHA256 != uriSHA {
		t.Fatalf("parseRemoteOKClipLine: res=%+v err=%v", clipRes, err)
	}

	// Missing file in SetFilesClipboard fails BEFORE touching xclip and preserves previous clipboard!
	missingPath := filepath.Join(remoteDir, "0000000000000000", "missing.txt")
	badList := buildURIList([]string{missingPath})
	badClipScript, err := BuildRemoteSetFilesClipboardScript(":99", []string{missingPath}, len(badList), sha256Hex(badList))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := runRemote(badClipScript, badList); err == nil {
		t.Fatalf("expected missing remote file to fail SetFilesClipboard")
	}
	gotClip, _ := os.ReadFile(clipStore)
	if !bytes.Equal(gotClip, uriList) {
		t.Fatalf("previous clipboard was clobbered after failed SetFilesClipboard")
	}

	// CheckFiles script reports FILE_OK for both files + CLIP_HIT!
	specs := []RemoteFileSpec{
		{RemotePath: rp1, Size: int64(len(payload1)), SHA256: sha1},
		{RemotePath: rpEmpty, Size: 0, SHA256: shaEmpty},
	}
	checkScript, err := BuildRemoteCheckFilesScript(":99", specs, uriSHA)
	if err != nil {
		t.Fatalf("BuildRemoteCheckFilesScript: %v", err)
	}
	chkOut, err := runRemote(checkScript, nil)
	if err != nil {
		t.Fatalf("CheckFiles script failed: %v\nout=%s", err, chkOut)
	}
	st, err := parseRemoteCheckFilesOutput(chkOut, 2, uriSHA)
	if err != nil || st.Display != ":99" || !st.ClipboardMatch || !st.Present[0] || !st.Present[1] {
		t.Fatalf("expected all FILE_OK + CLIP_HIT, got st=%+v err=%v", st, err)
	}

	// Delete file 1 on disk -> CheckFiles detects FILE_MISS 1 while FILE_OK 0 stays true.
	if err := os.Remove(rpEmpty); err != nil {
		t.Fatal(err)
	}
	chkOut2, err := runRemote(checkScript, nil)
	if err != nil {
		t.Fatalf("CheckFiles after delete failed: %v", err)
	}
	st2, err := parseRemoteCheckFilesOutput(chkOut2, 2, uriSHA)
	if err != nil || !st2.Present[0] || st2.Present[1] {
		t.Fatalf("expected Present=[true,false] after delete, got st=%+v err=%v", st2, err)
	}
}

type mockImageAndFileSender struct {
	name             string
	remotePNGSHA     string
	remoteFiles      map[string][]byte
	remoteURIListSHA string
	remoteClipType   string // "image/png" or "text/uri-list"

	pushPNGCount  int
	hasPNGCount   int
	checkFilesCnt int
	pushFileCount int
	setClipCount  int

	checkFilesErr     error
	connectHadDeadline bool
	probeTimeout       time.Duration
	useSplitTimeout    bool
}

func newMockImageAndFileSender() *mockImageAndFileSender {
	return &mockImageAndFileSender{
		name:        "ssh:cherny@10.0.0.2:2222",
		remoteFiles: make(map[string][]byte),
	}
}

func (m *mockImageAndFileSender) Name() string                            { return m.name }
func (m *mockImageAndFileSender) Check(_ context.Context) (string, error) { return ":99", nil }
func (m *mockImageAndFileSender) Close() error                            { return nil }

func (m *mockImageAndFileSender) PushPNG(_ context.Context, pngData []byte) (PushResult, error) {
	m.pushPNGCount++
	sha := sha256Hex(pngData)
	m.remotePNGSHA = sha
	m.remoteClipType = "image/png"
	return PushResult{Display: ":99", Bytes: len(pngData), SHA256: sha}, nil
}

func (m *mockImageAndFileSender) HasPNG(_ context.Context, expectedSHA string) (string, bool, error) {
	m.hasPNGCount++
	match := m.remoteClipType == "image/png" && m.remotePNGSHA == strings.ToLower(expectedSHA)
	return ":99", match, nil
}

func (m *mockImageAndFileSender) CheckFiles(_ context.Context, files []RemoteFileSpec, expectedURIListSHA string) (RemoteFilesStatus, error) {
	m.checkFilesCnt++
	if m.checkFilesErr != nil {
		return RemoteFilesStatus{}, m.checkFilesErr
	}
	present := make([]bool, len(files))
	for i, f := range files {
		if data, ok := m.remoteFiles[f.RemotePath]; ok && int64(len(data)) == f.Size && sha256Hex(data) == strings.ToLower(f.SHA256) {
			present[i] = true
		}
	}
	clipMatch := m.remoteClipType == "text/uri-list" && m.remoteURIListSHA == strings.ToLower(expectedURIListSHA)
	return RemoteFilesStatus{
		Display:        ":99",
		Present:        present,
		ClipboardMatch: clipMatch,
	}, nil
}

func (m *mockImageAndFileSender) CheckFilesWithTimeout(connectCtx context.Context, probeTimeout time.Duration, files []RemoteFileSpec, expectedURIListSHA string) (RemoteFilesStatus, error) {
	_, m.connectHadDeadline = connectCtx.Deadline()
	m.probeTimeout = probeTimeout
	return m.CheckFiles(connectCtx, files, expectedURIListSHA)
}

func (m *mockImageAndFileSender) PushFile(_ context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, data []byte) (FilePushResult, error) {
	m.pushFileCount++
	if maxFileBytes > 0 && int64(len(data)) > maxFileBytes {
		return FilePushResult{}, fmt.Errorf("%w (%d > %d)", ErrFileTooLarge, len(data), maxFileBytes)
	}
	sha := sha256Hex(data)
	rp := remoteFilePathFor(remoteDir, sha, sanitizeRemoteFilename(file.Name))
	m.remoteFiles[rp] = append([]byte(nil), data...)
	return FilePushResult{RemotePath: rp, Bytes: int64(len(data)), SHA256: sha}, nil
}

func (m *mockImageAndFileSender) SetFilesClipboard(_ context.Context, remotePaths []string, uriList []byte) (FilesClipboardResult, error) {
	m.setClipCount++
	for _, rp := range remotePaths {
		if _, ok := m.remoteFiles[rp]; !ok {
			return FilesClipboardResult{}, fmt.Errorf("missing remote file %s", rp)
		}
	}
	sha := sha256Hex(uriList)
	m.remoteURIListSHA = sha
	m.remoteClipType = "text/uri-list"
	return FilesClipboardResult{Display: ":99", Bytes: len(uriList), SHA256: sha}, nil
}

func TestSyncFilesAndImagesDedup_NoDuplicateUploadsAcrossAllScenarios(t *testing.T) {
	td := t.TempDir()
	fileA := filepath.Join(td, "alpha.pdf")
	fileB := filepath.Join(td, "beta.csv")
	if err := os.WriteFile(fileA, []byte("alpha-pdf-bytes-12345"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(fileB, []byte("col1,col2\n1,2\n"), 0600); err != nil {
		t.Fatal(err)
	}
	imgA := makeTestNoisyPNG(160, 160)

	cachePath := filepath.Join(td, "last-sync.json")
	cache := loadDedupCache(cachePath)
	sender := newMockImageAndFileSender()
	opts := cliOptions{
		maxBytes:          MaxImageBytes,
		maxFileBytes:      DefaultMaxFileBytes,
		remoteDir:         DefaultRemoteFileDir,
		compressThreshold: 1024,
	}

	// 1. Sync File A first time -> uploads File A (1) and sets clipboard (1).
	pA, err := preparePayloadFromPaths([]string{fileA}, MaxImageBytes, DefaultMaxFileBytes)
	if err != nil {
		t.Fatal(err)
	}
	rep1 := daemonPushFilesWithDedup(context.Background(), sender, opts, "", pA.Files, nil, false, cache, time.Now())
	if !strings.HasPrefix(rep1, "OK ") || strings.Contains(rep1, "cached=true") {
		t.Fatalf("unexpected first file push reply: %q", rep1)
	}
	if sender.pushFileCount != 1 || sender.setClipCount != 1 {
		t.Fatalf("expected pushFile=1 setClip=1, got pushFile=%d setClip=%d", sender.pushFileCount, sender.setClipCount)
	}
	if sender.probeTimeout != remoteVerifyCutoff {
		t.Fatalf("expected SplitTimeoutFileChecker probeTimeout=%v, got %v", remoteVerifyCutoff, sender.probeTimeout)
	}

	// 2. Sync File A second time -> fully deduplicated (0 uploads, 0 SetFilesClipboard)!
	rep2 := daemonPushFilesWithDedup(context.Background(), sender, opts, "", pA.Files, nil, false, cache, time.Now())
	if !strings.Contains(rep2, "cached=true") {
		t.Fatalf("expected cached=true on duplicate file push, got %q", rep2)
	}
	if sender.pushFileCount != 1 || sender.setClipCount != 1 {
		t.Fatalf("expected 0 extra uploads or clip writes on duplicate file, got pushFile=%d setClip=%d", sender.pushFileCount, sender.setClipCount)
	}

	// 3. Interleave Image A sync -> uploads Image A, then 2nd Image A skips (dedup)!
	imgRep1 := daemonCompressAndPushPNGWithDedup(context.Background(), sender, opts, imgA, false, false, cache, time.Now())
	if !strings.HasPrefix(imgRep1, "OK ") || strings.Contains(imgRep1, "cached=true") || sender.pushPNGCount != 1 {
		t.Fatalf("unexpected first image sync: rep=%q pushPNG=%d", imgRep1, sender.pushPNGCount)
	}
	imgRep2 := daemonCompressAndPushPNGWithDedup(context.Background(), sender, opts, imgA, false, false, cache, time.Now())
	if !strings.Contains(imgRep2, "cached=true") || sender.pushPNGCount != 1 {
		t.Fatalf("expected image dedup hit, got rep=%q pushPNG=%d", imgRep2, sender.pushPNGCount)
	}

	// 4. Sync File A again AFTER Image A overwrote X11 clipboard:
	//    File A is ALREADY on remote disk -> 0 file bytes uploaded! Only X11 text/uri-list refreshed!
	rep3 := daemonPushFilesWithDedup(context.Background(), sender, opts, "", pA.Files, nil, false, cache, time.Now())
	if !strings.Contains(rep3, "uploaded=0 reused=1") {
		t.Fatalf("expected uploaded=0 reused=1 after image interleave, got %q", rep3)
	}
	if sender.pushFileCount != 1 || sender.setClipCount != 2 {
		t.Fatalf("expected 0 file re-uploads and 1 clip refresh, got pushFile=%d setClip=%d", sender.pushFileCount, sender.setClipCount)
	}

	// 5. Sync [File A, File B] -> File A is reused, ONLY File B is uploaded!
	pAB, err := preparePayloadFromPaths([]string{fileA, fileB}, MaxImageBytes, DefaultMaxFileBytes)
	if err != nil {
		t.Fatal(err)
	}
	rep4 := daemonPushFilesWithDedup(context.Background(), sender, opts, "", pAB.Files, nil, false, cache, time.Now())
	if !strings.Contains(rep4, "count=2") || !strings.Contains(rep4, "uploaded=1 reused=1") {
		t.Fatalf("expected partial reuse uploaded=1 reused=1, got %q", rep4)
	}
	if sender.pushFileCount != 2 || sender.setClipCount != 3 {
		t.Fatalf("expected only File B uploaded (pushFile=2, setClip=3), got pushFile=%d setClip=%d", sender.pushFileCount, sender.setClipCount)
	}

	// 6. Sync [File A, File B] again from a FRESH cache reloaded from disk -> cached=true!
	cacheReloaded := loadDedupCache(cachePath)
	rep5 := daemonPushFilesWithDedup(context.Background(), sender, opts, "", pAB.Files, nil, false, cacheReloaded, time.Now())
	if !strings.Contains(rep5, "cached=true") {
		t.Fatalf("expected cached=true after disk cache reload, got %q", rep5)
	}
	if sender.pushFileCount != 2 || sender.setClipCount != 3 {
		t.Fatalf("expected no uploads after reload, got pushFile=%d setClip=%d", sender.pushFileCount, sender.setClipCount)
	}
	// Verify reloaded cache ALSO kept the image dedup record (not wiped by file syncs!).
	if _, ok := cacheReloaded.Lookup(sender.Name(), sha256Hex(imgA), opts.compressThreshold); !ok {
		t.Fatalf("expected reloaded dedup cache to preserve image record alongside file records")
	}

	// 7. Remote file A deleted -> CheckFiles sees FILE_MISS 0 -> seamlessly re-uploads ONLY File A!
	rpA := remoteFilePathFor(DefaultRemoteFileDir, pA.Files[0].SHA256, pA.Files[0].Name)
	delete(sender.remoteFiles, rpA)
	rep6 := daemonPushFilesWithDedup(context.Background(), sender, opts, "", pAB.Files, nil, false, cacheReloaded, time.Now())
	if !strings.Contains(rep6, "uploaded=1 reused=1") {
		t.Fatalf("expected automatic recovery re-uploading only missing File A, got %q", rep6)
	}
	if sender.pushFileCount != 3 {
		t.Fatalf("expected pushFileCount=3 after recovery, got %d", sender.pushFileCount)
	}

	// 8. Explicit force=true bypasses dedup and uploads both files.
	rep7 := daemonPushFilesWithDedup(context.Background(), sender, opts, "", pAB.Files, nil, true, cacheReloaded, time.Now())
	if strings.Contains(rep7, "cached=true") || strings.Contains(rep7, "reused=") {
		t.Fatalf("expected force push to upload all files without reuse, got %q", rep7)
	}
	if sender.pushFileCount != 5 {
		t.Fatalf("expected pushFileCount=5 after forced 2-file push, got %d", sender.pushFileCount)
	}

	// 9. Post-compression image dedup: push pre-compressed bytes first, then push raw uncompressed image -> hits HasPNG, skips upload!
	sender2 := newMockImageAndFileSender()
	cache2 := newMemoryDedupCache()
	compressed, _, err := CompressPNGIfNeeded(imgA, 1024, MaxImageBytes)
	if err != nil {
		t.Fatal(err)
	}
	exactOpts := opts
	exactOpts.compressThreshold = 0
	if rep := daemonCompressAndPushPNGWithDedup(context.Background(), sender2, exactOpts, compressed, true, false, cache2, time.Now()); !strings.HasPrefix(rep, "OK ") {
		t.Fatalf("initial exact push failed: %q", rep)
	}
	// Now push the raw uncompressed imgA with threshold=1024: compresses to exact same bytes -> hits post-compression dedup!
	if rep := daemonCompressAndPushPNGWithDedup(context.Background(), sender2, opts, imgA, false, false, cache2, time.Now()); !strings.Contains(rep, "cached=true") {
		t.Fatalf("expected post-compression image dedup hit, got %q", rep)
	}
	if sender2.pushPNGCount != 1 {
		t.Fatalf("expected 1 PNG upload total after post-compression dedup hit, got %d", sender2.pushPNGCount)
	}
}

func TestSyncFilesWithDedup_UsesSplitTimeoutForInteractiveSSH(t *testing.T) {
	td := t.TempDir()
	fPath := filepath.Join(td, "doc.txt")
	if err := os.WriteFile(fPath, []byte("hello interactive ssh"), 0600); err != nil {
		t.Fatal(err)
	}
	payload, err := preparePayloadFromPaths([]string{fPath}, MaxImageBytes, DefaultMaxFileBytes)
	if err != nil {
		t.Fatal(err)
	}
	sender := newMockImageAndFileSender()
	cache := newMemoryDedupCache()

	out, err := syncFilesWithDedup(context.Background(), sender, DefaultRemoteFileDir, payload.Files, DefaultMaxFileBytes, false, cache)
	if err != nil || out.UploadedFiles != 1 {
		t.Fatalf("syncFilesWithDedup interactive push failed: out=%+v err=%v", out, err)
	}
	if sender.connectHadDeadline {
		t.Fatalf("expected outer connectCtx without deadline during interactive SSH auth phase")
	}
	if sender.probeTimeout != remoteVerifyCutoff {
		t.Fatalf("expected probeTimeout=%v, got %v", remoteVerifyCutoff, sender.probeTimeout)
	}
}

func TestIPCPushFilesAndFlagValidation(t *testing.T) {
	var gotReq ipcPushFilesRequest
	runExchange := func(fn func(net.Conn) (string, bool, error)) (string, bool, error) {
		cConn, sConn := newBufferedConnPair(65536)
		go handleTriggerConnWithFiles(
			sConn,
			4096,
			nil,
			func(bool) string { return "OK trigger" },
			func([]byte, bool, bool) string { return "OK png" },
			func(req ipcPushFilesRequest) string {
				gotReq = req
				return "OK target=ssh:cherny@10.0.0.2:2222 display=:99 type=files count=2 bytes=512"
			},
		)
		return fn(cConn)
	}

	req := ipcPushFilesRequest{
		Paths:     []string{"/tmp/a.pdf", "/tmp/b.csv"},
		RemoteDir: "/tmp/custom-files",
		Force:     true,
	}
	reply, used, err := runExchange(func(c net.Conn) (string, bool, error) {
		return sendPushFilesOnConn(c, req)
	})
	if !used || err != nil || !strings.Contains(reply, "type=files count=2") {
		t.Fatalf("sendPushFilesOnConn failed: used=%v reply=%q err=%v", used, reply, err)
	}
	if !slices.Equal(gotReq.Paths, req.Paths) || gotReq.RemoteDir != "/tmp/custom-files" || !gotReq.Force {
		t.Fatalf("daemon received mismatched ipcPushFilesRequest: %+v", gotReq)
	}

	// Invalid remote_dir traversal over IPC must be rejected before handler invocation.
	_, used, err = runExchange(func(c net.Conn) (string, bool, error) {
		return sendPushFilesOnConn(c, ipcPushFilesRequest{Paths: []string{"/tmp/a.pdf"}, RemoteDir: "/tmp/../etc"})
	})
	if !used || err == nil || !strings.Contains(err.Error(), "must not contain '..'") {
		t.Fatalf("expected IPC invalid remote_dir rejection, got used=%v err=%v", used, err)
	}

	// Empty paths without from_clipboard must be rejected.
	_, used, err = runExchange(func(c net.Conn) (string, bool, error) {
		return sendPushFilesOnConn(c, ipcPushFilesRequest{})
	})
	if !used || err == nil || !strings.Contains(err.Error(), "requires at least one path") {
		t.Fatalf("expected IPC empty paths rejection, got used=%v err=%v", used, err)
	}

	// CLI parseFlags tests: repeatable --file, --remote-dir, --max-file-bytes, conflict guards.
	opts, err := parseFlags("push", []string{
		"--ssh", "cherny@10.0.0.2:2222",
		"--file", "/tmp/a.txt",
		"--file", "/tmp/b.pdf",
		"--remote-dir", "/tmp/my-clip",
		"--max-file-bytes", "20MB",
	})
	if err != nil {
		t.Fatalf("parseFlags(multi-file): %v", err)
	}
	if !slices.Equal(opts.filePaths, []string{"/tmp/a.txt", "/tmp/b.pdf"}) || opts.remoteDir != "/tmp/my-clip" || opts.maxFileBytes != 20*1024*1024 {
		t.Fatalf("unexpected parsed multi-file opts: %+v", opts)
	}
	if _, err := parseFlags("push", []string{"--ssh", "h", "--file", "/tmp/a.txt", "--stdin"}); err == nil {
		t.Fatalf("expected --file + --stdin conflict error")
	}
	if _, err := parseFlags("daemon", []string{"--ssh", "h", "--remote-dir", "relative/dir"}); err == nil {
		t.Fatalf("expected invalid --remote-dir error")
	}
	if _, err := parseFlags("daemon", []string{"--ssh", "h", "--max-file-bytes", "0"}); err == nil {
		t.Fatalf("expected --max-file-bytes 0 error")
	}
	if rc := run([]string{"validate", "--remote-dir", "/tmp/valid-dir"}); rc != 0 {
		t.Fatalf("validate --remote-dir expected 0, got %d", rc)
	}
	if rc := run([]string{"validate", "--remote-dir", "/tmp/../bad"}); rc == 0 {
		t.Fatalf("validate invalid --remote-dir expected non-zero")
	}
	if rc := run([]string{"validate", "--max-file-bytes", "32MB"}); rc != 0 {
		t.Fatalf("validate --max-file-bytes expected 0, got %d", rc)
	}
	if rc := run([]string{"validate", "--max-file-bytes", "0"}); rc == 0 {
		t.Fatalf("validate --max-file-bytes 0 expected non-zero")
	}
}

func TestSyncFilesWithDedup_FatalConnectErrorAbortsWithoutSecondDial(t *testing.T) {
	td := t.TempDir()
	f := filepath.Join(td, "doc.txt")
	if err := os.WriteFile(f, []byte("hello"), 0600); err != nil {
		t.Fatal(err)
	}
	payload, err := preparePayloadFromPaths([]string{f}, MaxImageBytes, DefaultMaxFileBytes)
	if err != nil {
		t.Fatal(err)
	}
	sender := newMockImageAndFileSender()
	sender.checkFilesErr = &fatalConnectError{err: errors.New("ssh handshake failed")}
	cache := newMemoryDedupCache()

	_, err = syncFilesWithDedup(context.Background(), sender, DefaultRemoteFileDir, payload.Files, DefaultMaxFileBytes, false, cache)
	if err == nil || !isFatalConnectError(err) {
		t.Fatalf("expected fatalConnectError, got %v", err)
	}
	if sender.checkFilesCnt != 1 || sender.pushFileCount != 0 || sender.setClipCount != 0 {
		t.Fatalf("expected 1 CheckFiles and 0 PushFile/SetClip on fatal connect error, got check=%d push=%d clip=%d",
			sender.checkFilesCnt, sender.pushFileCount, sender.setClipCount)
	}

	// Verify PersistentSSHSender.CheckFilesWithTimeout wraps dial errors in fatalConnectError.
	rawSender, err := NewSSHSender(SSHConfig{
		Target:      "nobody@127.0.0.1:1",
		Display:     ":99",
		HostKeyMode: HostKeyIgnore,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer rawSender.Close()
	ps := rawSender.(*PersistentSSHSender)
	ps.dialTCPHook = func(_ context.Context, _ string) (net.Conn, error) {
		return nil, errors.New("simulated ECONNREFUSED")
	}
	_, err = ps.CheckFilesWithTimeout(context.Background(), time.Second, []RemoteFileSpec{{
		RemotePath: "/tmp/cac-clip/files/test/doc.txt",
		Size:       5,
		SHA256:     sha256Hex([]byte("hello")),
	}}, sha256Hex([]byte("file:///tmp/cac-clip/files/test/doc.txt\r\n")))
	if err == nil || !isFatalConnectError(err) {
		t.Fatalf("expected PersistentSSHSender.CheckFilesWithTimeout dial failure to be fatalConnectError, got: %v", err)
	}
}

func TestPreparePayloadPreservesLeadingAndTrailingSpacesInFilename(t *testing.T) {
	td := t.TempDir()
	name := "  spaced report  "
	p := filepath.Join(td, name)
	if err := os.WriteFile(p, []byte("spaced-payload"), 0600); err != nil {
		t.Fatal(err)
	}
	payload, err := preparePayloadFromPaths([]string{p + "\r\n"}, MaxImageBytes, DefaultMaxFileBytes)
	if err != nil {
		t.Fatalf("preparePayloadFromPaths failed on spaced filename: %v", err)
	}
	if len(payload.Files) != 1 || payload.Files[0].LocalPath != p || payload.Files[0].Size != int64(len("spaced-payload")) {
		t.Fatalf("unexpected prepared file: %+v", payload.Files)
	}
}

func TestBuildRemotePushFileScriptRejectsSymlinkParentAndTargetCollisionAndHandlesBackslashSHA(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX sh remote script test skipped on windows")
	}

	// 1. Symlinked intermediate parent directory under /tmp AND /var/tmp must be rejected.
	for _, baseParent := range []string{"/tmp", "/var/tmp"} {
		if info, err := os.Stat(baseParent); err != nil || !info.IsDir() {
			continue
		}
		td, err := os.MkdirTemp(baseParent, "cac-clip-it14-")
		if err != nil {
			t.Skipf("cannot create temp dir in %s: %v", baseParent, err)
		}
		t.Cleanup(func() { _ = os.RemoveAll(td) })

		realDir := filepath.Join(td, "real")
		if err := os.MkdirAll(realDir, 0700); err != nil {
			t.Fatal(err)
		}
		symDir := filepath.Join(td, "sym")
		if err := os.Symlink(realDir, symDir); err != nil {
			t.Fatal(err)
		}
		nested := filepath.Join(symDir, "sub", "leaf")
		data := []byte("payload-14")
		sha := sha256Hex(data)
		script, err := BuildRemotePushFileScript(nested, sha[:16], "f.txt", int64(len(data)), sha, DefaultMaxFileBytes)
		if err != nil {
			t.Fatalf("BuildRemotePushFileScript(%s): %v", baseParent, err)
		}
		cmd := exec.Command("sh", "-c", script)
		cmd.Stdin = bytes.NewReader(data)
		out, err := cmd.CombinedOutput()
		if err == nil {
			t.Fatalf("expected symlink parent under %s to be rejected, succeeded with: %s", baseParent, string(out))
		}
		if !strings.Contains(string(out), "symlink") {
			t.Fatalf("expected symlink refusal error under %s, got: %s", baseParent, string(out))
		}
	}

	// 2. Existing directory or symlink at $dst_file must be rejected before mv -f.
	td, err := os.MkdirTemp("/tmp", "cac-clip-it14-dst-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(td) })
	data := []byte("target-collision-bytes")
	sha := sha256Hex(data)
	dstPath := remoteFilePathFor(td, sha, "doc.txt")
	if err := os.MkdirAll(dstPath, 0700); err != nil {
		t.Fatal(err)
	}
	scriptDir, err := BuildRemotePushFileScript(td, sha[:16], "doc.txt", int64(len(data)), sha, DefaultMaxFileBytes)
	if err != nil {
		t.Fatalf("BuildRemotePushFileScript: %v", err)
	}
	cmd := exec.Command("sh", "-c", scriptDir)
	cmd.Stdin = bytes.NewReader(data)
	if out, err := cmd.CombinedOutput(); err == nil || !strings.Contains(string(out), "refusing to overwrite") {
		t.Fatalf("expected existing directory at dst_file to fail, err=%v out=%s", err, string(out))
	}

	_ = os.RemoveAll(dstPath)
	victim := filepath.Join(td, "victim.txt")
	if err := os.WriteFile(victim, []byte("keep"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(victim, dstPath); err != nil {
		t.Fatal(err)
	}
	cmd2 := exec.Command("sh", "-c", scriptDir)
	cmd2.Stdin = bytes.NewReader(data)
	if out, err := cmd2.CombinedOutput(); err == nil || !strings.Contains(string(out), "refusing to overwrite") {
		t.Fatalf("expected existing symlink at dst_file to fail, err=%v out=%s", err, string(out))
	}

	// 3. Item 28: sha256_file reads via stdin redirection so backslash & leading-dash filenames match Go sha256.
	bsDir := filepath.Join(td, `sub\dir`)
	if err := os.MkdirAll(bsDir, 0700); err != nil {
		t.Fatal(err)
	}
	bsFile := filepath.Join(bsDir, `-weird\file.bin`)
	if err := os.WriteFile(bsFile, data, 0600); err != nil {
		t.Fatal(err)
	}
	checkScript, err := BuildRemoteCheckFilesScript(":99", []RemoteFileSpec{{
		RemotePath: bsFile,
		Size:       int64(len(data)),
		SHA256:     sha,
	}}, sha256Hex([]byte("dummy")))
	if err != nil {
		t.Fatalf("BuildRemoteCheckFilesScript: %v", err)
	}
	stubBin := filepath.Join(td, "bin")
	if err := os.MkdirAll(stubBin, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(stubBin, "xclip"), []byte("#!/bin/sh\nexit 1\n"), 0700); err != nil {
		t.Fatal(err)
	}
	cmd3 := exec.Command("sh", "-c", checkScript)
	cmd3.Env = append(os.Environ(), "PATH="+stubBin+":"+os.Getenv("PATH"))
	out3, err := cmd3.CombinedOutput()
	if err != nil {
		t.Fatalf("BuildRemoteCheckFilesScript failed on backslash path: %v\n%s", err, string(out3))
	}
	if !strings.Contains(string(out3), "FILE_OK 0") {
		t.Fatalf("expected FILE_OK 0 for backslash+leading-dash path, got:\n%s", string(out3))
	}
}

func TestBuildRemoteSetFilesClipboardScriptConstantSizeAndSafeDecode(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX sh remote script test skipped on windows")
	}

	// 1. Script size must stay O(1) (identical size class regardless of file count, < 6 KiB)
	//    even for 64 files with 500-byte paths containing quotes/UTF-8.
	onePath := []string{"/tmp/cac-clip/files/00/a.txt"}
	oneURI := buildURIList(onePath)
	oneScript, err := BuildRemoteSetFilesClipboardScript(":99", onePath, len(oneURI), sha256Hex(oneURI))
	if err != nil {
		t.Fatalf("BuildRemoteSetFilesClipboardScript(1): %v", err)
	}
	longName := strings.Repeat("a", 460) + "'テスト%20.txt"
	paths := make([]string, 0, 64)
	for i := 0; i < 64; i++ {
		paths = append(paths, fmt.Sprintf("/tmp/cac-clip/files/%02d/%s", i, longName))
	}
	uriBytes := buildURIList(paths)
	script, err := BuildRemoteSetFilesClipboardScript(":99", paths, len(uriBytes), sha256Hex(uriBytes))
	if err != nil {
		t.Fatalf("BuildRemoteSetFilesClipboardScript: %v", err)
	}
	if len(script) >= 6144 || len(script)-len(oneScript) > 16 {
		t.Fatalf("BuildRemoteSetFilesClipboardScript is not O(1): 1-file=%d bytes, 64-long-files=%d bytes", len(oneScript), len(script))
	}

	// 2. End-to-end POSIX sh test with UTF-8, spaces, percent, and apostrophe filenames + stub xclip.
	td, err := os.MkdirTemp("/tmp", "cac-clip-it16-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(td) })
	stubBin := filepath.Join(td, "bin")
	if err := os.MkdirAll(stubBin, 0700); err != nil {
		t.Fatal(err)
	}
	xclipLog := filepath.Join(td, "xclip.log")
	xclipState := filepath.Join(td, "xclip.state")
	xclipStub := fmt.Sprintf(`#!/bin/sh
echo "$*" >> %s
while [ $# -gt 0 ]; do
  case "$1" in
    -i) shift; cp "$1" %s; exit 0 ;;
    -o) cat %s; exit 0 ;;
  esac
  shift
done
exit 1
`, shellSingleQuote(xclipLog), shellSingleQuote(xclipState), shellSingleQuote(xclipState))
	if err := os.WriteFile(filepath.Join(stubBin, "xclip"), []byte(xclipStub), 0700); err != nil {
		t.Fatal(err)
	}

	tricky := filepath.Join(td, "テスト a%b'c.txt")
	if err := os.WriteFile(tricky, []byte("ok"), 0600); err != nil {
		t.Fatal(err)
	}
	okURI := buildURIList([]string{tricky})
	okScript, err := BuildRemoteSetFilesClipboardScript(":99", []string{tricky}, len(okURI), sha256Hex(okURI))
	if err != nil {
		t.Fatalf("BuildRemoteSetFilesClipboardScript(ok): %v", err)
	}
	cmdOk := exec.Command("sh", "-c", okScript)
	cmdOk.Env = append(os.Environ(), "PATH="+stubBin+":"+os.Getenv("PATH"))
	cmdOk.Stdin = bytes.NewReader(okURI)
	if out, err := cmdOk.CombinedOutput(); err != nil {
		t.Fatalf("expected valid UTF-8/quote/percent URI to succeed, err=%v out=%s", err, string(out))
	} else if !strings.Contains(string(out), "OK_CLIP :99 ") {
		t.Fatalf("expected OK_CLIP receipt, got: %s", string(out))
	}
	if _, err := os.Stat(xclipLog); err != nil {
		t.Fatalf("expected xclip to be invoked on valid file: %v", err)
	}

	// 3. Missing file must fail BEFORE invoking xclip.
	_ = os.Remove(xclipLog)
	missingPath := filepath.Join(td, "does-not-exist.txt")
	missingURI := buildURIList([]string{missingPath})
	missScript, err := BuildRemoteSetFilesClipboardScript(":99", []string{missingPath}, len(missingURI), sha256Hex(missingURI))
	if err != nil {
		t.Fatalf("BuildRemoteSetFilesClipboardScript(miss): %v", err)
	}
	cmdMiss := exec.Command("sh", "-c", missScript)
	cmdMiss.Env = append(os.Environ(), "PATH="+stubBin+":"+os.Getenv("PATH"))
	cmdMiss.Stdin = bytes.NewReader(missingURI)
	if out, err := cmdMiss.CombinedOutput(); err == nil || !strings.Contains(string(out), "target file missing on remote") {
		t.Fatalf("expected missing staged file to fail, err=%v out=%s", err, string(out))
	}
	if _, err := os.Stat(xclipLog); err == nil {
		t.Fatal("xclip must NOT be invoked when a staged file is missing")
	}
}

func TestPushFileRespectsPerPushMaxFileBytesOverrideAboveStartupCap(t *testing.T) {
	td := t.TempDir()
	bigPath := filepath.Join(td, "override.bin")
	payload := bytes.Repeat([]byte("Z"), 8192)
	if err := os.WriteFile(bigPath, payload, 0600); err != nil {
		t.Fatal(err)
	}
	sha := sha256Hex(payload)
	pf := PreparedFile{
		LocalPath: bigPath,
		Name:      "override.bin",
		Size:      int64(len(payload)),
		SHA256:    sha,
	}

	// Capture the generated remote script from DockerSender/SystemSSHSender when daemon startup
	// cfg.MaxFileBytes is tiny (1024) but per-push override is larger (16384).
	var gotScript string
	fakeExec := func(_ context.Context, script string, stdin []byte) (string, error) {
		gotScript = script
		return fmt.Sprintf("OK_FILE %d %s\n", len(stdin), sha), nil
	}
	res, err := pushFileWithRunner(context.Background(), "/tmp/cac-clip/files", 16384, pf, payload, fakeExec)
	if err != nil {
		t.Fatalf("pushFileWithRunner with 16384 override failed: %v", err)
	}
	if res.Bytes != int64(len(payload)) || !strings.Contains(gotScript, "16384") {
		t.Fatalf("expected script to carry 16384 limit, got bytes=%d script=%q", res.Bytes, gotScript)
	}
	// Smaller startup limit (1024) fails if override is omitted (0), proving override is honored!
	if _, err := pushFileWithRunner(context.Background(), "/tmp/cac-clip/files", 1024, pf, payload, fakeExec); !errors.Is(err, ErrFileTooLarge) {
		t.Fatalf("expected ErrFileTooLarge with 1024 limit, got: %v", err)
	}

	// End-to-end syncFilesWithDedup passes effMaxFile into FileSender.PushFile.
	sender := newMockImageAndFileSender()
	out, err := syncFilesWithDedup(context.Background(), sender, "/tmp/cac-clip/files", []PreparedFile{pf}, 16384, true, nil)
	if err != nil {
		t.Fatalf("syncFilesWithDedup(16384): %v", err)
	}
	if out.UploadedFiles != 1 || out.UploadedBytes != int64(len(payload)) {
		t.Fatalf("unexpected syncFilesWithDedup outcome: %+v", out)
	}
}

func TestValidateWindowsLocalFilePathBlocksUNCAndDevices(t *testing.T) {
	// Standard local Windows drive paths are always accepted.
	for _, okPath := range []string{
		`C:\Users\alice\photo.png`,
		`D:\work\notes.txt`,
		`C:/Users/alice/doc.pdf`,
	} {
		if err := validateWindowsLocalFilePath(okPath, false); err != nil {
			t.Fatalf("expected local path %q allowed, got: %v", okPath, err)
		}
	}

	// UNC network paths are blocked by default, and permitted only when explicitly opted in.
	for _, uncPath := range []string{
		`\\fileserver\share\report.pdf`,
		`//fileserver/share/report.pdf`,
		`\\?\UNC\fileserver\share\report.pdf`,
		`//?/UNC/fileserver/share/report.pdf`,
	} {
		if err := validateWindowsLocalFilePath(uncPath, false); !errors.Is(err, ErrNetworkPathBlocked) {
			t.Fatalf("expected UNC path %q blocked by default, got: %v", uncPath, err)
		}
		if err := validateWindowsLocalFilePath(uncPath, true); err != nil {
			t.Fatalf("expected UNC path %q allowed with allowNetworkPaths=true, got: %v", uncPath, err)
		}
	}

	// Device/namespace paths and reserved DOS device names are ALWAYS blocked (even with allowNetworkPaths=true).
	for _, devPath := range []string{
		`\\.\PhysicalDrive0`,
		`//./pipe/secret`,
		`\??\C:\Windows\win.ini`,
		`\\?\Volume{00000000-0000-0000-0000-000000000000}\file`,
		`C:\tmp\CON`,
		`C:\tmp\aux.txt`,
		`C:\tmp\NUL`,
		`C:\tmp\COM1`,
		`C:\tmp\LPT9.log`,
	} {
		for _, allowNet := range []bool{false, true} {
			if err := validateWindowsLocalFilePath(devPath, allowNet); !errors.Is(err, ErrNetworkPathBlocked) {
				t.Fatalf("expected device path %q blocked (allowNet=%v), got: %v", devPath, allowNet, err)
			}
		}
	}
}

func TestPreparePayloadBoundedEnforcesTimeout(t *testing.T) {
	blockCh := make(chan struct{})
	defer close(blockCh)

	start := time.Now()
	_, err := preparePayloadBounded(context.Background(), 40*time.Millisecond, func() (ClipboardPayload, error) {
		<-blockCh
		return ClipboardPayload{}, nil
	})
	if err == nil || !strings.Contains(err.Error(), "timed out") {
		t.Fatalf("expected timeout error from preparePayloadBounded, got: %v", err)
	}
	if time.Since(start) > 2*time.Second {
		t.Fatalf("preparePayloadBounded took too long to time out: %s", time.Since(start))
	}
}

func TestBuildRemotePushFilesBatchScript_EndToEndAndDedupCacheNoOpWrite(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX sh batch test runs on Unix hosts")
	}
	shBin, err := exec.LookPath("sh")
	if err != nil {
		t.Skip("sh not found")
	}
	tmp := remoteScriptTestDir(t)
	remoteDir := filepath.Join(tmp, "batch-files")

	p1 := bytes.Repeat([]byte{0x00, 0xff, 'A', 'B'}, 20000) // 80 KiB (> 64 KiB block + remainder + NULs)
	p2 := []byte{}                                          // 0-byte file in middle
	p3 := []byte("third file with $USER & spaces\n")
	sha1, sha2, sha3 := sha256Hex(p1), sha256Hex(p2), sha256Hex(p3)

	uploads := []BatchFileUpload{
		{File: PreparedFile{Name: "bin-80k.dat", Size: int64(len(p1)), SHA256: sha1}, Reader: bytes.NewReader(p1)},
		{File: PreparedFile{Name: "empty.txt", Size: 0, SHA256: sha2}, Reader: bytes.NewReader(p2)},
		{File: PreparedFile{Name: "doc $USER (3).txt", Size: int64(len(p3)), SHA256: sha3}, Reader: bytes.NewReader(p3)},
	}
	runSh := func(ctx context.Context, script string, stdin io.Reader) (string, error) {
		cmd := exec.CommandContext(ctx, shBin, "-c", script)
		cmd.Stdin = stdin
		out, cerr := cmd.CombinedOutput()
		return string(out), cerr
	}

	results, err := pushFilesBatchWithRunner(context.Background(), remoteDir, DefaultMaxFileBytes, uploads, runSh)
	if err != nil {
		t.Fatalf("pushFilesBatchWithRunner failed: %v", err)
	}
	if len(results) != 3 {
		t.Fatalf("expected 3 results, got %d", len(results))
	}
	for i, want := range [][]byte{p1, p2, p3} {
		got, rerr := os.ReadFile(results[i].RemotePath)
		if rerr != nil || !bytes.Equal(got, want) {
			t.Fatalf("batch file %d content mismatch: got %d bytes err=%v, want %d bytes", i, len(got), rerr, len(want))
		}
	}

	// Trailing unexpected bytes after framed batch must fail closed.
	specs := []RemoteBatchFileSpec{
		{SHAPrefix: sha3[:16], SafeName: "only.txt", Size: int64(len(p3)), SHA256: sha3},
	}
	script, err := BuildRemotePushFilesBatchScript(remoteDir, specs, DefaultMaxFileBytes)
	if err != nil {
		t.Fatal(err)
	}
	if out, err := runSh(context.Background(), script, bytes.NewReader(append(append([]byte{}, p3...), 'X'))); err == nil || !strings.Contains(out, "unexpected trailing bytes") {
		t.Fatalf("expected trailing byte rejection, got err=%v output=%q", err, out)
	}

	// RecordFiles unchanged dedup hit must skip disk rewrite (mtime unchanged).
	cachePath := filepath.Join(tmp, "last-sync.json")
	cache := loadDedupCache(cachePath)
	fileSpecs := []RemoteFileSpec{{RemotePath: results[2].RemotePath, Size: int64(len(p3)), SHA256: sha3}}
	uriSHA := sha256Hex(buildURIList([]string{results[2].RemotePath}))
	cache.RecordFiles("ssh:test@127.0.0.1:22", ":99", uriSHA, fileSpecs, int64(len(p3)))
	oldTime := time.Now().Add(-time.Hour)
	if err := os.Chtimes(cachePath, oldTime, oldTime); err != nil {
		t.Fatal(err)
	}
	cache.RecordFiles("ssh:test@127.0.0.1:22", ":99", uriSHA, fileSpecs, int64(len(p3)))
	st, err := os.Stat(cachePath)
	if err != nil {
		t.Fatal(err)
	}
	if !st.ModTime().Equal(oldTime) {
		t.Fatalf("expected unchanged RecordFiles call to skip rewriting cache file (mtime changed %v -> %v)", oldTime, st.ModTime())
	}
}

func TestV0241CodexReviewFixes_RemoteDisplayAtomicBatchAndDedupBudget(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX sh test requires Unix shell")
	}
	shPath, err := exec.LookPath("sh")
	if err != nil {
		t.Skip("sh not available")
	}
	tmp := remoteScriptTestDir(t)

	// 1. P1 #1: resolveRemoteDisplaySnippet must NOT mangle `%%` inside _read_env_val via fmt.Sprintf.
	envFile := filepath.Join(tmp, "runtime.env")
	if err := os.WriteFile(envFile, []byte("export DISPLAY=\":99\"\nexport XAUTHORITY='/tmp/xauth-file'\n"), 0600); err != nil {
		t.Fatal(err)
	}
	snippet := resolveRemoteDisplaySnippet("")
	probeScript := snippet + fmt.Sprintf("\nprintf 'D=%%s|X=%%s\\n' \"$(_read_env_val %s 'export DISPLAY=')\" \"$(_read_env_val %s 'export XAUTHORITY=')\"\n",
		shellSingleQuote(envFile), shellSingleQuote(envFile))
	cmd := exec.Command(shPath, "-c", probeScript)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("_read_env_val probe failed: %v (out=%q)", err, string(out))
	}
	if got := strings.TrimSpace(string(out)); got != "D=:99|X=/tmp/xauth-file" {
		t.Fatalf("_read_env_val truncated values: got %q, want %q", got, "D=:99|X=/tmp/xauth-file")
	}

	// 2. P2 #7: Batch upload stages all files before committing; failure on file 2 leaves 0 files committed on disk.
	remoteDir := filepath.Join(tmp, "atomic-batch")
	f1 := []byte("first-file-payload")
	f2 := []byte("second-file-payload")
	sha1 := sha256Hex(f1)
	badSHA2 := strings.Repeat("0", 64)
	specs := []RemoteBatchFileSpec{
		{SHAPrefix: sha1[:16], SafeName: "first.txt", Size: int64(len(f1)), SHA256: sha1},
		{SHAPrefix: badSHA2[:16], SafeName: "second.txt", Size: int64(len(f2)), SHA256: badSHA2},
	}
	batchScript, err := BuildRemotePushFilesBatchScript(remoteDir, specs, DefaultMaxFileBytes)
	if err != nil {
		t.Fatal(err)
	}
	bcmd := exec.Command(shPath, "-c", batchScript)
	bcmd.Stdin = bytes.NewReader(append(append([]byte{}, f1...), f2...))
	if out, berr := bcmd.CombinedOutput(); berr == nil || !bytes.Contains(out, []byte("batch file 1 SHA-256 mismatch")) {
		t.Fatalf("expected second file digest rejection, got err=%v output=%q", berr, out)
	}
	if _, statErr := os.Stat(filepath.Join(remoteDir, sha1[:16], "first.txt")); !os.IsNotExist(statErr) {
		t.Fatalf("expected file 1 NOT to be committed when file 2 failed, statErr=%v", statErr)
	}

	// 3. P2 #13: writeDedupCacheFile enforces maxDedupCacheBytes so loadDedupCache always succeeds.
	oversizeRecs := make(map[string]dedupRecord)
	for ti := 0; ti < maxDedupTargets; ti++ {
		target := fmt.Sprintf("ssh:user@host%d.example.com:22", ti)
		filesMap := make(map[string]fileDedupRecord, maxDedupFilesPerTarget)
		for fi := 0; fi < maxDedupFilesPerTarget; fi++ {
			rp := fmt.Sprintf("/tmp/cac-clip/files/%016x/%s-%02d.txt", fi, strings.Repeat("longname", 20), fi)
			filesMap[rp] = fileDedupRecord{
				RemotePath:    rp,
				SHA256:        sha1,
				Bytes:         123,
				UpdatedAtUnix: int64(1000 + ti*100 + fi),
			}
		}
		oversizeRecs[target] = dedupRecord{
			Target:        target,
			UpdatedAtUnix: int64(2000 + ti),
			Files:         filesMap,
		}
	}
	cacheFile := filepath.Join(tmp, "budget-cache.json")
	if err := writeDedupCacheFile(cacheFile, oversizeRecs); err != nil {
		t.Fatalf("writeDedupCacheFile oversize: %v", err)
	}
	info, err := os.Stat(cacheFile)
	if err != nil {
		t.Fatal(err)
	}
	if info.Size() > maxDedupCacheBytes {
		t.Fatalf("dedup cache file size %d exceeds loader limit %d", info.Size(), maxDedupCacheBytes)
	}
	reloaded := loadDedupCache(cacheFile)
	if len(reloaded.records) == 0 {
		t.Fatal("expected loadDedupCache to reload trimmed cache without dropping all state")
	}
}
