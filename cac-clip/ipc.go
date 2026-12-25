package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	ipcSocketTimeout          = 185 * time.Second
	CurrentIPCProtocolVersion = 2
)

var ErrLegacyDaemonIPC = errors.New("running cac-clip daemon uses an older IPC protocol that does not support macOS target options; restart or upgrade the daemon")

// ipcDaemonInfo reports the active daemon's target identity and clipboard policy over the local Unix socket.
type ipcDaemonInfo struct {
	IPCVersion int      `json:"ipc_version"`
	Target     string   `json:"target"`
	TargetOS   TargetOS `json:"target_os"`
	AllowText  bool     `json:"allow_text"`
	NoText     bool     `json:"no_text"`
}

// ipcPushFilesRequest is sent over the local 0600 same-UID Unix socket to ask the
// running daemon to sync local file path(s) (or local clipboard with overrides)
// over its persistent SSH/Docker transport.
type ipcPushFilesRequest struct {
	Paths         []string `json:"paths,omitempty"`
	RemoteDir     string   `json:"remote_dir,omitempty"`
	MaxFileBytes  int64    `json:"max_file_bytes,omitempty"`
	Force         bool     `json:"force,omitempty"`
	FromClipboard bool     `json:"from_clipboard,omitempty"`
	TargetOS      string   `json:"target_os,omitempty"`
	NoText        *bool    `json:"no_text,omitempty"`
}

func sanitizeSocketReply(s string) string {
	s = strings.ReplaceAll(s, "\r", " ")
	s = strings.ReplaceAll(s, "\n", " ")
	s = strings.TrimSpace(s)
	if len(s) > MaxIPCLineBytes-32 {
		s = s[:MaxIPCLineBytes-32]
	}
	return s
}

func handleTriggerConn(
	c net.Conn,
	maxBytes int,
	onTrigger func(bool) string,
	onPushPNG func([]byte, bool, bool) string,
) {
	handleTriggerConnWithFiles(c, maxBytes, nil, onTrigger, onPushPNG, nil)
}

func handleTriggerConnWithQuota(
	c net.Conn,
	maxBytes int,
	payloadQuota chan struct{},
	onTrigger func(bool) string,
	onPushPNG func([]byte, bool, bool) string,
) {
	handleTriggerConnWithFiles(c, maxBytes, payloadQuota, onTrigger, onPushPNG, nil)
}

func handleTriggerConnWithFiles(
	c net.Conn,
	maxBytes int,
	payloadQuota chan struct{},
	onTrigger func(bool) string,
	onPushPNG func([]byte, bool, bool) string,
	onPushFiles func(ipcPushFilesRequest) string,
) {
	handleTriggerConnWithInfo(c, maxBytes, payloadQuota, onTrigger, onPushPNG, onPushFiles, nil)
}

