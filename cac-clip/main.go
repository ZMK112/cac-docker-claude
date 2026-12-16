package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Version is set at build time via -ldflags "-X main.Version=...".
var Version = "dev"

func init() {
	// Keep goroutine 0 pinned to OS thread 0 so macOS Carbon RunApplicationEventLoop works reliably.
	runtime.LockOSThread()
}

type cliOptions struct {
	sshTarget           string
	sshUser             string
	sshPort             int
	sshIdentity         string
	sshConfig           string
	knownHosts          string
	hostKeyMode         string
	hostKeyModeExplicit bool
	insecureHostKey     bool
	passwordStdin       bool
	useSystemSSH        bool
	dockerContainer     string
	dockerUser          string
	cleanDockerEnv      bool
	display             string
	hotkey              string
	noHotkey            bool
	allowPasteHotkey    bool
	maxBytes                  int
	compressThresholdSpec     string
	compressThreshold         int
	compressThresholdExplicit bool
	socketPath                string
	filePath            string
	useStdin            bool
	shortVersion        bool
	allowNoImage        bool
	force               bool
}

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(args []string) int {
	subcmd := "daemon"
	rest := args

	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		switch args[0] {
		case "daemon", "push", "check", "validate", "version", "help":
			subcmd = args[0]
			rest = args[1:]
		default:
			fmt.Fprintf(os.Stderr, "error: unknown subcommand %q\n\n", args[0])
			printUsage()
			return 2
		}
	} else {
		for _, a := range args {
			if a == "-h" || a == "--help" {
				printUsage()
				return 0
			}
			if a == "-v" || a == "--version" {
				fmt.Printf("cac-clip %s (%s/%s)\n", Version, runtime.GOOS, runtime.GOARCH)
				return 0
			}
		}
	}

	if subcmd == "help" {
		printUsage()
		return 0
	}

	opts, err := parseFlags(subcmd, rest)
	if err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		return 2
	}

	if subcmd == "version" {
		if opts.shortVersion {
			fmt.Println(Version)
		} else {
			fmt.Printf("cac-clip %s (%s/%s)\n", Version, runtime.GOOS, runtime.GOARCH)
		}
		return 0
	}

	if subcmd == "validate" {
		if opts.compressThresholdExplicit {
			fmt.Println(opts.compressThreshold)
		}
		return 0
	}

	var (
		preloadedPNG          []byte
		preloadedIsCompressed bool
	)
	if subcmd == "push" && opts.socketPath != "" {
		if opts.filePath != "" || opts.useStdin || opts.compressThresholdExplicit {
			pngData, readErr := readImageForPush(opts)
			if readErr != nil {
				return reportPushReadError(readErr, opts.allowNoImage)
			}
			reply, used, sockErr := tryPushPNGExactViaSocket(opts.socketPath, pngData, opts.force)
			if used {
				if sockErr != nil {
					fmt.Fprintf(os.Stderr, "error: %v\n", sockErr)
					return 1
				}
				fmt.Println(reply)
				return 0
			}
			if opts.sshTarget == "" && opts.dockerContainer == "" {
				fmt.Fprintf(os.Stderr, "error: trigger socket %s is not active\n", opts.socketPath)
				return 1
			}
			preloadedPNG = pngData
			preloadedIsCompressed = true
		} else {
			reply, used, sockErr := tryTriggerViaSocket(opts.socketPath, opts.force)
			if used {
				if sockErr != nil {
					fmt.Fprintf(os.Stderr, "error: %v\n", sockErr)
					return 1
				}
				if strings.HasPrefix(reply, "SKIP ") {
					return reportPushReadError(ErrNoImage, opts.allowNoImage)
				}
				fmt.Println(reply)
				return 0
			}
			if opts.sshTarget == "" && opts.dockerContainer == "" {
				fmt.Fprintf(os.Stderr, "error: trigger socket %s is not active\n", opts.socketPath)
				return 1
			}
		}
	}

	sender, err := buildSender(opts)
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		return 2
	}
	defer sender.Close()

	ctx, stopSignals := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stopSignals()

	switch subcmd {
	case "check":
		return runCheck(ctx, sender, opts)
	case "push":
		return runPushOnce(ctx, sender, opts, preloadedPNG, preloadedIsCompressed)
	case "daemon":
		return runDaemon(ctx, sender, opts)
	default:
		return 2
	}
}

