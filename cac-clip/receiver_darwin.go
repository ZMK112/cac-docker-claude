//go:build darwin

package main

import (
	"context"
	"encoding/xml"
	"errors"
	"flag"
	"fmt"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const macReceiverLaunchAgentLabel = "com.cac.clip.receiver"

func macReceiverAppSupportDir() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return "", errors.New("cannot determine home directory")
	}
	return filepath.Join(home, "Library", "Application Support", "cac-clip"), nil
}

func macReceiverInboxDir() (string, error) {
	base, err := macReceiverAppSupportDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(base, "inbox"), nil
}

func macReceiverSocketPath() (string, error) {
	base, err := macReceiverAppSupportDir()
	if err != nil {
		return "", err
	}
	p := filepath.Join(base, "receiver.sock")
	// macOS sockaddr_un.sun_path is capped at 104 bytes; fall back to a short 0700 per-UID dir if needed.
	if len(p) >= 100 {
		p = filepath.Join("/tmp", fmt.Sprintf("cac-clip-recv-%d", os.Geteuid()), "r.sock")
	}
	return p, nil
}

func macReceiverPlistPath() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return "", errors.New("cannot determine home directory")
	}
	return filepath.Join(home, "Library", "LaunchAgents", macReceiverLaunchAgentLabel+".plist"), nil
}

func macReceiverLogPath() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return "", errors.New("cannot determine home directory")
	}
	return filepath.Join(home, "Library", "Logs", "cac-clip-receiver.log"), nil
}

// runReceiveSubcommand handles `cac-clip receive --stdio` (and diagnostic `--probe`).
// Runs directly on the locked main OS thread (init() in hotkey_darwin.go pins thread 0).
func runReceiveSubcommand(args []string) int {
	fs := flag.NewFlagSet("cac-clip receive", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	var (
		stdio  bool
		probe  bool
		direct bool
	)
	fs.BoolVar(&stdio, "stdio", false, "Serve one framed clipboard request on stdin/stdout")
	fs.BoolVar(&probe, "probe", false, "Print local macOS GUI session and Path A/B status without mutating clipboard")
	fs.BoolVar(&direct, "direct", false, "Bypass Path B LaunchAgent socket and use Path A directly")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		return 2
	}

	if probe {
		return runMacReceiverStatus()
	}
	if !stdio {
		fmt.Fprintln(os.Stderr, "error: receive requires --stdio or --probe")
		return 2
	}

	if !darwinReceiverHasCGO {
		backend := newDarwinPasteboardBackend("direct", nil)
		inbox, _ := macReceiverInboxDir()
		engine := newMacReceiverEngine(macReceiverConfig{
			InboxDir:    inbox,
			Limits:      DefaultMacLimits(),
			Platform:    "darwin",
			Arch:        runtime.GOARCH,
			Version:     Version,
			SessionPath: "direct",
			Backend:     backend,
		})
		_ = engine.HandleStream(os.Stdin, os.Stdout)
		return 0
	}

	// Single path per batch: if the user's GUI-domain LaunchAgent socket (Path B) is live
	// and owned by current euid, forward strictly to Path B and never write directly here.
	if !direct {
		if sockPath, err := macReceiverSocketPath(); err == nil {
			forwarded, ferr := forwardMacStreamToSocket(sockPath, os.Stdin, os.Stdout)
			if forwarded {
				if ferr != nil {
					fmt.Fprintf(os.Stderr, "receiver agent forward error: %s\n", sanitizeDiagnosticText(ferr.Error(), 200))
					return 1
				}
				return 0
			}
		}
	}

	// Path A: handle directly in-process on locked main OS thread.
	inbox, err := macReceiverInboxDir()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		return 1
	}
	engine := newMacReceiverEngine(macReceiverConfig{
		InboxDir:    inbox,
		Limits:      DefaultMacLimits(),
		Platform:    "darwin",
		Arch:        runtime.GOARCH,
		Version:     Version,
		SessionPath: "direct",
		Backend:     newDarwinPasteboardBackend("direct", nil),
		LogFn: func(line string) {
			logLine("mac-receive %s", line)
		},
	})
	if err := engine.HandleStream(os.Stdin, os.Stdout); err != nil {
		fmt.Fprintf(os.Stderr, "receiver error: %s\n", sanitizeDiagnosticText(err.Error(), 200))
		return 1
	}
	return 0
}

// runReceiverSubcommand handles `cac-clip receiver install|status|uninstall|serve`.
func runReceiverSubcommand(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "Usage: cac-clip receiver <install|status|uninstall|serve>")
		return 2
	}
	switch args[0] {
	case "install":
		return runMacReceiverInstall()
	case "status":
		return runMacReceiverStatus()
	case "uninstall":
		return runMacReceiverUninstall()
	case "serve":
		return runMacReceiverServe()
	case "-h", "--help", "help":
		fmt.Println("Usage: cac-clip receiver <install|status|uninstall|serve>")
		return 0
	default:
		fmt.Fprintf(os.Stderr, "error: unknown receiver action %q (expected install, status, uninstall, or serve)\n", args[0])
		return 2
	}
}

