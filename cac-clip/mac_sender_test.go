package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"image/color"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

type mockSSHExecHandler func(command string, stdin []byte, ch ssh.Channel) (exitCode uint32, dropConn bool)

type mockMacSSHServer struct {
	hostSigner ssh.Signer
	handler    mockSSHExecHandler

	mu        sync.Mutex
	conns     []net.Conn
	dialCount atomic.Int32
}

func newMockMacSSHServer(t *testing.T, handler mockSSHExecHandler) *mockMacSSHServer {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate host key: %v", err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("signer: %v", err)
	}
	return &mockMacSSHServer{
		hostSigner: signer,
		handler:    handler,
	}
}

func (s *mockMacSSHServer) dialHook() func(ctx context.Context, addr string) (net.Conn, error) {
	return func(ctx context.Context, addr string) (net.Conn, error) {
		cConn, sConn := newBufferedConnPair(22)
		s.dialCount.Add(1)
		s.mu.Lock()
		s.conns = append(s.conns, sConn)
		s.mu.Unlock()
		go s.serveConn(sConn)
		return cConn, nil
	}
}

func (s *mockMacSSHServer) closeAllServerConns() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, c := range s.conns {
		_ = c.Close()
	}
	s.conns = nil
}

func (s *mockMacSSHServer) serveConn(raw net.Conn) {
	defer raw.Close()
	cfg := &ssh.ServerConfig{
		PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			return &ssh.Permissions{}, nil
		},
	}
	cfg.AddHostKey(s.hostSigner)
	sConn, chans, reqs, err := ssh.NewServerConn(raw, cfg)
	if err != nil {
		return
	}
	defer sConn.Close()
	go ssh.DiscardRequests(reqs)

	for newChan := range chans {
		if newChan.ChannelType() != "session" {
			_ = newChan.Reject(ssh.UnknownChannelType, "unknown")
			continue
		}
		ch, chReqs, err := newChan.Accept()
		if err != nil {
			continue
		}
		go func(ch ssh.Channel, chReqs <-chan *ssh.Request) {
			defer ch.Close()
			for req := range chReqs {
				if req.Type != "exec" {
					if req.WantReply {
						_ = req.Reply(false, nil)
					}
					continue
				}
				if len(req.Payload) < 4 {
					_ = req.Reply(false, nil)
					return
				}
				cmdLen := binary.BigEndian.Uint32(req.Payload[:4])
				if int(4+cmdLen) > len(req.Payload) {
					_ = req.Reply(false, nil)
					return
				}
				cmd := string(req.Payload[4 : 4+cmdLen])
				_ = req.Reply(true, nil)

				stdinData, _ := io.ReadAll(ch)
				code, drop := s.handler(cmd, stdinData, ch)
				if drop {
					_ = sConn.Close()
					return
				}
				var status [4]byte
				binary.BigEndian.PutUint32(status[:], code)
				_, _ = ch.SendRequest("exit-status", false, status[:])
				return
			}
		}(ch, chReqs)
	}
}

func newTestAdaptiveSender(t *testing.T, srv *mockMacSSHServer, targetOS TargetOS) (*AdaptiveSSHSender, *PersistentSSHSender) {
	t.Helper()
	rawSender, err := NewSSHSender(SSHConfig{
		Target:      "dev@127.0.0.1:22",
		Password:    "test-pass",
		HostKeyMode: HostKeyIgnore,
		TargetOS:    TargetOSLinux,
	})
	if err != nil {
		t.Fatalf("NewSSHSender: %v", err)
	}
	ps := rawSender.(*PersistentSSHSender)
	ps.dialTCPHook = srv.dialHook()
	ps.isInteractiveHook = func() bool { return false }
	cfg := ps.cfg
	cfg.TargetOS = targetOS
	return NewAdaptiveSSHSender(ps, ps, cfg), ps
}