func handleTriggerConnWithInfo(
	c net.Conn,
	maxBytes int,
	payloadQuota chan struct{},
	onTrigger func(bool) string,
	onPushPNG func([]byte, bool, bool) string,
	onPushFiles func(ipcPushFilesRequest) string,
	onInfo func() ipcDaemonInfo,
) {
	defer c.Close()
	if err := verifyUnixPeerUID(c); err != nil {
		_, _ = fmt.Fprintf(c, "ERR %s\n", sanitizeSocketReply(err.Error()))
		return
	}
	effMax := effectiveMaxPNGBytes(maxBytes)
	_ = c.SetDeadline(time.Now().Add(ipcSocketTimeout))
	r := bufio.NewReaderSize(c, 1024)
	line, err := readBoundedLine(r, MaxIPCLineBytes)
	if err != nil {
		if errors.Is(err, ErrIPCLineTooLong) {
			_, _ = fmt.Fprintln(c, "ERR command line too long")
			return
		}
		if errors.Is(err, io.EOF) && strings.TrimSpace(line) == "" {
			// Ignore zero-byte health probes / connect-and-close checks without triggering a sync.
			return
		}
		_, _ = fmt.Fprintf(c, "ERR failed reading IPC command: %s\n", sanitizeSocketReply(err.Error()))
		return
	}
	cmd := strings.TrimSpace(line)
	switch {
	case cmd == "", cmd == "push", cmd == "push force":
		force := cmd == "push force"
		reply := sanitizeSocketReply(onTrigger(force))
		_, _ = fmt.Fprintln(c, reply)
	case cmd == "ping":
		_, _ = fmt.Fprintln(c, "OK pong")
	case cmd == "info":
		if onInfo == nil {
			_, _ = fmt.Fprintln(c, "ERR unknown command")
			return
		}
		info := onInfo()
		if info.IPCVersion <= 0 {
			info.IPCVersion = CurrentIPCProtocolVersion
		}
		rawInfo, merr := json.Marshal(info)
		if merr != nil {
			_, _ = fmt.Fprintln(c, "ERR failed encoding daemon info")
			return
		}
		_, _ = fmt.Fprintf(c, "OK %s\n", sanitizeSocketReply(string(rawInfo)))
	case strings.HasPrefix(cmd, "push-png "), strings.HasPrefix(cmd, "push-png-exact "):
		if onPushPNG == nil {
			_, _ = fmt.Fprintln(c, "ERR raw PNG socket push unsupported")
			return
		}
		fields := strings.Fields(cmd)
		if len(fields) < 2 || len(fields) > 3 {
			_, _ = fmt.Fprintln(c, "ERR invalid PNG command")
			return
		}
		skipCompress := fields[0] == "push-png-exact"
		force := false
		if len(fields) == 3 {
			if fields[2] != "force" {
				_, _ = fmt.Fprintln(c, "ERR unknown push-png option")
				return
			}
			force = true
		}
		n, err := strconv.Atoi(fields[1])
		if err != nil || n <= 0 {
			_, _ = fmt.Fprintln(c, "ERR invalid PNG byte length")
			return
		}
		ipcCap := effMax
		if !skipCompress {
			ipcCap = int(rawInputCapBytes(effMax))
		}
		if n > ipcCap {
			_, _ = fmt.Fprintf(c, "ERR image size %d exceeds maximum %d bytes\n", n, ipcCap)
			return
		}
		var releaseQuota func()
		if payloadQuota != nil {
			select {
			case payloadQuota <- struct{}{}:
				released := false
				releaseQuota = func() {
					if !released {
						released = true
						<-payloadQuota
					}
				}
				defer releaseQuota()
			default:
				_, _ = fmt.Fprintln(c, "ERR sync already in progress")
				return
			}
		}
		// Read incrementally so a bogus "push-png 26214400" header followed by EOF
		// cannot force an upfront 25 MiB heap allocation.
		var payloadBuf bytes.Buffer
		if _, err := io.Copy(&payloadBuf, io.LimitReader(r, int64(n))); err != nil {
			if releaseQuota != nil {
				releaseQuota()
			}
			_, _ = fmt.Fprintf(c, "ERR failed reading PNG payload: %s\n", sanitizeSocketReply(err.Error()))
			return
		}
		if payloadBuf.Len() != n {
			if releaseQuota != nil {
				releaseQuota()
			}
			_, _ = fmt.Fprintf(c, "ERR truncated PNG payload: got %d of %d bytes\n", payloadBuf.Len(), n)
			return
		}
		reply := sanitizeSocketReply(onPushPNG(payloadBuf.Bytes(), skipCompress, force))
		// Release quota BEFORE sending the reply so an immediate follow-up client request
		// never races with our deferred return and sees spurious "ERR sync already in progress".
		if releaseQuota != nil {
			releaseQuota()
		}
		_, _ = fmt.Fprintln(c, reply)
	case strings.HasPrefix(cmd, "push-files "):
		if onPushFiles == nil {
			_, _ = fmt.Fprintln(c, "ERR file socket push unsupported")
			return
		}
		fields := strings.Fields(cmd)
		if len(fields) != 2 {
			_, _ = fmt.Fprintln(c, "ERR invalid push-files command")
			return
		}
		n, err := strconv.Atoi(fields[1])
		if err != nil || n <= 0 {
			_, _ = fmt.Fprintln(c, "ERR invalid push-files byte length")
			return
		}
		if n > MaxFileListClipboardBytes {
			_, _ = fmt.Fprintf(c, "ERR push-files payload size %d exceeds maximum %d bytes\n", n, MaxFileListClipboardBytes)
			return
		}
		var releaseQuota func()
		if payloadQuota != nil {
			select {
			case payloadQuota <- struct{}{}:
				released := false
				releaseQuota = func() {
					if !released {
						released = true
						<-payloadQuota
					}
				}
				defer releaseQuota()
			default:
				_, _ = fmt.Fprintln(c, "ERR sync already in progress")
				return
			}
		}
		var payloadBuf bytes.Buffer
		if _, err := io.Copy(&payloadBuf, io.LimitReader(r, int64(n))); err != nil {
			if releaseQuota != nil {
				releaseQuota()
			}
			_, _ = fmt.Fprintf(c, "ERR failed reading push-files payload: %s\n", sanitizeSocketReply(err.Error()))
			return
		}
		if payloadBuf.Len() != n {
			if releaseQuota != nil {
				releaseQuota()
			}
			_, _ = fmt.Fprintf(c, "ERR truncated push-files payload: got %d of %d bytes\n", payloadBuf.Len(), n)
			return
		}
		var req ipcPushFilesRequest
		if err := json.Unmarshal(payloadBuf.Bytes(), &req); err != nil {
			if releaseQuota != nil {
				releaseQuota()
			}
			_, _ = fmt.Fprintf(c, "ERR invalid push-files JSON: %s\n", sanitizeSocketReply(err.Error()))
			return
		}
		if !req.FromClipboard && len(req.Paths) == 0 {
			if releaseQuota != nil {
				releaseQuota()
			}
			_, _ = fmt.Fprintln(c, "ERR push-files requires at least one path")
			return
		}
		if len(req.Paths) > MaxFilesPerSync*4 {
			if releaseQuota != nil {
				releaseQuota()
			}
			_, _ = fmt.Fprintf(c, "ERR too many file paths (%d)\n", len(req.Paths))
			return
		}
		if req.RemoteDir != "" {
			if _, verr := validateRemoteDir(req.RemoteDir); verr != nil {
				if releaseQuota != nil {
					releaseQuota()
				}
				_, _ = fmt.Fprintf(c, "ERR %s\n", sanitizeSocketReply(verr.Error()))
				return
			}
		}
		if req.MaxFileBytes < 0 || req.MaxFileBytes > MaxHardFileBytes {
			if releaseQuota != nil {
				releaseQuota()
			}
			_, _ = fmt.Fprintf(c, "ERR invalid max_file_bytes %d (must be 1..%d)\n", req.MaxFileBytes, MaxHardFileBytes)
			return
		}
		reply := sanitizeSocketReply(onPushFiles(req))
		if releaseQuota != nil {
			releaseQuota()
		}
		_, _ = fmt.Fprintln(c, reply)
	default:
		_, _ = fmt.Fprintln(c, "ERR unknown command")
	}
}