func runMacReceiverServe() int {
	if !darwinReceiverHasCGO {
		fmt.Fprintln(os.Stderr, "error: macOS clipboard receiver requires building with CGO_ENABLED=1")
		return 1
	}
	runtime.LockOSThread()

	inbox, err := macReceiverInboxDir()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		return 1
	}
	sockPath, err := macReceiverSocketPath()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		return 1
	}

	ctx, stopSignals := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stopSignals()

	// Dispatch all AppKit / CoreGraphics calls strictly onto OS thread 0.
	// serveMacReceiverSocket waits for all active handlers before returning on serveErrCh,
	// so mainQueue stays serviced for the entire lifetime of every connection.
	mainQueue := make(chan func(), 16)
	execOnMain := func(fn func()) {
		done := make(chan struct{})
		mainQueue <- func() {
			defer close(done)
			fn()
		}
		<-done
	}

	engine := newMacReceiverEngine(macReceiverConfig{
		InboxDir:    inbox,
		Limits:      DefaultMacLimits(),
		Platform:    "darwin",
		Arch:        runtime.GOARCH,
		Version:     Version,
		SessionPath: "agent",
		Backend:     newDarwinPasteboardBackend("agent", execOnMain),
		LogFn: func(line string) {
			logLine("mac-receiver-agent %s", line)
		},
	})

	serveErrCh := make(chan error, 1)
	go func() {
		serveErrCh <- serveMacReceiverSocket(ctx, sockPath, engine)
	}()

	var serveErr error
	for {
		select {
		case fn := <-mainQueue:
			fn()
		case serveErr = <-serveErrCh:
			if serveErr != nil {
				fmt.Fprintf(os.Stderr, "error: receiver socket failed: %v\n", serveErr)
				return 1
			}
			return 0
		}
	}
}

func renderReceiverLaunchAgentPlist(exePath, logPath string) (string, error) {
	var b strings.Builder
	esc := func(s string) string {
		var eb strings.Builder
		_ = xml.EscapeText(&eb, []byte(s))
		return eb.String()
	}
	b.WriteString(`<?xml version="1.0" encoding="UTF-8"?>` + "\n")
	b.WriteString(`<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">` + "\n")
	b.WriteString(`<plist version="1.0">` + "\n<dict>\n")
	fmt.Fprintf(&b, "  <key>Label</key>\n  <string>%s</string>\n", esc(macReceiverLaunchAgentLabel))
	b.WriteString("  <key>ProgramArguments</key>\n  <array>\n")
	fmt.Fprintf(&b, "    <string>%s</string>\n", esc(exePath))
	b.WriteString("    <string>receiver</string>\n")
	b.WriteString("    <string>serve</string>\n")
	b.WriteString("  </array>\n")
	b.WriteString("  <key>LimitLoadToSessionType</key>\n  <string>Aqua</string>\n")
	b.WriteString("  <key>RunAtLoad</key>\n  <true/>\n")
	b.WriteString("  <key>KeepAlive</key>\n  <true/>\n")
	fmt.Fprintf(&b, "  <key>StandardErrorPath</key>\n  <string>%s</string>\n", esc(logPath))
	b.WriteString("</dict>\n</plist>\n")
	return b.String(), nil
}

func runMacReceiverInstall() int {
	if !darwinReceiverHasCGO {
		fmt.Fprintln(os.Stderr, "error: cannot install receiver agent from a non-CGO binary; install a CGO-enabled Darwin cac-clip binary first")
		return 1
	}
	exePath, err := os.Executable()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: resolve executable path: %v\n", err)
		return 1
	}
	if realPath, err := filepath.EvalSymlinks(exePath); err == nil {
		exePath = realPath
	}

	plistPath, err := macReceiverPlistPath()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		return 1
	}
	logPath, err := macReceiverLogPath()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		return 1
	}
	appDir, err := macReceiverAppSupportDir()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		return 1
	}
	if err := os.MkdirAll(appDir, 0700); err != nil {
		fmt.Fprintf(os.Stderr, "error: create %s: %v\n", appDir, err)
		return 1
	}
	if err := os.MkdirAll(filepath.Dir(plistPath), 0755); err != nil {
		fmt.Fprintf(os.Stderr, "error: create LaunchAgents dir: %v\n", err)
		return 1
	}
	if err := os.MkdirAll(filepath.Dir(logPath), 0755); err != nil {
		fmt.Fprintf(os.Stderr, "error: create Logs dir: %v\n", err)
		return 1
	}

	plistContent, err := renderReceiverLaunchAgentPlist(exePath, logPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: render plist: %v\n", err)
		return 1
	}
	if err := os.WriteFile(plistPath, []byte(plistContent), 0644); err != nil {
		fmt.Fprintf(os.Stderr, "error: write %s: %v\n", plistPath, err)
		return 1
	}

	domain := "gui/" + strconv.Itoa(os.Geteuid())
	serviceTarget := domain + "/" + macReceiverLaunchAgentLabel
	// Unload any previous instance cleanly before bootstrapping the updated plist.
	_ = exec.Command("launchctl", "bootout", serviceTarget).Run()

	out, err := exec.Command("launchctl", "bootstrap", domain, plistPath).CombinedOutput()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: launchctl bootstrap %s failed: %v (%s)\n", domain, err, strings.TrimSpace(string(out)))
		fmt.Fprintln(os.Stderr, "hint: run 'cac-clip receiver install' from an active logged-in macOS GUI user session (not headless SSH)")
		return 1
	}

	sockPath, _ := macReceiverSocketPath()
	ready := false
	for i := 0; i < 30; i++ {
		if conn, derr := net.DialTimeout("unix", sockPath, 200*time.Millisecond); derr == nil {
			_ = conn.Close()
			ready = true
			break
		}
		time.Sleep(100 * time.Millisecond)
	}

	fmt.Printf("Installed macOS clipboard receiver LaunchAgent (%s)\n", serviceTarget)
	fmt.Printf("  Plist:  %s\n", plistPath)
	fmt.Printf("  Socket: %s (%s)\n", sockPath, map[bool]string{true: "active", false: "starting"}[ready])
	fmt.Printf("  Log:    %s\n", logPath)
	return 0
}