func TestAdaptiveSSHSenderEndToEndMacOSReconnectAndDroppedReceipt(t *testing.T) {
	inbox := filepath.Join(t.TempDir(), "inbox")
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

	var (
		unameCalls  atomic.Int32
		helloCalls  atomic.Int32
		commitCalls atomic.Int32
		dropCommit  atomic.Bool
	)

	srv := newMockMacSSHServer(t, func(command string, stdin []byte, ch ssh.Channel) (uint32, bool) {
		switch command {
		case MacRemoteDetectOSCmd:
			unameCalls.Add(1)
			_, _ = io.WriteString(ch, "Darwin\n")
			return 0, false
		case MacRemoteReceiveCmd:
			var hdr MacRequestHeader
			if err := readMacFrameHeader(bytes.NewReader(stdin), &hdr, MaxMacHeaderBytes); err == nil {
				switch hdr.Op {
				case "hello":
					helloCalls.Add(1)
				case "commit":
					commitCalls.Add(1)
					if dropCommit.Load() {
						return 0, true // simulate abrupt SSH drop before receipt
					}
				}
			}
			var out bytes.Buffer
			_ = eng.HandleStream(bytes.NewReader(stdin), &out)
			_, _ = ch.Write(out.Bytes())
			return 0, false
		default:
			_, _ = io.WriteString(ch.Stderr(), "unexpected command: "+command)
			return 2, false
		}
	})

	sender, _ := newTestAdaptiveSender(t, srv, TargetOSAuto)
	defer sender.Close()

	ctx := context.Background()
	info, err := sender.CheckTarget(ctx)
	if err != nil {
		t.Fatalf("CheckTarget: %v", err)
	}
	if info.TargetOS != TargetOSMacOS || info.Platform != "darwin" || info.SessionPath != "agent" {
		t.Fatalf("unexpected TargetInfo: %+v", info)
	}
	if unameCalls.Load() != 1 || helloCalls.Load() != 1 {
		t.Fatalf("expected 1 uname and 1 hello, got uname=%d hello=%d", unameCalls.Load(), helloCalls.Load())
	}

	// Push text: should reuse cached capabilities without re-probing uname/hello.
	recText, err := sender.PushText(ctx, "hello remote Mac 中文 🚀")
	if err != nil || !recText.Committed {
		t.Fatalf("PushText failed: %+v err=%v", recText, err)
	}
	if unameCalls.Load() != 1 || helloCalls.Load() != 1 {
		t.Fatalf("expected capability cache reuse on same connection, got uname=%d hello=%d", unameCalls.Load(), helloCalls.Load())
	}

	// Push PNG screenshot.
	png := makeTestPNG(4, 4, color.RGBA{R: 255, G: 0, B: 0, A: 255})
	recPNG, err := sender.PushMacPNG(ctx, png, sha256Hex(png))
	if err != nil || !recPNG.Committed {
		t.Fatalf("PushMacPNG failed: %+v err=%v", recPNG, err)
	}

	// Push two local files -> then push 1 cached + 1 new (partial cache reuse).
	srcDir := t.TempDir()
	f1 := filepath.Join(srcDir, "one.txt")
	f2 := filepath.Join(srcDir, "two.jpg")
	f3 := filepath.Join(srcDir, "three.bin")
	_ = os.WriteFile(f1, []byte("file-one-contents"), 0600)
	_ = os.WriteFile(f2, png, 0600)
	_ = os.WriteFile(f3, []byte("file-three-contents"), 0600)

	prep1, err := preparePayloadFromPathsWithOptions([]string{f1, f2}, ClipboardReadOptions{
		MaxImageBytes:     MaxImageBytes,
		MaxFileBytes:      DefaultMaxFileBytes,
		SingleImageAsFile: true,
	})
	if err != nil {
		t.Fatalf("prepare 1: %v", err)
	}
	recFiles1, err := sender.PushMacFiles(ctx, prep1.Files, DefaultMaxFileBytes, false)
	if err != nil || recFiles1.Count != 2 || recFiles1.UploadedCount != 2 || recFiles1.ReusedCount != 0 {
		t.Fatalf("PushMacFiles 1 failed: %+v err=%v", recFiles1, err)
	}

	prep2, err := preparePayloadFromPathsWithOptions([]string{f2, f3}, ClipboardReadOptions{
		MaxImageBytes:     MaxImageBytes,
		MaxFileBytes:      DefaultMaxFileBytes,
		SingleImageAsFile: true,
	})
	if err != nil {
		t.Fatalf("prepare 2: %v", err)
	}
	recFiles2, err := sender.PushMacFiles(ctx, prep2.Files, DefaultMaxFileBytes, false)
	if err != nil || recFiles2.Count != 2 || recFiles2.UploadedCount != 1 || recFiles2.ReusedCount != 1 {
		t.Fatalf("PushMacFiles 2 (partial reuse) failed: %+v err=%v", recFiles2, err)
	}

	// Force server disconnect -> next push MUST reconnect and re-verify uname + hello!
	srv.closeAllServerConns()
	// Give the client reader/eviction path a moment to detect EOF if needed, or trigger on next call.
	time.Sleep(30 * time.Millisecond)
	_, _ = sender.PushText(ctx, "trigger-reconnect") // if half-open detected on exec, evicts client; next call re-verifies!
	recAfterReconn, err := sender.PushText(ctx, "after reconnect")
	if err != nil || !recAfterReconn.Committed {
		t.Fatalf("PushText after reconnect failed: %+v err=%v", recAfterReconn, err)
	}
	if helloCalls.Load() < 2 {
		t.Fatalf("expected reconnect to re-verify hello (>=2), got %d", helloCalls.Load())
	}

	// Simulate dropped connection mid-commit (no receipt): MUST return RESULT_UNKNOWN and NEVER auto-replay!
	beforeCommits := commitCalls.Load()
	dropCommit.Store(true)
	_, err = sender.PushText(ctx, "might-have-committed")
	dropCommit.Store(false)
	if !IsMacErrorCode(err, MacErrResultUnknown) {
		t.Fatalf("expected RESULT_UNKNOWN on dropped commit receipt, got %v", err)
	}
	if gotDelta := commitCalls.Load() - beforeCommits; gotDelta != 1 {
		t.Fatalf("commit MUST NOT auto-replay on RESULT_UNKNOWN: expected 1 attempt, got %d", gotDelta)
	}
}

