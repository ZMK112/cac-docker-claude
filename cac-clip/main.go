package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Version is set at build time via -ldflags "-X main.Version=...".
var Version = "dev"

type stringSliceFlag []string

func (s *stringSliceFlag) String() string {
	return strings.Join(*s, ",")
}

func (s *stringSliceFlag) Set(v string) error {
	*s = append(*s, v)
	return nil
}

type cliOptions struct {
	sshTarget                 string
	sshUser                   string
	sshPort                   int
	sshIdentity               string
	sshConfig                 string
	knownHosts                string
	hostKeyMode               string
	hostKeyModeExplicit       bool
	insecureHostKey           bool
	passwordStdin             bool
	useSystemSSH              bool
	dockerContainer           string
	dockerUser                string
	cleanDockerEnv            bool
	display                   string
	hotkey                    string
	noHotkey                  bool
	allowPasteHotkey          bool
	maxBytes                  int
	maxFileBytesSpec          string
	maxFileBytes              int64
	maxFileBytesExplicit      bool
	remoteDir                 string
	remoteDirExplicit         bool
	compressThresholdSpec     string
	compressThreshold         int
	compressThresholdExplicit bool
	socketPath                string
	filePath                  string
	filePaths                 []string
	useStdin                  bool
	shortVersion              bool
	allowNoImage              bool
	allowNetworkFiles         bool
	force                     bool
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

	setAllowNetworkFilePaths(opts.allowNetworkFiles)

	if subcmd == "validate" {
		switch {
		case opts.compressThresholdExplicit:
			fmt.Println(opts.compressThreshold)
		case opts.remoteDirExplicit:
			fmt.Println(opts.remoteDir)
		case opts.maxFileBytesExplicit:
			fmt.Println(opts.maxFileBytes)
		}
		return 0
	}

	var (
		preloaded             *ClipboardPayload
		preloadedIsCompressed bool
	)
	if subcmd == "push" && opts.socketPath != "" {
		// Fast path for --socket --file without an explicit client-side --compress-threshold:
		// forward absolute paths straight to the running daemon so large files are read/hashed
		// once in the daemon instead of twice (CLI + daemon).
		// IMPORTANT: Do NOT call filepath.Abs / filepath.Clean here because lexical cleaning
		// collapses `symlink/..` differently from OS traversal. Preserve original components.
		if len(opts.filePaths) > 0 && !opts.useStdin && !opts.compressThresholdExplicit {
			cwd, cwdErr := os.Getwd()
			absPaths := make([]string, 0, len(opts.filePaths))
			for _, raw := range opts.filePaths {
				p := strings.Trim(raw, "\r\n")
				if strings.TrimSpace(p) == "" {
					continue
				}
				abs := p
				if !filepath.IsAbs(p) && cwdErr == nil && cwd != "" {
					if strings.HasSuffix(cwd, string(os.PathSeparator)) {
						abs = cwd + p
					} else {
						abs = cwd + string(os.PathSeparator) + p
					}
				}
				absPaths = append(absPaths, abs)
			}
			if len(absPaths) > 0 {
				ipcReq := ipcPushFilesRequest{
					Paths: absPaths,
					Force: opts.force,
				}
				if opts.remoteDirExplicit {
					ipcReq.RemoteDir = opts.remoteDir
				}
				if opts.maxFileBytesExplicit {
					ipcReq.MaxFileBytes = opts.maxFileBytes
				}
				reply, used, sockErr := tryPushFilesViaSocket(opts.socketPath, ipcReq)
				if used {
					if sockErr != nil {
						fmt.Fprintf(os.Stderr, "error: %v\n", sockErr)
						return 1
					}
					if strings.HasPrefix(reply, "SKIP ") {
						return reportSocketSkipReply(reply, opts.allowNoImage)
					}
					fmt.Println(reply)
					return 0
				}
				if opts.sshTarget == "" && opts.dockerContainer == "" {
					fmt.Fprintf(os.Stderr, "error: trigger socket %s is not active\n", opts.socketPath)
					return 1
				}
			}
		} else if len(opts.filePaths) > 0 || opts.useStdin || opts.compressThresholdExplicit {
			payload, readErr := readPayloadForPush(opts)
			if len(payload.SkippedDirs) > 0 && readErr == nil {
				fmt.Fprintf(os.Stderr, "warning: %s\n", formatSkippedDirsHint(payload.SkippedDirs))
			}
			if readErr != nil {
				return reportPushReadError(readErr, payload.SkippedDirs, opts.allowNoImage)
			}

			switch payload.Kind {
			case ClipboardKindImage:
				var (
					reply   string
					used    bool
					sockErr error
				)
				if opts.compressThresholdExplicit {
					compressed, _, cerr := CompressPNGIfNeeded(payload.PNGData, opts.compressThreshold, opts.maxBytes)
					if cerr != nil {
						fmt.Fprintf(os.Stderr, "error: %v\n", cerr)
						return 1
					}
					reply, used, sockErr = tryPushPNGExactViaSocket(opts.socketPath, compressed, opts.force)
					if !used {
						payload.PNGData = compressed
						preloadedIsCompressed = true
					}
				} else {
					reply, used, sockErr = tryPushPNGWithForceViaSocket(opts.socketPath, payload.PNGData, opts.force)
				}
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
				preloaded = &payload
			case ClipboardKindFiles:
				absPaths := make([]string, 0, len(payload.Files))
				for _, f := range payload.Files {
					abs, aerr := filepath.Abs(f.LocalPath)
					if aerr != nil {
						abs = f.LocalPath
					}
					absPaths = append(absPaths, abs)
				}
				ipcReq := ipcPushFilesRequest{
					Paths: absPaths,
					Force: opts.force,
				}
				if opts.remoteDirExplicit {
					ipcReq.RemoteDir = opts.remoteDir
				}
				if opts.maxFileBytesExplicit {
					ipcReq.MaxFileBytes = opts.maxFileBytes
				}
				reply, used, sockErr := tryPushFilesViaSocket(opts.socketPath, ipcReq)
				if used {
					if sockErr != nil {
						fmt.Fprintf(os.Stderr, "error: %v\n", sockErr)
						return 1
					}
					if strings.HasPrefix(reply, "SKIP ") {
						return reportSocketSkipReply(reply, opts.allowNoImage)
					}
					fmt.Println(reply)
					return 0
				}
				if opts.sshTarget == "" && opts.dockerContainer == "" {
					fmt.Fprintf(os.Stderr, "error: trigger socket %s is not active\n", opts.socketPath)
					return 1
				}
				preloaded = &payload
			default:
				return reportPushReadError(ErrNoImage, payload.SkippedDirs, opts.allowNoImage)
			}
		} else {
			var (
				reply   string
				used    bool
				sockErr error
			)
			if opts.remoteDirExplicit || opts.maxFileBytesExplicit {
				ipcReq := ipcPushFilesRequest{
					FromClipboard: true,
					Force:         opts.force,
				}
				if opts.remoteDirExplicit {
					ipcReq.RemoteDir = opts.remoteDir
				}
				if opts.maxFileBytesExplicit {
					ipcReq.MaxFileBytes = opts.maxFileBytes
				}
				reply, used, sockErr = tryPushFilesViaSocket(opts.socketPath, ipcReq)
			} else {
				reply, used, sockErr = tryTriggerViaSocket(opts.socketPath, opts.force)
			}
			if used {
				if sockErr != nil {
					fmt.Fprintf(os.Stderr, "error: %v\n", sockErr)
					return 1
				}
				if strings.HasPrefix(reply, "SKIP ") {
					return reportSocketSkipReply(reply, opts.allowNoImage)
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
		return runPushOnce(ctx, sender, opts, preloaded, preloadedIsCompressed)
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
	defaultRemoteDir := strings.TrimSpace(os.Getenv("CAC_CLIP_REMOTE_DIR"))
	if defaultRemoteDir == "" {
		defaultRemoteDir = DefaultRemoteFileDir
	}
	defaultMaxFileSpec := strings.TrimSpace(os.Getenv("CAC_CLIP_MAX_FILE_BYTES"))
	if defaultMaxFileSpec == "" {
		defaultMaxFileSpec = DefaultMaxFileBytesSpec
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
	fs.StringVar(&opts.maxFileBytesSpec, "max-file-bytes", defaultMaxFileSpec, "Maximum per-file size for file clipboard sync (e.g. 50MB, 10MB, up to 128MiB)")
	fs.StringVar(&opts.remoteDir, "remote-dir", defaultRemoteDir, "Remote directory for synced clipboard files (default: /tmp/cac-clip/files)")
	fs.StringVar(&opts.compressThresholdSpec, "compress-threshold", defaultThreshold, "Auto-compress PNG images above size threshold (e.g. 1MB, 512KB, or 0 to disable)")
	defaultAllowNetFiles := strings.EqualFold(strings.TrimSpace(os.Getenv("CAC_CLIP_ALLOW_NETWORK_FILES")), "1") ||
		strings.EqualFold(strings.TrimSpace(os.Getenv("CAC_CLIP_ALLOW_NETWORK_FILES")), "true")
	fs.BoolVar(&opts.allowNetworkFiles, "allow-network-files", defaultAllowNetFiles, "Allow syncing Windows UNC network share file paths (blocked by default)")
	fs.StringVar(&opts.socketPath, "socket", "", "Optional Unix domain socket path for local triggers (macOS/Linux)")

	var fileFlags stringSliceFlag
	if subcmd == "push" {
		fs.Var(&fileFlags, "file", "Push a local file instead of reading local clipboard (repeatable for multiple files)")
		fs.BoolVar(&opts.useStdin, "stdin", false, "Read image bytes from stdin instead of local clipboard")
		fs.BoolVar(&opts.allowNoImage, "quiet-no-image", false, "Exit 0 when local clipboard has no image or files (or only directories)")
		fs.BoolVar(&opts.force, "force", false, "Force upload even if remote target already holds the same image or files")
		fs.BoolVar(&opts.force, "f", false, "Force upload even if remote target already holds the same image or files (shorthand)")
	}
	if subcmd == "version" {
		fs.BoolVar(&opts.shortVersion, "short", false, "Print version string only")
	}

	if err := fs.Parse(args); err != nil {
		return opts, err
	}
	if subcmd == "version" {
		return opts, nil
	}
	fs.Visit(func(f *flag.Flag) {
		switch f.Name {
		case "host-key-mode", "insecure-ignore-host-key":
			opts.hostKeyModeExplicit = true
		case "compress-threshold":
			opts.compressThresholdExplicit = true
		case "remote-dir":
			opts.remoteDirExplicit = true
		case "max-file-bytes":
			opts.maxFileBytesExplicit = true
		}
	})

	opts.filePaths = []string(fileFlags)
	if len(opts.filePaths) == 1 {
		opts.filePath = opts.filePaths[0]
	}
	if len(opts.filePaths) > 0 && opts.useStdin {
		return opts, errors.New("specify either --file or --stdin, not both")
	}

	ct, err := ParseByteSize(opts.compressThresholdSpec)
	if err != nil {
		return opts, fmt.Errorf("invalid --compress-threshold: %w", err)
	}
	opts.compressThreshold = ct

	cleanRemoteDir, err := validateRemoteDir(opts.remoteDir)
	if err != nil {
		return opts, fmt.Errorf("invalid --remote-dir: %w", err)
	}
	opts.remoteDir = cleanRemoteDir

	mfb, err := parseMaxFileBytesSpec(opts.maxFileBytesSpec)
	if err != nil {
		return opts, fmt.Errorf("invalid --max-file-bytes: %w", err)
	}
	opts.maxFileBytes = mfb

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
			MaxFileBytes:   opts.maxFileBytes,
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
			MaxFileBytes:        opts.maxFileBytes,
		})
	}
	return nil, errors.New("target required: pass --ssh <[user@]host[:port]> or --docker <container>")
}

func interactiveConnectContext(parent context.Context, opts cliOptions, fallbackTimeout time.Duration) (context.Context, context.CancelFunc) {
	// When using the built-in Go SSH client on an interactive terminal without a pre-supplied
	// password, avoid cutting off interactive password typing with a short total timeout.
	// PersistentSSHSender enforces per-attempt handshake (15s) and exec deadlines internally.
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

func reportPushReadError(err error, skippedDirs []string, allowNoImage bool) int {
	if errors.Is(err, ErrOnlyDirectories) {
		hint := formatSkippedDirsHint(skippedDirs)
		if hint != "" {
			fmt.Fprintf(os.Stderr, "skipped: %v (%s)\n", err, hint)
		} else {
			fmt.Fprintf(os.Stderr, "skipped: %v\n", err)
		}
		if allowNoImage {
			return 0
		}
		return 3
	}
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

func reportSocketSkipReply(reply string, allowNoImage bool) int {
	detail := strings.TrimSpace(strings.TrimPrefix(reply, "SKIP "))
	if detail == "" {
		detail = "clipboard does not contain an image or files"
	}
	fmt.Fprintf(os.Stderr, "skipped: %s\n", detail)
	if allowNoImage {
		return 0
	}
	return 3
}

func formatFileSyncOKLine(target string, outcome fileSyncOutcome, skippedDirs []string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "OK target=%s display=%s type=files count=%d bytes=%d",
		target, outcome.Display, len(outcome.RemotePaths), outcome.TotalBytes)
	switch {
	case outcome.Deduplicated:
		b.WriteString(" cached=true")
	case outcome.ReusedFiles > 0:
		fmt.Fprintf(&b, " uploaded=%d reused=%d", outcome.UploadedFiles, outcome.ReusedFiles)
	}
	if len(skippedDirs) > 0 {
		fmt.Fprintf(&b, " skipped_dirs=%d", len(skippedDirs))
	}
	return b.String()
}

func runPushOnce(ctx context.Context, sender Sender, opts cliOptions, preloaded *ClipboardPayload, preloadedIsCompressed bool) int {
	var payload ClipboardPayload
	compressThreshold := opts.compressThreshold
	if preloaded != nil {
		payload = *preloaded
		if preloadedIsCompressed {
			compressThreshold = 0
		}
	} else {
		var err error
		payload, err = readPayloadForPush(opts)
		if len(payload.SkippedDirs) > 0 && err == nil {
			fmt.Fprintf(os.Stderr, "warning: %s\n", formatSkippedDirsHint(payload.SkippedDirs))
		}
		if err != nil {
			return reportPushReadError(err, payload.SkippedDirs, opts.allowNoImage)
		}
	}

	cache := loadDefaultDedupCache()

	switch payload.Kind {
	case ClipboardKindImage:
		pushCtx, cancel := interactiveConnectContext(ctx, opts, 30*time.Second)
		defer cancel()
		outcome, err := syncPNGWithDedup(pushCtx, sender, payload.PNGData, false, compressThreshold, opts.maxBytes, opts.force, cache)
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

	case ClipboardKindFiles:
		var totalBytes int64
		for _, f := range payload.Files {
			totalBytes += f.Size
		}
		pushCtx, cancel := interactiveConnectContext(ctx, opts, fileTransferTimeout(totalBytes))
		defer cancel()
		outcome, err := syncFilesWithDedup(pushCtx, sender, opts.remoteDir, payload.Files, opts.maxFileBytes, opts.force, cache)
		if err != nil {
			fmt.Fprintf(os.Stderr, "push failed: %v\n", err)
			return 1
		}
		fmt.Println(formatFileSyncOKLine(sender.Name(), outcome, payload.SkippedDirs))
		return 0

	default:
		return reportPushReadError(ErrNoImage, payload.SkippedDirs, opts.allowNoImage)
	}
}

func preCompressImageCap(opts cliOptions) int {
	if opts.compressThreshold > 0 {
		return int(rawInputCapBytes(opts.maxBytes))
	}
	return opts.maxBytes
}

func readPayloadForPush(opts cliOptions) (ClipboardPayload, error) {
	rawLimit := rawInputCapBytes(opts.maxBytes)
	imgCap := preCompressImageCap(opts)
	switch {
	case opts.useStdin:
		raw, rerr := readAllBounded(os.Stdin, rawLimit)
		if rerr != nil {
			return ClipboardPayload{}, rerr
		}
		pngBytes, err := NormalizeToPNGWithLimit(raw, imgCap)
		if err != nil {
			return ClipboardPayload{}, err
		}
		return ClipboardPayload{Kind: ClipboardKindImage, PNGData: pngBytes}, nil
	case len(opts.filePaths) > 0:
		return preparePayloadFromPaths(opts.filePaths, imgCap, opts.maxFileBytes)
	case opts.filePath != "":
		return preparePayloadFromPaths([]string{opts.filePath}, imgCap, opts.maxFileBytes)
	default:
		return ReadClipboardPayload(imgCap, opts.maxFileBytes)
	}
}

var (
	daemonFilePrepareTimeout = 15 * time.Second
	// Bound concurrent uncancellable OS/filesystem preparation goroutines so repeated
	// timeouts on hung mounts cannot leak unbounded background workers.
	daemonPrepSem = make(chan struct{}, 2)
)

func preparePayloadBounded(ctx context.Context, timeout time.Duration, fn func() (ClipboardPayload, error)) (ClipboardPayload, error) {
	if timeout <= 0 {
		timeout = 15 * time.Second
	}
	prepCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	select {
	case daemonPrepSem <- struct{}{}:
	case <-prepCtx.Done():
		if errors.Is(prepCtx.Err(), context.DeadlineExceeded) {
			return ClipboardPayload{}, fmt.Errorf("clipboard file preparation busy/timed out after %s", timeout)
		}
		return ClipboardPayload{}, prepCtx.Err()
	}

	type result struct {
		payload ClipboardPayload
		err     error
	}
	ch := make(chan result, 1)
	go func() {
		defer func() { <-daemonPrepSem }()
		p, err := fn()
		ch <- result{payload: p, err: err}
	}()
	select {
	case res := <-ch:
		return res.payload, res.err
	case <-prepCtx.Done():
		if errors.Is(prepCtx.Err(), context.DeadlineExceeded) {
			return ClipboardPayload{}, fmt.Errorf("clipboard file preparation timed out after %s", timeout)
		}
		return ClipboardPayload{}, prepCtx.Err()
	}
}

func readRawPNGForPush(opts cliOptions) ([]byte, error) {
	rawLimit := rawInputCapBytes(opts.maxBytes)
	imgCap := preCompressImageCap(opts)
	switch {
	case opts.filePath != "":
		if err := validateLocalFilePathForOS(opts.filePath, opts.allowNetworkFiles); err != nil {
			return nil, err
		}
		raw, rerr := readFileBounded(opts.filePath, rawLimit)
		if rerr != nil {
			return nil, rerr
		}
		return NormalizeToPNGWithLimit(raw, imgCap)
	case len(opts.filePaths) == 1:
		if err := validateLocalFilePathForOS(opts.filePaths[0], opts.allowNetworkFiles); err != nil {
			return nil, err
		}
		raw, rerr := readFileBounded(opts.filePaths[0], rawLimit)
		if rerr != nil {
			return nil, rerr
		}
		return NormalizeToPNGWithLimit(raw, imgCap)
	case opts.useStdin:
		raw, rerr := readAllBounded(os.Stdin, rawLimit)
		if rerr != nil {
			return nil, rerr
		}
		return NormalizeToPNGWithLimit(raw, imgCap)
	default:
		return ReadClipboardImagePNG(imgCap)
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
	fileReq      *ipcPushFilesRequest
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

func daemonPushFilesWithDedup(
	daemonCtx context.Context,
	sender Sender,
	opts cliOptions,
	remoteDirOverride string,
	files []PreparedFile,
	skippedDirs []string,
	force bool,
	cache *dedupCache,
	start time.Time,
) string {
	remoteDir := opts.remoteDir
	if strings.TrimSpace(remoteDirOverride) != "" {
		remoteDir = remoteDirOverride
	}
	var totalBytes int64
	for _, f := range files {
		totalBytes += f.Size
	}
	pushCtx, cancelPush := context.WithTimeout(daemonCtx, fileTransferTimeout(totalBytes))
	defer cancelPush()

	outcome, err := syncFilesWithDedup(pushCtx, sender, remoteDir, files, opts.maxFileBytes, force, cache)
	if err != nil {
		logLine("file push failed: %v", err)
		return fmt.Sprintf("ERR %v", err)
	}
	dur := time.Since(start).Round(time.Millisecond)
	switch {
	case outcome.Deduplicated:
		logLine("unchanged %d file(s) (%s already in %s, skipped in %s)",
			len(outcome.RemotePaths), formatBytes64(outcome.TotalBytes), outcome.Display, dur)
	case outcome.UploadedFiles == 0 && outcome.ReusedFiles > 0:
		logLine("reused %d file(s) (%s -> %s in %s, 0 uploaded)",
			len(outcome.RemotePaths), formatBytes64(outcome.TotalBytes), outcome.Display, dur)
	case outcome.ReusedFiles > 0:
		logLine("synced %d file(s) (%d uploaded %s, %d reused -> %s in %s)",
			len(outcome.RemotePaths), outcome.UploadedFiles, formatBytes64(outcome.UploadedBytes), outcome.ReusedFiles, outcome.Display, dur)
	default:
		logLine("synced %d file(s) (%s -> %s in %s)",
			len(outcome.RemotePaths), formatBytes64(outcome.TotalBytes), outcome.Display, dur)
	}
	return formatFileSyncOKLine(sender.Name(), outcome, skippedDirs)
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

	handlePayloadNow := func(payload ClipboardPayload, err error, remoteDirOverride string, maxFileBytesOverride int64, force bool, start time.Time) string {
		if len(payload.SkippedDirs) > 0 {
			logLine("warning: %s", formatSkippedDirsHint(payload.SkippedDirs))
		}
		if err != nil {
			if errors.Is(err, ErrOnlyDirectories) {
				hint := formatSkippedDirsHint(payload.SkippedDirs)
				logLine("skipped: %v", err)
				if hint != "" {
					return fmt.Sprintf("SKIP dirs-only (%s)", hint)
				}
				return "SKIP dirs-only"
			}
			if errors.Is(err, ErrNoImage) {
				logLine("skipped: clipboard has no image or files")
				return "SKIP no-image"
			}
			logLine("read clipboard error: %v", err)
			return fmt.Sprintf("ERR %v", err)
		}
		effOpts := opts
		if maxFileBytesOverride > 0 {
			effOpts.maxFileBytes = maxFileBytesOverride
		}
		switch payload.Kind {
		case ClipboardKindImage:
			return daemonCompressAndPushPNGWithDedup(daemonCtx, sender, effOpts, payload.PNGData, false, force, dedup, start)
		case ClipboardKindFiles:
			return daemonPushFilesWithDedup(daemonCtx, sender, effOpts, remoteDirOverride, payload.Files, payload.SkippedDirs, force, dedup, start)
		default:
			logLine("skipped: clipboard has no image or files")
			return "SKIP no-image"
		}
	}

	syncClipboardNow := func(remoteDirOverride string, maxFileBytesOverride int64, force bool) string {
		start := time.Now()
		effMaxFile := opts.maxFileBytes
		if maxFileBytesOverride > 0 {
			effMaxFile = maxFileBytesOverride
		}
		payload, err := preparePayloadBounded(daemonCtx, daemonFilePrepareTimeout, func() (ClipboardPayload, error) {
			return ReadClipboardPayload(preCompressImageCap(opts), effMaxFile)
		})
		return handlePayloadNow(payload, err, remoteDirOverride, effMaxFile, force, start)
	}

	pushFilesNow := func(req ipcPushFilesRequest) string {
		effMaxFile := opts.maxFileBytes
		if req.MaxFileBytes > 0 {
			effMaxFile = req.MaxFileBytes
		}
		if req.FromClipboard {
			return syncClipboardNow(req.RemoteDir, effMaxFile, req.Force)
		}
		start := time.Now()
		payload, err := preparePayloadBounded(daemonCtx, daemonFilePrepareTimeout, func() (ClipboardPayload, error) {
			return preparePayloadFromPaths(req.Paths, preCompressImageCap(opts), effMaxFile)
		})
		return handlePayloadNow(payload, err, req.RemoteDir, effMaxFile, req.Force, start)
	}

	go func() {
		defer close(workerDoneCh)
		// Reclaim large transient image/compression heap pages only after 30s of genuine
		// idleness following a large transfer so bursts & small cached requests never STW-GC
		// or flush warm sync.Pool buffers.
		const idleReclaimDelay = 30 * time.Second
		var (
			idleTimer *time.Timer
			idleC     <-chan time.Time
		)
		stopIdleTimer := func() {
			if idleTimer != nil {
				if !idleTimer.Stop() {
					select {
					case <-idleTimer.C:
					default:
					}
				}
				idleC = nil
			}
		}
		defer stopIdleTimer()

		for {
			select {
			case <-daemonCtx.Done():
				return
			case <-idleC:
				idleC = nil
				if len(triggerCh) == 0 {
					debug.FreeOSMemory()
				}
			case req := <-triggerCh:
				stopIdleTimer()
				var res string
				switch {
				case len(req.pngData) > 0:
					res = pushDataNow(req.pngData, req.skipCompress, req.force)
				case req.fileReq != nil:
					res = pushFilesNow(*req.fileReq)
				default:
					res = syncClipboardNow("", 0, req.force)
				}
				if req.replyCh != nil {
					req.replyCh <- res
				}
				// Arm deferred reclamation only after non-cached image/large-payload transfers.
				largeOp := len(req.pngData) >= 4*1024*1024 ||
					(req.fileReq == nil && len(req.pngData) == 0 && strings.HasPrefix(res, "OK ") && !strings.Contains(res, "cached=true"))
				if largeOp && len(triggerCh) == 0 {
					if idleTimer == nil {
						idleTimer = time.NewTimer(idleReclaimDelay)
					} else {
						idleTimer.Reset(idleReclaimDelay)
					}
					idleC = idleTimer.C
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

	enqueueSocketReq := func(req triggerRequest) string {
		replyCh := make(chan string, 1)
		req.replyCh = replyCh
		select {
		case triggerCh <- req:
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
		return enqueueSocketReq(triggerRequest{force: force})
	}
	onSocketPushPNG := func(pngData []byte, skipCompress bool, force bool) string {
		return enqueueSocketReq(triggerRequest{pngData: pngData, skipCompress: skipCompress, force: force})
	}
	onSocketPushFiles := func(fileReq ipcPushFilesRequest) string {
		cp := fileReq
		return enqueueSocketReq(triggerRequest{fileReq: &cp, force: fileReq.Force})
	}

	initSocketAndLog := func(modeDesc string) {
		stop, serr := startTriggerSocketWithFiles(daemonCtx, opts.socketPath, opts.maxBytes, onSocketTrigger, onSocketPushPNG, onSocketPushFiles)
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
		initSocketAndLog(fmt.Sprintf("connected target=%s display=%s hotkey=disabled (socket-only mode, remote_dir=%s)", sender.Name(), disp, opts.remoteDir))
		<-daemonCtx.Done()
	} else {
		hkErr = ListenHotkey(daemonCtx, spec, func() {
			initSocketAndLog(fmt.Sprintf("connected target=%s display=%s hotkey=%s (image+file mode, remote_dir=%s)", sender.Name(), disp, spec.FormatForOS(runtime.GOOS), opts.remoteDir))
		}, onHotkey)
		if errors.Is(hkErr, errWaylandNoX11) {
			if opts.socketPath != "" {
				initSocketAndLog(fmt.Sprintf("connected target=%s display=%s hotkey=disabled (Wayland socket mode, remote_dir=%s)", sender.Name(), disp, opts.remoteDir))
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
				initSocketAndLog(fmt.Sprintf("connected target=%s display=%s hotkey=disabled (headless socket mode, remote_dir=%s)", sender.Name(), disp, opts.remoteDir))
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
	return formatBytes64(int64(n))
}

func formatBytes64(n int64) string {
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
	fmt.Printf(`cac-clip %s — Hotkey-triggered image & file clipboard sync to Linux X11/Xvfb over SSH or Docker

Usage:
  cac-clip [daemon] --ssh <[user@]host[:port]> [options]
  cac-clip [daemon] --docker <container> [options]
  cac-clip push     (--ssh <target> | --docker <container> | --socket <path>) [--file <path> ...]
  cac-clip check    (--ssh <target> | --docker <container>)
  cac-clip validate [--compress-threshold <size>] [--remote-dir <path>] [--max-file-bytes <size>]
  cac-clip version  [--short]

Examples:
  # Remote client (Windows / Linux / macOS) connecting over SSH:
  cac-clip --ssh cherny@192.168.31.100:2222
  cac-clip --ssh cherny@192.168.31.100:2222 --hotkey ctrl+alt+shift+v --remote-dir /tmp/cac-clip/files

  # Push current clipboard image or file(s) once (useful for Linux Wayland custom shortcuts):
  cac-clip push --ssh cherny@192.168.31.100:2222
  cac-clip push --ssh cherny@192.168.31.100:2222 --file report.pdf --file data.csv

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
  --remote-dir <path>        Remote Unix directory for synced files (default: /tmp/cac-clip/files)
  --max-file-bytes <size>    Max per-file upload size (default: 50MB; up to 128MiB)
  --socket <path>            Local Unix socket path for triggering running daemon (macOS/Linux)
  --compress-threshold <s>   Auto-compress PNGs above threshold (default: 1MB; 0 to disable)
  --max-bytes <n>            Max PNG size in bytes (default: 26214400)
  --force, -f                (push) Force re-upload even if remote target already holds the same image or files
`, Version)
}
