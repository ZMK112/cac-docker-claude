package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// PushResult describes a verified image transfer to the remote X11 clipboard.
type PushResult struct {
	Display string
	Bytes   int
	SHA256  string
}

// Sender transmits PNG clipboard payloads to a remote Linux X11 display.
type Sender interface {
	Name() string
	Check(ctx context.Context) (display string, err error)
	PushPNG(ctx context.Context, pngData []byte) (PushResult, error)
	Close() error
}

// ClipboardChecker is an optional Sender capability that verifies whether the
// remote X11 clipboard already holds an image/png matching expectedSHA256.
type ClipboardChecker interface {
	HasPNG(ctx context.Context, expectedSHA256 string) (display string, match bool, err error)
}

// SplitTimeoutClipboardChecker is an optional ClipboardChecker extension that separates
// connection/interactive-auth context from the bounded remote clipboard probe timeout.
type SplitTimeoutClipboardChecker interface {
	HasPNGWithTimeout(connectCtx context.Context, probeTimeout time.Duration, expectedSHA256 string) (display string, match bool, err error)
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func parseRemoteOKLine(out string, expectedBytes int, expectedSHA256 string) (PushResult, error) {
	expSHA := strings.ToLower(strings.TrimSpace(expectedSHA256))
	var okLines [][]string
	for _, rawLine := range strings.Split(strings.TrimSpace(out), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) > 0 && fields[0] == "OK" {
			okLines = append(okLines, fields)
		}
	}

	if len(okLines) == 0 {
		return PushResult{}, fmt.Errorf("missing remote OK receipt in output: %q", strings.TrimSpace(out))
	}
	if len(okLines) > 1 {
		return PushResult{}, fmt.Errorf("ambiguous remote output: expected single OK receipt, got %d", len(okLines))
	}

	fields := okLines[0]
	if len(fields) != 4 {
		return PushResult{}, fmt.Errorf("malformed remote OK receipt %q (expected: OK <display> <bytes> <sha256>)", strings.Join(fields, " "))
	}

	disp, err := validateDisplayOverride(fields[1])
	if err != nil || disp == "" {
		return PushResult{}, fmt.Errorf("invalid display in remote OK receipt: %q", fields[1])
	}

	gotBytes, err := strconv.Atoi(fields[2])
	if err != nil || gotBytes <= 0 {
		return PushResult{}, fmt.Errorf("invalid byte count in remote OK receipt: %q", fields[2])
	}
	if expectedBytes > 0 && gotBytes != expectedBytes {
		return PushResult{}, fmt.Errorf("remote receipt byte count mismatch: remote received %d bytes, expected %d", gotBytes, expectedBytes)
	}

	gotSHA := strings.ToLower(fields[3])
	if !validSHA256Re.MatchString(gotSHA) {
		return PushResult{}, fmt.Errorf("invalid SHA-256 digest in remote OK receipt: %q", fields[3])
	}
	if expSHA != "" && gotSHA != expSHA {
		return PushResult{}, fmt.Errorf("remote receipt SHA-256 mismatch: remote got %s, expected %s", gotSHA, expSHA)
	}

	return PushResult{
		Display: disp,
		Bytes:   gotBytes,
		SHA256:  gotSHA,
	}, nil
}

func parseRemoteReadyLine(out string) (string, error) {
	var readyLines [][]string
	for _, rawLine := range strings.Split(strings.TrimSpace(out), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) > 0 && fields[0] == "READY" {
			readyLines = append(readyLines, fields)
		}
	}
	if len(readyLines) == 0 {
		return "", fmt.Errorf("unexpected remote check output: %q", strings.TrimSpace(out))
	}
	if len(readyLines) > 1 {
		return "", fmt.Errorf("ambiguous remote check output: multiple READY lines")
	}
	fields := readyLines[0]
	if len(fields) != 2 {
		return "", fmt.Errorf("malformed remote READY receipt: %q", strings.Join(fields, " "))
	}
	disp, err := validateDisplayOverride(fields[1])
	if err != nil || disp == "" {
		return "", fmt.Errorf("invalid display in remote READY receipt: %q", fields[1])
	}
	return disp, nil
}

type remoteScriptRunner func(ctx context.Context, script string, stdinData []byte) (string, error)

func checkWithRunner(ctx context.Context, display string, run remoteScriptRunner) (string, error) {
	script, err := BuildRemotePingScript(display)
	if err != nil {
		return "", err
	}
	out, err := run(ctx, script, nil)
	if err != nil {
		return "", err
	}
	return parseRemoteReadyLine(out)
}

func pushPNGWithRunner(ctx context.Context, display string, maxBytes int, pngData []byte, run remoteScriptRunner) (PushResult, error) {
	if len(pngData) == 0 {
		return PushResult{}, ErrNoImage
	}
	expectedSHA := sha256Hex(pngData)
	effMax := effectiveMaxPNGBytes(maxBytes)
	script, err := BuildRemotePushScript(display, len(pngData), expectedSHA, effMax)
	if err != nil {
		return PushResult{}, err
	}
	out, err := run(ctx, script, pngData)
	if err != nil {
		return PushResult{}, err
	}
	return parseRemoteOKLine(out, len(pngData), expectedSHA)
}

func parseRemoteHasPNGLine(out string, expectedSHA256 string) (string, bool, error) {
	expSHA := strings.ToLower(strings.TrimSpace(expectedSHA256))
	var lines [][]string
	for _, rawLine := range strings.Split(strings.TrimSpace(out), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) > 0 && (fields[0] == "HIT" || fields[0] == "MISS") {
			lines = append(lines, fields)
		}
	}
	if len(lines) != 1 {
		return "", false, fmt.Errorf("unexpected remote clipboard check output: %q", strings.TrimSpace(out))
	}
	fields := lines[0]
	switch fields[0] {
	case "HIT":
		if len(fields) != 3 {
			return "", false, fmt.Errorf("malformed remote HIT receipt: %q", strings.Join(fields, " "))
		}
		disp, err := validateDisplayOverride(fields[1])
		if err != nil || disp == "" {
			return "", false, fmt.Errorf("invalid display in remote HIT receipt: %q", fields[1])
		}
		gotSHA := strings.ToLower(fields[2])
		if !validSHA256Re.MatchString(gotSHA) || (expSHA != "" && gotSHA != expSHA) {
			return disp, false, nil
		}
		return disp, true, nil
	case "MISS":
		if len(fields) != 2 {
			return "", false, fmt.Errorf("malformed remote MISS receipt: %q", strings.Join(fields, " "))
		}
		disp, err := validateDisplayOverride(fields[1])
		if err != nil || disp == "" {
			return "", false, fmt.Errorf("invalid display in remote MISS receipt: %q", fields[1])
		}
		return disp, false, nil
	default:
		return "", false, fmt.Errorf("unexpected remote clipboard check status: %q", fields[0])
	}
}

func hasPNGWithRunner(ctx context.Context, display string, expectedSHA256 string, run remoteScriptRunner) (string, bool, error) {
	script, err := BuildRemoteHasPNGScript(display, expectedSHA256)
	if err != nil {
		return "", false, err
	}
	out, err := run(ctx, script, nil)
	if err != nil {
		return "", false, err
	}
	return parseRemoteHasPNGLine(out, expectedSHA256)
}