func TestAdaptiveSSHSenderLinuxAutoAndMismatchAndMissingReceiver(t *testing.T) {
	// 1. Auto-detect Linux -> runs existing Linux X11 READY path, never invokes mac receiver.
	linuxSrv := newMockMacSSHServer(t, func(command string, stdin []byte, ch ssh.Channel) (uint32, bool) {
		if command == MacRemoteDetectOSCmd {
			_, _ = io.WriteString(ch, "Linux\n")
			return 0, false
		}
		if strings.HasPrefix(command, "sh -c ") {
			_, _ = io.WriteString(ch, "READY :99\n")
			return 0, false
		}
		return 1, false
	})
	autoSender, _ := newTestAdaptiveSender(t, linuxSrv, TargetOSAuto)
	defer autoSender.Close()

	info, err := autoSender.CheckTarget(context.Background())
	if err != nil || info.TargetOS != TargetOSLinux || info.Display != ":99" {
		t.Fatalf("auto Linux CheckTarget = %+v, %v", info, err)
	}
	// Refusing macOS text push on Linux target.
	if _, err := autoSender.PushText(context.Background(), "should not send"); err == nil {
		t.Fatalf("expected PushText on Linux target to fail")
	}

	// 2. Explicit --target-os macos against Linux host -> fails closed!
	mismatchSender, _ := newTestAdaptiveSender(t, linuxSrv, TargetOSMacOS)
	defer mismatchSender.Close()
	if _, err := mismatchSender.CheckTarget(context.Background()); err == nil || !strings.Contains(err.Error(), "mismatch") {
		t.Fatalf("expected target OS mismatch error, got %v", err)
	}

	// 3. Unknown OS (`FreeBSD`) -> fails closed!
	unknownSrv := newMockMacSSHServer(t, func(command string, stdin []byte, ch ssh.Channel) (uint32, bool) {
		_, _ = io.WriteString(ch, "FreeBSD\n")
		return 0, false
	})
	unknownSender, _ := newTestAdaptiveSender(t, unknownSrv, TargetOSAuto)
	defer unknownSender.Close()
	if _, err := unknownSender.CheckTarget(context.Background()); err == nil {
		t.Fatalf("expected unknown OS to fail closed")
	}

	// 4. Missing receiver binary on Darwin (exit 127) -> clear install guidance.
	missingSrv := newMockMacSSHServer(t, func(command string, stdin []byte, ch ssh.Channel) (uint32, bool) {
		if command == MacRemoteDetectOSCmd {
			_, _ = io.WriteString(ch, "Darwin\n")
			return 0, false
		}
		_, _ = io.WriteString(ch.Stderr(), "zsh:1: no such file or directory: /Users/dev/.cac/bin/cac-clip\n")
		return 127, false
	})
	missingSender, _ := newTestAdaptiveSender(t, missingSrv, TargetOSMacOS)
	defer missingSender.Close()
	if _, err := missingSender.CheckTarget(context.Background()); err == nil || !strings.Contains(err.Error(), "~/.cac/bin/cac-clip") {
		t.Fatalf("expected missing receiver hint, got %v", err)
	}

	// 5. Protocol version mismatch from receiver -> VERSION_MISMATCH.
	verSrv := newMockMacSSHServer(t, func(command string, stdin []byte, ch ssh.Channel) (uint32, bool) {
		if command == MacRemoteDetectOSCmd {
			_, _ = io.WriteString(ch, "Darwin\n")
			return 0, false
		}
		frame, _ := encodeMacFrameHeader(MacReceipt{
			ProtocolVersion: 99,
			OK:              true,
			Code:            MacErrOK,
			Platform:        "darwin",
		}, MaxMacReceiptBytes)
		_, _ = ch.Write(frame)
		return 0, false
	})
	verSender, _ := newTestAdaptiveSender(t, verSrv, TargetOSMacOS)
	defer verSender.Close()
	if _, err := verSender.CheckTarget(context.Background()); !IsMacErrorCode(err, MacErrVersionMismatch) {
		t.Fatalf("expected VERSION_MISMATCH, got %v", err)
	}
}

