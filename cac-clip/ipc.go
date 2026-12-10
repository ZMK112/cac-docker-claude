package main

import (
	"bufio"
	"context"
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
	return strings.TrimSpace(s)
}

func handleTriggerConn(
	c net.Conn,
	maxBytes int,
	onTrigger func() string,
	onPushPNG func([]byte) string,
) {
	defer c.Close()
	if maxBytes <= 0 {
		maxBytes = MaxImageBytes
	}
	_ = c.SetDeadline(time.Now().Add(ipcSocketTimeout))
	r := bufio.NewReader(c)
	line, _ := r.ReadString('\n')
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
		if n > maxBytes {
			_, _ = fmt.Fprintf(c, "ERR image size %d exceeds maximum %d bytes\n", n, maxBytes)
			return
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
	if maxBytes <= 0 {
		maxBytes = MaxImageBytes
	}
	if err := os.MkdirAll(filepath.Dir(sockPath), 0700); err != nil {
		return nil, err
	}
	_ = os.Remove(sockPath)
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return nil, fmt.Errorf("listen trigger socket %s: %w", sockPath, err)
	}
	_ = os.Chmod(sockPath, 0600)

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go handleTriggerConn(conn, maxBytes, onTrigger, onPushPNG)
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
	reply, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil {
		return "", true, err
	}
	reply = strings.TrimSpace(reply)
	if strings.HasPrefix(reply, "ERR ") {
		return reply, true, fmt.Errorf("%s", strings.TrimPrefix(reply, "ERR "))
	}
	return reply, true, nil
}