func parseFlags(subcmd string, args []string) (cliOptions, error) {
	var opts cliOptions
	fs := flag.NewFlagSet("cac-clip "+subcmd, flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	fs.Usage = printUsage

	defaultHotkey := os.Getenv("CAC_CLIP_HOTKEY")
	if strings.TrimSpace(defaultHotkey) == "" {
		defaultHotkey = DefaultHotkey(runtime.GOOS)
	}
	defaultThreshold := strings.TrimSpace(os.Getenv("CAC_CLIP_COMPRESS_THRESHOLD"))
	if defaultThreshold == "" {
		defaultThreshold = DefaultCompressThresholdSpec
	}

	fs.StringVar(&opts.sshTarget, "ssh", os.Getenv("CAC_CLIP_SSH"), "SSH target ([user@]host[:port] or ~/.ssh/config alias)")
	fs.StringVar(&opts.sshUser, "user", "", "SSH username override (default: cherny or ~/.ssh/config)")
	fs.StringVar(&opts.sshUser, "l", "", "SSH username override (shorthand)")
	fs.IntVar(&opts.sshPort, "port", 0, "SSH port override")
	fs.IntVar(&opts.sshPort, "p", 0, "SSH port override (shorthand)")
	fs.StringVar(&opts.sshIdentity, "identity", "", "SSH private key path")
	fs.StringVar(&opts.sshIdentity, "i", "", "SSH private key path (shorthand)")
	fs.StringVar(&opts.sshConfig, "ssh-config", "", "Path to SSH config (default: ~/.ssh/config)")
	fs.StringVar(&opts.knownHosts, "known-hosts", os.Getenv("CAC_CLIP_KNOWN_HOSTS"), "Path to SSH known_hosts file (default: ~/.ssh/known_hosts)")
	fs.StringVar(&opts.hostKeyMode, "host-key-mode", string(HostKeyAcceptNew), "SSH host key policy: accept-new, strict, or ignore")
	fs.BoolVar(&opts.insecureHostKey, "insecure-ignore-host-key", false, "Shorthand for --host-key-mode=ignore")
	fs.BoolVar(&opts.passwordStdin, "password-stdin", false, "Read SSH password from stdin")
	fs.BoolVar(&opts.useSystemSSH, "ssh-cmd", false, "Use local system ssh command instead of persistent Go SSH client")

	fs.StringVar(&opts.dockerContainer, "docker", os.Getenv("CAC_CLIP_DOCKER"), "Target local Docker container name (host mode)")
	fs.StringVar(&opts.dockerUser, "docker-user", "cherny", "Container user for docker exec")
	fs.BoolVar(&opts.cleanDockerEnv, "clean-docker-env", false, "Clear DOCKER_HOST/DOCKER_CONTEXT when invoking docker exec")

	fs.StringVar(&opts.display, "display", "", "Remote X11 DISPLAY override (default: auto-detect :99)")
	fs.StringVar(&opts.hotkey, "hotkey", defaultHotkey, "Global hotkey trigger (e.g. ctrl+opt+v, ctrl+alt+v, cmd+shift+y, or 'none')")
	fs.BoolVar(&opts.noHotkey, "no-hotkey", false, "Disable global hotkey grab and run in Unix socket trigger mode only")
	fs.BoolVar(&opts.allowPasteHotkey, "allow-paste-override", false, "Allow hotkeys like ctrl+v / cmd+v / ctrl+shift+v")
	fs.IntVar(&opts.maxBytes, "max-bytes", MaxImageBytes, "Maximum PNG payload size in bytes")
	fs.StringVar(&opts.compressThresholdSpec, "compress-threshold", defaultThreshold, "Auto-compress PNG images above size threshold (e.g. 1MB, 512KB, or 0 to disable)")
	fs.StringVar(&opts.socketPath, "socket", "", "Optional Unix domain socket path for local triggers (macOS/Linux)")

	if subcmd == "push" {
		fs.StringVar(&opts.filePath, "file", "", "Read image from file instead of local clipboard")
		fs.BoolVar(&opts.useStdin, "stdin", false, "Read image bytes from stdin instead of local clipboard")
		fs.BoolVar(&opts.allowNoImage, "quiet-no-image", false, "Exit 0 when local clipboard does not contain an image")
		fs.BoolVar(&opts.force, "force", false, "Force upload even if remote clipboard already holds the same image")
		fs.BoolVar(&opts.force, "f", false, "Force upload even if remote clipboard already holds the same image (shorthand)")
	}
	if subcmd == "version" {
		fs.BoolVar(&opts.shortVersion, "short", false, "Print version string only")
	}

	if err := fs.Parse(args); err != nil {
		return opts, err
	}
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "host-key-mode" || f.Name == "insecure-ignore-host-key" {
			opts.hostKeyModeExplicit = true
		}
		if f.Name == "compress-threshold" {
			opts.compressThresholdExplicit = true
		}
	})
	ct, err := ParseByteSize(opts.compressThresholdSpec)
	if err != nil {
		return opts, fmt.Errorf("invalid --compress-threshold: %w", err)
	}
	opts.compressThreshold = ct
	if opts.insecureHostKey {
		opts.hostKeyMode = string(HostKeyIgnore)
		opts.hostKeyModeExplicit = true
	}
	switch strings.ToLower(strings.TrimSpace(opts.hotkey)) {
	case "none", "off", "disabled", "false", "0":
		opts.noHotkey = true
	}
	return opts, nil
}