func TestSystemSSHSenderMacOSPathAndExit255ResultUnknown(t *testing.T) {
	dir := t.TempDir()
	fakeSSH := filepath.Join(dir, "fake-ssh")
	script := `#!/usr/bin/env python3
import json, os, struct, sys

# Last argument is the remote command.
cmd = sys.argv[-1]
if cmd == "uname -s":
    sys.stdout.write("Darwin\n")
    sys.exit(0)

raw = sys.stdin.buffer.read()
if len(raw) < 4:
    sys.exit(2)
hlen = struct.unpack(">I", raw[:4])[0]
hdr = json.loads(raw[4:4+hlen].decode("utf-8"))
op = hdr.get("op")
if op == "hello":
    rec = {
        "protocol_version": 1,
        "ok": True,
        "code": "OK",
        "receiver_version": "0.2.47",
        "platform": "darwin",
        "arch": "arm64",
        "session_state": "available",
        "session_path": "agent",
        "supported_kinds": ["text", "image", "files"],
        "limits": {
            "max_text_bytes": 1048576,
            "max_image_bytes": 26214400,
            "max_file_bytes": 52428800,
            "max_hard_file_bytes": 134217728,
            "max_total_file_bytes": 268435456,
            "max_files": 64,
        },
    }
    body = json.dumps(rec).encode("utf-8")
    sys.stdout.buffer.write(struct.pack(">I", len(body)) + body)
    sys.exit(0)

if op == "commit":
    if os.environ.get("FAKE_SSH_DROP") == "1":
        sys.exit(255)
    payload = raw[4+hlen:]
    rec = {
        "protocol_version": 1,
        "ok": True,
        "code": "OK",
        "request_id": hdr["request_id"],
        "kind": hdr["kind"],
        "count": 1,
        "verified_bytes": len(payload),
        "committed": True,
    }
    body = json.dumps(rec).encode("utf-8")
    sys.stdout.buffer.write(struct.pack(">I", len(body)) + body)
    sys.exit(0)
sys.exit(2)
`
	if err := os.WriteFile(fakeSSH, []byte(script), 0755); err != nil {
		t.Fatalf("write fake ssh: %v", err)
	}

	s, err := NewSSHSender(SSHConfig{
		Target:          "dev@mac-mini.local:22",
		UseSystemSSH:    true,
		SystemSSHBinary: fakeSSH,
		HostKeyMode:     HostKeyIgnore,
		TargetOS:        TargetOSMacOS,
	})
	if err != nil {
		t.Fatalf("NewSSHSender(system): %v", err)
	}
	defer s.Close()
	ms := s.(MacClipboardSender)

	info, err := ms.CheckTarget(context.Background())
	if err != nil || info.TargetOS != TargetOSMacOS {
		t.Fatalf("system ssh CheckTarget = %+v err=%v", info, err)
	}

	rec, err := ms.PushText(context.Background(), "system ssh hello")
	if err != nil || !rec.Committed {
		t.Fatalf("system ssh PushText = %+v err=%v", rec, err)
	}

	t.Setenv("FAKE_SSH_DROP", "1")
	_, err = ms.PushText(context.Background(), "drop test")
	if !IsMacErrorCode(err, MacErrResultUnknown) {
		t.Fatalf("expected RESULT_UNKNOWN on ssh exit 255 during commit, got %v", err)
	}
}