func startTriggerSocket(
	ctx context.Context,
	sockPath string,
	maxBytes int,
	onTrigger func(bool) string,
	onPushPNG func([]byte, bool, bool) string,
) (func(), error) {
	return startTriggerSocketWithFiles(ctx, sockPath, maxBytes, onTrigger, onPushPNG, nil)
}

func startTriggerSocketWithFiles(
	ctx context.Context,
	sockPath string,
	maxBytes int,
	onTrigger func(bool) string,
	onPushPNG func([]byte, bool, bool) string,
	onPushFiles func(ipcPushFilesRequest) string,
) (func(), error) {
	return startTriggerSocketWithInfo(ctx, sockPath, maxBytes, onTrigger, onPushPNG, onPushFiles, nil)
}

func startTriggerSocketWithInfo(
	ctx context.Context,
	sockPath string,
	maxBytes int,
	onTrigger func(bool) string,
	onPushPNG func([]byte, bool, bool) string,
	onPushFiles func(ipcPushFilesRequest) string,
	onInfo func() ipcDaemonInfo,
) (func(), error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return func() {}, nil
	}
	effMax := effectiveMaxPNGBytes(maxBytes)
	dir := filepath.Dir(sockPath)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}

	var (
		ln        net.Listener
		ownedInfo os.FileInfo
	)
	if err := withTriggerSocketLock(sockPath, func() error {
		if info, lerr := os.Lstat(sockPath); lerr == nil {
			if info.Mode()&os.ModeSocket == 0 {
				return fmt.Errorf("refusing to remove non-socket path %s", sockPath)
			}
			alive, stale, perr := probeTriggerSocketState(sockPath)
			if alive {
				return fmt.Errorf("trigger socket %s is already active (another cac-clip instance is running)", sockPath)
			}
			if !stale {
				return fmt.Errorf("refusing to remove trigger socket %s: could not confirm stale endpoint: %w", sockPath, perr)
			}
			if rerr := os.Remove(sockPath); rerr != nil {
				return fmt.Errorf("remove stale trigger socket %s: %w", sockPath, rerr)
			}
		} else if !os.IsNotExist(lerr) {
			return fmt.Errorf("stat trigger socket %s: %w", sockPath, lerr)
		}

		listener, lerr := net.Listen("unix", sockPath)
		if lerr != nil {
			return fmt.Errorf("listen trigger socket %s: %w", sockPath, lerr)
		}
		// Disable Go's automatic unlink-on-Close so stop() only unlinks sockPath
		// inside the lock after verifying inode ownership via os.SameFile.
		if uln, ok := listener.(*net.UnixListener); ok {
			uln.SetUnlinkOnClose(false)
		}
		if cerr := os.Chmod(sockPath, 0600); cerr != nil {
			_ = listener.Close()
			_ = os.Remove(sockPath)
			return fmt.Errorf("chmod trigger socket %s: %w", sockPath, cerr)
		}
		fi, serr := os.Lstat(sockPath)
		if serr != nil {
			_ = listener.Close()
			_ = os.Remove(sockPath)
			return fmt.Errorf("stat bound trigger socket %s: %w", sockPath, serr)
		}
		ln = listener
		ownedInfo = fi
		return nil
	}); err != nil {
		return nil, err
	}

	connSem := make(chan struct{}, MaxConcurrentIPCConns)
	payloadQuota := make(chan struct{}, 1)

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			select {
			case connSem <- struct{}{}:
				go func(c net.Conn) {
					defer func() { <-connSem }()
					handleTriggerConnWithInfo(c, effMax, payloadQuota, onTrigger, onPushPNG, onPushFiles, onInfo)
				}(conn)
			default:
				_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
				_, _ = fmt.Fprintln(conn, "ERR too many concurrent IPC connections")
				_ = conn.Close()
			}
		}
	}()

	var stopOnce sync.Once
	stop := func() {
		stopOnce.Do(func() {
			_ = ln.Close()
			_ = withTriggerSocketLock(sockPath, func() error {
				if curInfo, serr := os.Lstat(sockPath); serr == nil && ownedInfo != nil && os.SameFile(ownedInfo, curInfo) {
					_ = os.Remove(sockPath)
				}
				return nil
			})
		})
	}
	go func() {
		<-ctx.Done()
		stop()
	}()
	return stop, nil
}

