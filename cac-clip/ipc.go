package main

import (
	"bufio"
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

func startTriggerSocket(ctx context.Context, sockPath string, onTrigger func() string) (func(), error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return func() {}, nil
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
			go func(c net.Conn) {
				defer c.Close()
				_ = c.SetDeadline(time.Now().Add(15 * time.Second))
				r := bufio.NewReader(c)
				line, _ := r.ReadString('\n')
				cmd := strings.TrimSpace(line)
				switch cmd {
				case "", "push":
					reply := onTrigger()
					_, _ = fmt.Fprintln(c, reply)
				case "ping":
					_, _ = fmt.Fprintln(c, "OK pong")
				default:
					_, _ = fmt.Fprintln(c, "ERR unknown command")
				}
			}(conn)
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

func tryTriggerViaSocket(sockPath string) (string, bool, error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return "", false, nil
	}
	conn, err := net.DialTimeout("unix", sockPath, 800*time.Millisecond)
	if err != nil {
		return "", false, nil
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(15 * time.Second))
	if _, err := fmt.Fprintln(conn, "push"); err != nil {
		return "", true, err
	}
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
