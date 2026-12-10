package main

import (
	"context"
	"fmt"
	"strings"
)

// PushResult describes a completed image transfer to the remote X11 clipboard.
type PushResult struct {
	Display string
	Bytes   int
}

// Sender transmits PNG clipboard payloads to a remote Linux X11 display.
type Sender interface {
	Name() string
	Check(ctx context.Context) (display string, err error)
	PushPNG(ctx context.Context, pngData []byte) (PushResult, error)
	Close() error
}

func parseRemoteOKLine(out string, fallbackBytes int) PushResult {
	res := PushResult{Display: ":99", Bytes: fallbackBytes}
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 2 && fields[0] == "OK" {
			res.Display = fields[1]
			return res
		}
	}
	return res
}

func parseRemoteReadyLine(out string) (string, error) {
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 2 && fields[0] == "READY" {
			return fields[1], nil
		}
	}
	return "", fmt.Errorf("unexpected remote check output: %q", strings.TrimSpace(out))
}