func sendTriggerOnConn(conn net.Conn) (string, bool, error) {
	return sendTriggerWithForceOnConn(conn, false)
}

func sendTriggerWithForceOnConn(conn net.Conn, force bool) (string, bool, error) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(ipcSocketTimeout))
	cmd := "push"
	if force {
		cmd = "push force"
	}
	if _, err := fmt.Fprintln(conn, cmd); err != nil {
		return "", true, err
	}
	return readSocketReply(conn)
}

func sendPushPNGOnConn(conn net.Conn, pngData []byte) (string, bool, error) {
	return sendPushPNGWithHeaderOnConn(conn, "push-png", pngData, false)
}

func sendPushPNGExactOnConn(conn net.Conn, pngData []byte) (string, bool, error) {
	return sendPushPNGWithHeaderOnConn(conn, "push-png-exact", pngData, false)
}

func sendPushPNGExactWithForceOnConn(conn net.Conn, pngData []byte, force bool) (string, bool, error) {
	return sendPushPNGWithHeaderOnConn(conn, "push-png-exact", pngData, force)
}

func sendPushPNGWithHeaderOnConn(conn net.Conn, verb string, pngData []byte, force bool) (string, bool, error) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(ipcSocketTimeout))
	var hdr string
	if force {
		hdr = fmt.Sprintf("%s %d force\n", verb, len(pngData))
	} else {
		hdr = fmt.Sprintf("%s %d\n", verb, len(pngData))
	}
	if _, err := io.WriteString(conn, hdr); err != nil {
		return "", true, err
	}
	if _, err := conn.Write(pngData); err != nil {
		// Server may have rejected the header (e.g. oversize) and closed the connection
		// immediately after writing an ERR line; prefer that structured error over EPIPE.
		if reply, used, rerr := readSocketReply(conn); rerr != nil && strings.HasPrefix(reply, "ERR ") {
			return reply, used, rerr
		}
		return "", true, err
	}
	return readSocketReply(conn)
}

