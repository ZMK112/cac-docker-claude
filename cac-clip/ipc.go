package main

import (
	"bufio"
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
	onPushPNG func([]byte) string,
) {
	handleTriggerConnWithQuota(c, maxBytes, nil, onTrigger, onPushPNG)
}

func handleTriggerConnWithQuota(
	c net.Conn,
	maxBytes int,
	payloadQuota chan struct{},
	onTrigger func() string,
	onPushPNG func([]byte) string,
) {
	defer c.Close()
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
			reply := sanitizeSocketReply(onTrigger())
			_, _ = fmt.Fprintln(c, reply)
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
	case strings.HasPrefix(cmd, "push-png "):
		if onPushPNG == nil {
			_, _ = fmt.Fprintln(c, "ERR raw PNG socket push unsupported")
			return
		}
		rawLen := strings.TrimSpace(strings.TrimPrefix(cmd, "push-png "))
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
		buf := make([]byte, n)
		if _, err := io.ReadFull(r, buf); err != nil {
			_, _ = fmt.Fprintf(c, "ERR failed reading PNG payload: %s\n", sanitizeSocketReply(err.Error()))
			return
		}
		reply := sanitizeSocketReply(onPushPNG(buf))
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
	onPushPNG func([]byte) string,
) (func(), error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return func() {}, nil
	}
	effMax := effectiveMaxPNGBytes(maxBytes)
	dir := filepath.Dir(sockPath)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	_ = os.Remove(sockPath)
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

	stop := func() {
		_ = ln.Close()
		_ = os.Remove(sockPath)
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
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(ipcSocketTimeout))
	if _, err := fmt.Fprintf(conn, "push-png %d\n", len(pngData)); err != nil {
		return "", true, err
	}
	if _, err := conn.Write(pngData); err != nil {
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