func buildSender(opts cliOptions) (Sender, error) {
	if opts.sshTarget != "" && opts.dockerContainer != "" {
		return nil, errors.New("specify either --ssh or --docker, not both")
	}
	if opts.dockerContainer != "" {
		return NewDockerSender(DockerConfig{
			Container:      opts.dockerContainer,
			User:           opts.dockerUser,
			Display:        opts.display,
			CleanDockerEnv: opts.cleanDockerEnv,
			MaxBytes:       opts.maxBytes,
		})
	}
	if opts.sshTarget != "" {
		return NewSSHSender(SSHConfig{
			Target:              opts.sshTarget,
			User:                opts.sshUser,
			Port:                opts.sshPort,
			IdentityFile:        opts.sshIdentity,
			SSHConfigPath:       opts.sshConfig,
			KnownHostsPath:      opts.knownHosts,
			Display:             opts.display,
			HostKeyMode:         HostKeyMode(opts.hostKeyMode),
			HostKeyModeExplicit: opts.hostKeyModeExplicit,
			PasswordStdin:       opts.passwordStdin,
			UseSystemSSH:        opts.useSystemSSH,
			MaxBytes:            opts.maxBytes,
		})
	}
	return nil, errors.New("target required: pass --ssh <[user@]host[:port]> or --docker <container>")
}

func interactiveConnectContext(parent context.Context, opts cliOptions, fallbackTimeout time.Duration) (context.Context, context.CancelFunc) {
	// When using the built-in Go SSH client on an interactive terminal without a pre-supplied
	// password, avoid cutting off interactive password typing with a short total timeout.
	// PersistentSSHSender enforces per-attempt handshake (15s) and exec (25s) deadlines internally.
	if opts.sshTarget != "" && !opts.useSystemSSH && !opts.passwordStdin &&
		os.Getenv("CAC_CLIP_SSH_PASSWORD") == "" && isTerminalInteractive() {
		return context.WithCancel(parent)
	}
	return context.WithTimeout(parent, fallbackTimeout)
}

func runCheck(ctx context.Context, sender Sender, opts cliOptions) int {
	checkCtx, cancel := interactiveConnectContext(ctx, opts, 15*time.Second)
	defer cancel()
	disp, err := sender.Check(checkCtx)
	if err != nil {
		fmt.Fprintf(os.Stderr, "check failed (%s): %v\n", sender.Name(), err)
		return 1
	}
	fmt.Printf("READY target=%s display=%s\n", sender.Name(), disp)
	return 0
}

func reportPushReadError(err error, allowNoImage bool) int {
	if errors.Is(err, ErrNoImage) {
		fmt.Fprintf(os.Stderr, "skipped: %v\n", err)
		if allowNoImage {
			return 0
		}
		return 3
	}
	fmt.Fprintf(os.Stderr, "error: %v\n", err)
	return 1
}

func runPushOnce(ctx context.Context, sender Sender, opts cliOptions, preloadedPNG []byte, preloadedIsCompressed bool) int {
	pngData := preloadedPNG
	compressThreshold := opts.compressThreshold
	if preloadedIsCompressed {
		compressThreshold = 0
	}
	if len(pngData) == 0 {
		var err error
		pngData, err = readRawPNGForPush(opts)
		if err != nil {
			return reportPushReadError(err, opts.allowNoImage)
		}
	}

	cache := loadDefaultDedupCache()
	pushCtx, cancel := interactiveConnectContext(ctx, opts, 30*time.Second)
	defer cancel()
	outcome, err := syncPNGWithDedup(pushCtx, sender, pngData, false, compressThreshold, opts.maxBytes, opts.force, cache)
	if err != nil {
		fmt.Fprintf(os.Stderr, "push failed: %v\n", err)
		return 1
	}
	if outcome.Deduplicated {
		fmt.Printf("OK target=%s display=%s bytes=%d cached=true\n", sender.Name(), outcome.Result.Display, outcome.Result.Bytes)
	} else {
		fmt.Printf("OK target=%s display=%s bytes=%d\n", sender.Name(), outcome.Result.Display, outcome.Result.Bytes)
	}
	return 0
}