func tryTriggerViaSocket(sockPath string, force bool) (string, bool, error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return "", false, nil
	}
	conn, err := net.DialTimeout("unix", sockPath, 800*time.Millisecond)
	if err != nil {
		return "", false, nil
	}
	return sendTriggerWithForceOnConn(conn, force)
}

func tryPushPNGViaSocket(sockPath string, pngData []byte) (string, bool, error) {
	return tryPushPNGWithForceViaSocket(sockPath, pngData, false)
}

func tryPushPNGWithForceViaSocket(sockPath string, pngData []byte, force bool) (string, bool, error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return "", false, nil
	}
	conn, err := net.DialTimeout("unix", sockPath, 800*time.Millisecond)
	if err != nil {
		return "", false, nil
	}
	return sendPushPNGWithHeaderOnConn(conn, "push-png", pngData, force)
}

func tryPushPNGExactViaSocket(sockPath string, pngData []byte, force bool) (string, bool, error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return "", false, nil
	}
	conn, err := net.DialTimeout("unix", sockPath, 800*time.Millisecond)
	if err != nil {
		return "", false, nil
	}
	return sendPushPNGExactWithForceOnConn(conn, pngData, force)
}

func sendPushFilesOnConn(conn net.Conn, req ipcPushFilesRequest) (string, bool, error) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(ipcSocketTimeout))
	body, err := json.Marshal(req)
	if err != nil {
		return "", true, err
	}
	hdr := fmt.Sprintf("push-files %d\n", len(body))
	if _, err := io.WriteString(conn, hdr); err != nil {
		return "", true, err
	}
	if _, err := conn.Write(body); err != nil {
		if reply, used, rerr := readSocketReply(conn); rerr != nil && strings.HasPrefix(reply, "ERR ") {
			return reply, used, rerr
		}
		return "", true, err
	}
	return readSocketReply(conn)
}

func tryPushFilesViaSocket(sockPath string, req ipcPushFilesRequest) (string, bool, error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return "", false, nil
	}
	conn, err := net.DialTimeout("unix", sockPath, 800*time.Millisecond)
	if err != nil {
		return "", false, nil
	}
	return sendPushFilesOnConn(conn, req)
}

func sendQueryInfoOnConn(conn net.Conn) (ipcDaemonInfo, bool, bool, error) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := fmt.Fprintln(conn, "info"); err != nil {
		return ipcDaemonInfo{}, true, false, err
	}
	reply, used, err := readSocketReply(conn)
	if err != nil {
		if strings.Contains(strings.ToLower(err.Error()), "unknown command") {
			return ipcDaemonInfo{}, used, true, ErrLegacyDaemonIPC
		}
		return ipcDaemonInfo{}, used, false, err
	}
	if !strings.HasPrefix(reply, "OK ") {
		return ipcDaemonInfo{}, used, false, fmt.Errorf("unexpected info reply: %q", reply)
	}
	var info ipcDaemonInfo
	if jerr := json.Unmarshal([]byte(strings.TrimSpace(strings.TrimPrefix(reply, "OK "))), &info); jerr != nil {
		return ipcDaemonInfo{}, used, false, fmt.Errorf("invalid daemon info JSON: %w", jerr)
	}
	return info, true, false, nil
}

func tryQueryDaemonInfoViaSocket(sockPath string) (ipcDaemonInfo, bool, bool, error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return ipcDaemonInfo{}, false, false, nil
	}
	conn, err := net.DialTimeout("unix", sockPath, 800*time.Millisecond)
	if err != nil {
		return ipcDaemonInfo{}, false, false, nil
	}
	return sendQueryInfoOnConn(conn)
}

func readSocketReply(conn net.Conn) (string, bool, error) {
	reply, err := readBoundedLine(bufio.NewReaderSize(conn, 1024), MaxIPCLineBytes)
	if err != nil {
		return "", true, err
	}
	reply = strings.TrimSpace(reply)
	if strings.HasPrefix(reply, "ERR ") {
		return reply, true, fmt.Errorf("%s", strings.TrimPrefix(reply, "ERR "))
	}
	return reply, true, nil
}