func TestIPCInfoAndLegacyDaemonDetection(t *testing.T) {
	// 1. New daemon replies with structured ipcDaemonInfo JSON.
	c1, s1 := newBufferedConnPair(1000)
	go handleTriggerConnWithInfo(s1, MaxImageBytes, nil,
		func(bool) string { return "OK" },
		nil, nil,
		func() ipcDaemonInfo {
			return ipcDaemonInfo{
				IPCVersion: CurrentIPCProtocolVersion,
				Target:     "ssh:dev@mac-mini.local:22",
				TargetOS:   TargetOSMacOS,
				AllowText:  true,
				NoText:     false,
			}
		},
	)
	info, used, legacy, err := sendQueryInfoOnConn(c1)
	if !used || legacy || err != nil {
		t.Fatalf("sendQueryInfoOnConn(new): used=%v legacy=%v err=%v", used, legacy, err)
	}
	if info.TargetOS != TargetOSMacOS || !info.AllowText || info.Target != "ssh:dev@mac-mini.local:22" {
		t.Fatalf("unexpected daemon info: %+v", info)
	}

	// 2. Legacy daemon (no info handler) replies ERR unknown command -> ErrLegacyDaemonIPC.
	c2, s2 := newBufferedConnPair(1001)
	go handleTriggerConn(s2, MaxImageBytes, func(bool) string { return "OK" }, nil)
	_, used, legacy, err = sendQueryInfoOnConn(c2)
	if !used || !legacy || !errors.Is(err, ErrLegacyDaemonIPC) {
		t.Fatalf("expected ErrLegacyDaemonIPC for legacy daemon, got used=%v legacy=%v err=%v", used, legacy, err)
	}
}