func readRawPNGForPush(opts cliOptions) ([]byte, error) {
	rawLimit := rawInputCapBytes(opts.maxBytes)
	switch {
	case opts.filePath != "":
		raw, rerr := readFileBounded(opts.filePath, rawLimit)
		if rerr != nil {
			return nil, rerr
		}
		return NormalizeToPNGWithLimit(raw, opts.maxBytes)
	case opts.useStdin:
		raw, rerr := readAllBounded(os.Stdin, rawLimit)
		if rerr != nil {
			return nil, rerr
		}
		return NormalizeToPNGWithLimit(raw, opts.maxBytes)
	default:
		return ReadClipboardImagePNG(opts.maxBytes)
	}
}

func readImageForPush(opts cliOptions) ([]byte, error) {
	pngData, err := readRawPNGForPush(opts)
	if err != nil {
		return nil, err
	}
	compressed, _, err := CompressPNGIfNeeded(pngData, opts.compressThreshold, opts.maxBytes)
	if err != nil {
		return nil, err
	}
	return compressed, nil
}

type triggerRequest struct {
	pngData      []byte
	skipCompress bool
	force        bool
	replyCh      chan string
}

func daemonCompressAndPushPNG(
	daemonCtx context.Context,
	sender Sender,
	opts cliOptions,
	rawPNG []byte,
	needNormalize bool,
	start time.Time,
) string {
	return daemonCompressAndPushPNGWithDedup(daemonCtx, sender, opts, rawPNG, needNormalize, false, nil, start)
}

func daemonCompressAndPushPNGWithDedup(
	daemonCtx context.Context,
	sender Sender,
	opts cliOptions,
	rawPNG []byte,
	needNormalize bool,
	force bool,
	cache *dedupCache,
	start time.Time,
) string {
	pushCtx, cancelPush := context.WithTimeout(daemonCtx, 30*time.Second)
	defer cancelPush()
	outcome, err := syncPNGWithDedup(pushCtx, sender, rawPNG, needNormalize, opts.compressThreshold, opts.maxBytes, force, cache)
	if err != nil {
		logLine("push failed: %v", err)
		return fmt.Sprintf("ERR %v", err)
	}
	dur := time.Since(start).Round(time.Millisecond)
	if outcome.Deduplicated {
		logLine("unchanged PNG (%s already in %s, skipped in %s)", formatBytes(outcome.Result.Bytes), outcome.Result.Display, dur)
		return fmt.Sprintf("OK target=%s display=%s bytes=%d cached=true", sender.Name(), outcome.Result.Display, outcome.Result.Bytes)
	}
	if outcome.Compressed {
		logLine("compressed PNG (%s -> %s, threshold %s)", formatBytes(outcome.OrigBytes), formatBytes(outcome.Result.Bytes), formatBytes(opts.compressThreshold))
	}
	logLine("synced PNG (%s -> %s in %s)", formatBytes(outcome.Result.Bytes), outcome.Result.Display, dur)
	return fmt.Sprintf("OK target=%s display=%s bytes=%d", sender.Name(), outcome.Result.Display, outcome.Result.Bytes)
}