func runMacReceiverUninstall() int {
	plistPath, err := macReceiverPlistPath()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		return 1
	}
	sockPath, _ := macReceiverSocketPath()
	inboxDir, _ := macReceiverInboxDir()

	domain := "gui/" + strconv.Itoa(os.Geteuid())
	serviceTarget := domain + "/" + macReceiverLaunchAgentLabel
	_ = exec.Command("launchctl", "bootout", serviceTarget).Run()
	if err := os.Remove(plistPath); err != nil && !os.IsNotExist(err) {
		fmt.Fprintf(os.Stderr, "warning: remove %s: %v\n", plistPath, err)
	}
	if sockPath != "" {
		_ = os.Remove(sockPath)
		_ = os.Remove(sockPath + ".lock")
	}

	fmt.Printf("Uninstalled macOS clipboard receiver LaunchAgent (%s)\n", serviceTarget)
	if inboxDir != "" {
		if entries, rerr := os.ReadDir(inboxDir); rerr == nil {
			batchCount := 0
			for _, e := range entries {
				if e.IsDir() && !strings.HasPrefix(e.Name(), ".") {
					batchCount++
				}
			}
			if batchCount > 0 {
				fmt.Printf("Note: %d received file batch(es) remain in %s (review and remove manually if no longer needed)\n", batchCount, inboxDir)
			}
		}
	}
	return 0
}

func runMacReceiverStatus() int {
	plistPath, _ := macReceiverPlistPath()
	sockPath, _ := macReceiverSocketPath()
	inboxDir, _ := macReceiverInboxDir()

	directSt := newDarwinPasteboardBackend("direct", nil).CheckSession()
	plistInstalled := false
	if _, err := os.Stat(plistPath); err == nil {
		plistInstalled = true
	}
	agentActive := false
	if sockPath != "" {
		if conn, err := net.DialTimeout("unix", sockPath, 500*time.Millisecond); err == nil {
			_ = conn.Close()
			agentActive = true
		}
	}

	batchCount := 0
	var inboxBytes int64
	if inboxDir != "" {
		if entries, err := os.ReadDir(inboxDir); err == nil {
			for _, ent := range entries {
				if !ent.IsDir() || strings.HasPrefix(ent.Name(), ".") {
					continue
				}
				batchCount++
				_ = filepath.Walk(filepath.Join(inboxDir, ent.Name()), func(_ string, info os.FileInfo, werr error) error {
					if werr == nil && info != nil && info.Mode().IsRegular() {
						inboxBytes += info.Size()
					}
					return nil
				})
			}
		}
	}

	fmt.Printf("cac-clip macOS receiver status (%s, %s/%s, cgo=%v)\n", Version, runtime.GOOS, runtime.GOARCH, darwinReceiverHasCGO)
	fmt.Printf("  Direct session (Path A): available=%v reason=%s\n", directSt.Available, directSt.Reason)
	if directSt.Hint != "" {
		fmt.Printf("  Hint:                    %s\n", directSt.Hint)
	}
	fmt.Printf("  LaunchAgent (Path B):    installed=%v socket_active=%v\n", plistInstalled, agentActive)
	fmt.Printf("  Plist:                   %s\n", plistPath)
	fmt.Printf("  Socket:                  %s\n", sockPath)
	fmt.Printf("  Inbox:                   %s (%d batch(es), %s)\n", inboxDir, batchCount, formatBytes64(inboxBytes))
	return 0
}
