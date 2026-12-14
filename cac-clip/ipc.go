package main

import (
	"bufio"
	"bytes"
	"context"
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

const ipcSocketTimeout = 35 * time.Second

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
	onTrigger func() string,
	onPushPNG func([]byte, bool) string,
) {
	handleTriggerConnWithQuota(c, maxBytes, nil, onTrigger, onPushPNG)
}

func handleTriggerConnWithQuota(
	c net.Conn,
	maxBytes int,
	payloadQuota chan struct{},
	onTrigger func() string,
	onPushPNG func([]byte, bool) string,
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
	case cmd == "", cmd == "push":
		reply := sanitizeSocketReply(onTrigger())
		_, _ = fmt.Fprintln(c, reply)
	case cmd == "ping":
		_, _ = fmt.Fprintln(c, "OK pong")
	case strings.HasPrefix(cmd, "push-png "), strings.HasPrefix(cmd, "push-png-exact "):
		if onPushPNG == nil {
			_, _ = fmt.Fprintln(c, "ERR raw PNG socket push unsupported")
			return
		}
		skipCompress := strings.HasPrefix(cmd, "push-png-exact ")
		var rawLen string
		if skipCompress {
			rawLen = strings.TrimSpace(strings.TrimPrefix(cmd, "push-png-exact "))
		} else {
			rawLen = strings.TrimSpace(strings.TrimPrefix(cmd, "push-png "))
		}
		n, err := strconv.Atoi(rawLen)
		if err != nil || n <= 0 {
			_, _ = fmt.Fprintln(c, "ERR invalid PNG byte length")
			return
		}
		if n > effMax {
			_, _ = fmt.Fprintf(c, "ERR image size %d exceeds maximum %d bytes\n", n, effMax)
			return
		}
		if payloadQuota != nil {
			select {
			case payloadQuota <- struct{}{}:
				defer func() { <-payloadQuota }()
			default:
				_, _ = fmt.Fprintln(c, "ERR sync already in progress")
				return
			}
		}
		// Read incrementally so a bogus "push-png 26214400" header followed by EOF
		// cannot force an upfront 25 MiB heap allocation.
		var payloadBuf bytes.Buffer
		if _, err := io.Copy(&payloadBuf, io.LimitReader(r, int64(n))); err != nil {
			_, _ = fmt.Fprintf(c, "ERR failed reading PNG payload: %s\n", sanitizeSocketReply(err.Error()))
			return
		}
		if payloadBuf.Len() != n {
			_, _ = fmt.Fprintf(c, "ERR truncated PNG payload: got %d of %d bytes\n", payloadBuf.Len(), n)
			return
		}
		reply := sanitizeSocketReply(onPushPNG(payloadBuf.Bytes(), skipCompress))
		_, _ = fmt.Fprintln(c, reply)
	default:
		_, _ = fmt.Fprintln(c, "ERR unknown command")
	}
}

func startTriggerSocket(
	ctx context.Context,
	sockPath string,
	maxBytes int,
	onTrigger func() string,
	onPushPNG func([]byte, bool) string,
) (func(), error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return func() {}, nil
	}
	effMax := effectiveMaxPNGBytes(maxBytes)
	dir := filepath.Dir(sockPath)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	if info, lerr := os.Lstat(sockPath); lerr == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return nil, fmt.Errorf("refusing to remove non-socket path %s", sockPath)
		}
		if rerr := os.Remove(sockPath); rerr != nil {
			return nil, fmt.Errorf("remove stale trigger socket %s: %w", sockPath, rerr)
		}
	} else if !os.IsNotExist(lerr) {
		return nil, fmt.Errorf("stat trigger socket %s: %w", sockPath, lerr)
	}
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return nil, fmt.Errorf("listen trigger socket %s: %w", sockPath, err)
	}
	if err := os.Chmod(sockPath, 0600); err != nil {
		_ = ln.Close()
		_ = os.Remove(sockPath)
		return nil, fmt.Errorf("chmod trigger socket %s: %w", sockPath, err)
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
					handleTriggerConnWithQuota(c, effMax, payloadQuota, onTrigger, onPushPNG)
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
			_ = os.Remove(sockPath)
		})
	}
	go func() {
		<-ctx.Done()
		stop()
	}()
	return stop, nil
}

func sendTriggerOnConn(conn net.Conn) (string, bool, error) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(ipcSocketTimeout))
	if _, err := fmt.Fprintln(conn, "push"); err != nil {
		return "", true, err
	}
	return readSocketReply(conn)
}

func sendPushPNGOnConn(conn net.Conn, pngData []byte) (string, bool, error) {
	return sendPushPNGWithHeaderOnConn(conn, "push-png", pngData)
}

func sendPushPNGExactOnConn(conn net.Conn, pngData []byte) (string, bool, error) {
	return sendPushPNGWithHeaderOnConn(conn, "push-png-exact", pngData)
}

func sendPushPNGWithHeaderOnConn(conn net.Conn, verb string, pngData []byte) (string, bool, error) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(ipcSocketTimeout))
	if _, err := fmt.Fprintf(conn, "%s %d\n", verb, len(pngData)); err != nil {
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

func tryTriggerViaSocket(sockPath string) (string, bool, error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return "", false, nil
	}
	conn, err := net.DialTimeout("unix", sockPath, 800*time.Millisecond)
	if err != nil {
		return "", false, nil
	}
	return sendTriggerOnConn(conn)
}

func tryPushPNGViaSocket(sockPath string, pngData []byte) (string, bool, error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return "", false, nil
	}
	conn, err := net.DialTimeout("unix", sockPath, 800*time.Millisecond)
	if err != nil {
		return "", false, nil
	}
	return sendPushPNGOnConn(conn, pngData)
}

func tryPushPNGExactViaSocket(sockPath string, pngData []byte) (string, bool, error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return "", false, nil
	}
	conn, err := net.DialTimeout("unix", sockPath, 800*time.Millisecond)
	if err != nil {
		return "", false, nil
	}
	return sendPushPNGExactOnConn(conn, pngData)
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