func runDaemon(ctx context.Context, sender Sender, opts cliOptions) int {
	var spec HotkeySpec
	if opts.noHotkey {
		if strings.TrimSpace(opts.socketPath) == "" || runtime.GOOS == "windows" {
			fmt.Fprintln(os.Stderr, "error: --no-hotkey requires --socket <path> on macOS/Linux")
			return 2
		}
	} else {
		var err error
		spec, err = ParseHotkeyWithOptions(opts.hotkey, opts.allowPasteHotkey)
		if err != nil {
			fmt.Fprintf(os.Stderr, "error: %v\n", err)
			return 2
		}
	}

	checkCtx, cancel := interactiveConnectContext(ctx, opts, 20*time.Second)
	disp, err := sender.Check(checkCtx)
	cancel()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: failed to connect to %s: %v\n", sender.Name(), err)
		return 1
	}

	daemonCtx, cancelDaemon := context.WithCancel(ctx)
	defer cancelDaemon()

	var (
		pushMu       sync.Mutex
		lastTrigger  time.Time
		triggerCh    = make(chan triggerRequest, 1)
		workerDoneCh = make(chan struct{})
		readyMu      sync.Mutex
		stopSock     func()
		sockErr      error
	)

	dedup := loadDefaultDedupCache()

	pushDataNow := func(pngData []byte, skipCompress bool, force bool) string {
		pushOpts := opts
		if skipCompress {
			pushOpts.compressThreshold = 0
		}
		return daemonCompressAndPushPNGWithDedup(daemonCtx, sender, pushOpts, pngData, true, force, dedup, time.Now())
	}

	syncClipboardNow := func(force bool) string {
		start := time.Now()
		pngData, err := ReadClipboardImagePNG(opts.maxBytes)
		if err != nil {
			if errors.Is(err, ErrNoImage) {
				msg := "skipped: clipboard has no image"
				logLine("%s", msg)
				return "SKIP no-image"
			}
			logLine("read clipboard error: %v", err)
			return fmt.Sprintf("ERR %v", err)
		}
		return daemonCompressAndPushPNGWithDedup(daemonCtx, sender, opts, pngData, false, force, dedup, start)
	}

	go func() {
		defer close(workerDoneCh)
		for {
			select {
			case <-daemonCtx.Done():
				return
			case req := <-triggerCh:
				var res string
				if len(req.pngData) > 0 {
					res = pushDataNow(req.pngData, req.skipCompress, req.force)
				} else {
					res = syncClipboardNow(req.force)
				}
				if req.replyCh != nil {
					req.replyCh <- res
				}
			}
		}
	}()

	onHotkey := func() {
		pushMu.Lock()
		now := time.Now()
		if now.Sub(lastTrigger) < 250*time.Millisecond {
			pushMu.Unlock()
			return
		}
		lastTrigger = now
		pushMu.Unlock()

		select {
		case triggerCh <- triggerRequest{}:
		default:
		}
	}

	enqueueSocketReq := func(pngData []byte, skipCompress bool, force bool) string {
		replyCh := make(chan string, 1)
		select {
		case triggerCh <- triggerRequest{pngData: pngData, skipCompress: skipCompress, force: force, replyCh: replyCh}:
		default:
			return "ERR sync already in progress"
		}
		select {
		case reply := <-replyCh:
			return reply
		case <-daemonCtx.Done():
			return "ERR daemon stopping"
		}
	}

	onSocketTrigger := func(force bool) string {
		return enqueueSocketReq(nil, false, force)
	}
	onSocketPushPNG := func(pngData []byte, skipCompress bool, force bool) string {
		return enqueueSocketReq(pngData, skipCompress, force)
	}

	initSocketAndLog := func(modeDesc string) {
		stop, serr := startTriggerSocket(daemonCtx, opts.socketPath, opts.maxBytes, onSocketTrigger, onSocketPushPNG)
		if serr != nil {
			readyMu.Lock()
			sockErr = serr
			readyMu.Unlock()
			cancelDaemon()
			return
		}
		readyMu.Lock()
		stopSock = stop
		readyMu.Unlock()
		logLine("%s", modeDesc)
	}
	defer func() {
		readyMu.Lock()
		fn := stopSock
		readyMu.Unlock()
		if fn != nil {
			fn()
		}
	}()

	var hkErr error
	if opts.noHotkey {
		initSocketAndLog(fmt.Sprintf("connected target=%s display=%s hotkey=disabled (socket-only mode)", sender.Name(), disp))
		<-daemonCtx.Done()
	} else {
		hkErr = ListenHotkey(daemonCtx, spec, func() {
			initSocketAndLog(fmt.Sprintf("connected target=%s display=%s hotkey=%s (image-only mode)", sender.Name(), disp, spec.FormatForOS(runtime.GOOS)))
		}, onHotkey)
		if errors.Is(hkErr, errWaylandNoX11) {
			if opts.socketPath != "" {
				initSocketAndLog(fmt.Sprintf("connected target=%s display=%s hotkey=disabled (Wayland socket mode)", sender.Name(), disp))
				logLine("Wayland session detected without X11 DISPLAY: bind your desktop shortcut to `cac clip push` (socket %s)", opts.socketPath)
				<-daemonCtx.Done()
				hkErr = nil
			} else {
				pushHint := fmt.Sprintf("cac-clip push --ssh %s", opts.sshTarget)
				if opts.dockerContainer != "" {
					pushHint = fmt.Sprintf("cac-clip push --docker %s", opts.dockerContainer)
				}
				hkErr = fmt.Errorf("Wayland session detected without X11 DISPLAY: global hotkey is unavailable; pass --socket <path> --no-hotkey for socket mode, or bind your desktop shortcut to `%s`", pushHint)
			}
		} else if errors.Is(hkErr, errHeadlessNoX11) {
			if opts.socketPath != "" {
				initSocketAndLog(fmt.Sprintf("connected target=%s display=%s hotkey=disabled (headless socket mode)", sender.Name(), disp))
				logLine("No local X11 DISPLAY detected: global hotkey disabled; trigger sync via `cac clip push`")
				<-daemonCtx.Done()
				hkErr = nil
			} else {
				hkErr = errors.New("DISPLAY is not set (X11 is required for global hotkey listening on Linux; pass --socket <path> --no-hotkey for command-triggered mode)")
			}
		}
	}
	cancelDaemon()
	<-workerDoneCh

	readyMu.Lock()
	sErr := sockErr
	readyMu.Unlock()
	if sErr != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", sErr)
		return 1
	}
	if hkErr != nil && ctx.Err() == nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", hkErr)
		return 1
	}
	return 0
}

var (
	errWaylandNoX11  = errors.New("Wayland session without X11 DISPLAY")
	errHeadlessNoX11 = errors.New("Linux session without X11 DISPLAY")
)

func logLine(format string, args ...any) {
	ts := time.Now().Format("15:04:05")
	fmt.Fprintf(os.Stderr, "[%s] %s\n", ts, fmt.Sprintf(format, args...))
}

func formatBytes(n int) string {
	switch {
	case n >= 1024*1024:
		return fmt.Sprintf("%.1f MB", float64(n)/(1024*1024))
	case n >= 1024:
		return fmt.Sprintf("%.1f KB", float64(n)/1024)
	default:
		return fmt.Sprintf("%d B", n)
	}
}

func printUsage() {
	fmt.Printf(`cac-clip %s — Hotkey-triggered image clipboard sync to Linux X11/Xvfb over SSH or Docker

Usage:
  cac-clip [daemon] --ssh <[user@]host[:port]> [options]
  cac-clip [daemon] --docker <container> [options]
  cac-clip push     (--ssh <target> | --docker <container> | --socket <path>) [--file <img.png>]
  cac-clip check    (--ssh <target> | --docker <container>)
  cac-clip validate --compress-threshold <size>
  cac-clip version  [--short]

Examples:
  # Remote client (Windows / Linux / macOS) connecting over SSH:
  cac-clip --ssh cherny@192.168.31.100:2222
  cac-clip --ssh cherny@192.168.31.100:2222 --hotkey ctrl+alt+shift+v

  # Push a clipboard image once (useful for Linux Wayland custom shortcuts):
  cac-clip push --ssh cherny@192.168.31.100:2222

  # Local host Docker workstation container:
  cac-clip --docker boris-main --docker-user cherny

Options:
  --ssh <target>             SSH destination ([user@]host[:port], ssh://..., or ~/.ssh/config alias)
  --user, -l <user>          SSH user override (built-in default: ~/.ssh/config or cherny; --ssh-cmd: OpenSSH default)
  --port, -p <port>          SSH port override
  --identity, -i <path>      SSH private key path
  --ssh-config <path>        Path to SSH config file
  --known-hosts <path>       Path to SSH known_hosts file (default: ~/.ssh/known_hosts)
  --host-key-mode <mode>     accept-new (default), strict, or ignore
  --insecure-ignore-host-key Shorthand for --host-key-mode=ignore
  --ssh-cmd                  Use local system ssh binary (-T, preserving raw Host alias & config)
  --docker <container>       Local Docker container target (uses docker exec -i)
  --docker-user <user>       Container user for docker exec (default: cherny)
  --hotkey <combo>           Global hotkey (default: ctrl+opt+v on macOS, ctrl+alt+v on Win/Linux, or 'none')
  --no-hotkey                Disable global hotkey grab and run in Unix socket trigger mode only
  --display <display>        Remote X11 display override (default: auto-detect :99)
  --socket <path>            Local Unix socket path for triggering running daemon (macOS/Linux)
  --compress-threshold <s>   Auto-compress PNGs above threshold (default: 1MB; 0 to disable)
  --max-bytes <n>            Max PNG size in bytes (default: 26214400)
  --force, -f                (push) Force re-upload even if remote clipboard already has the same image
`, Version)
}
