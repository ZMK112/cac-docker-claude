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
	targetOSSpec              string
	targetOS                  TargetOS
	targetOSExplicit          bool
	noText                    bool
	noTextExplicit            bool
	maxTextBytesSpec          string
	maxTextBytes              int
	maxTextBytesExplicit      bool
}

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(args []string) int {
	subcmd := "daemon"
	rest := args

	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		switch args[0] {
		case "receive":
			return runReceiveSubcommand(args[1:])
		case "receiver":
			return runReceiverSubcommand(args[1:])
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
		case opts.maxTextBytesExplicit:
			fmt.Println(opts.maxTextBytes)
		case opts.targetOSExplicit:
			fmt.Println(opts.targetOS)
		}
		return 0
	}

	var (
		preloaded             *ClipboardPayload
		preloadedIsCompressed bool
	)
	if subcmd == "push" && opts.socketPath != "" {
		socketTargetOS := opts.targetOS
		useSocket := true

		info, connected, legacy, infoErr := tryQueryDaemonInfoViaSocket(opts.socketPath)
		if !connected {
			useSocket = false
			if opts.sshTarget == "" && opts.dockerContainer == "" {
				fmt.Fprintf(os.Stderr, "error: trigger socket %s is not active\n", opts.socketPath)
				return 1
			}
		} else if legacy {
			if opts.targetOS == TargetOSMacOS || opts.noTextExplicit {
				fmt.Fprintf(os.Stderr, "error: %v\n", ErrLegacyDaemonIPC)
				return 1
			}
			socketTargetOS = TargetOSLinux
		} else if infoErr != nil {
			fmt.Fprintf(os.Stderr, "error: query daemon info: %v\n", infoErr)
			return 1
		} else {
			socketTargetOS = info.TargetOS
			if opts.sshTarget != "" || opts.dockerContainer != "" {
				if tmpSender, serr := buildSender(opts); serr == nil {
					wantTarget := tmpSender.Name()
					_ = tmpSender.Close()
					if info.Target != "" && info.Target != wantTarget {
						// Explicit target differs from running daemon: never misuse another target's daemon.
						useSocket = false
					}
				}
			}
			if useSocket && opts.targetOSExplicit && opts.targetOS != TargetOSAuto && info.TargetOS != "" && info.TargetOS != opts.targetOS {
				if opts.sshTarget != "" || opts.dockerContainer != "" {
					useSocket = false
				} else {
					fmt.Fprintf(os.Stderr, "error: active daemon targets %s, not %s (switch target with 'cac clip start --target-os %s')\n", info.TargetOS, opts.targetOS, opts.targetOS)
					return 1
				}
			}
			if useSocket && socketTargetOS == TargetOSMacOS && opts.remoteDirExplicit {
				fmt.Fprintln(os.Stderr, "error: --remote-dir is only supported for Linux targets; macOS uses ~/Library/Application Support/cac-clip/inbox/")
				return 1
			}
		}

		if useSocket {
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
					if opts.targetOSExplicit && opts.targetOS != TargetOSAuto {
						ipcReq.TargetOS = string(opts.targetOS)
					}
					if opts.noTextExplicit {
						nt := opts.noText
						ipcReq.NoText = &nt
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
				readOpts := resolveReadOptions(socketTargetOS, opts, DefaultMacLimits(), socketTargetOS == TargetOSMacOS && info.AllowText)
				payload, readErr := readPayloadForPushWithOptions(opts, readOpts)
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
					if opts.targetOSExplicit && opts.targetOS != TargetOSAuto {
						ipcReq.TargetOS = string(opts.targetOS)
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
				case ClipboardKindText:
					// Never push plain text over legacy PNG IPC; trigger the daemon to read/send text under its policy.
					ipcReq := ipcPushFilesRequest{
						FromClipboard: true,
						Force:         opts.force,
					}
					if opts.targetOSExplicit && opts.targetOS != TargetOSAuto {
						ipcReq.TargetOS = string(opts.targetOS)
					}
					if opts.noTextExplicit {
						nt := opts.noText
						ipcReq.NoText = &nt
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
				if opts.remoteDirExplicit || opts.maxFileBytesExplicit || opts.noTextExplicit || (opts.targetOSExplicit && opts.targetOS != TargetOSAuto) {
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
					if opts.targetOSExplicit && opts.targetOS != TargetOSAuto {
						ipcReq.TargetOS = string(opts.targetOS)
					}
					if opts.noTextExplicit {
						nt := opts.noText
						ipcReq.NoText = &nt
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
	defaultTargetOS := strings.TrimSpace(os.Getenv("CAC_CLIP_TARGET_OS"))
	if defaultTargetOS == "" {
		defaultTargetOS = string(TargetOSAuto)
	}
	defaultNoText := strings.EqualFold(strings.TrimSpace(os.Getenv("CAC_CLIP_NO_TEXT")), "1") ||
		strings.EqualFold(strings.TrimSpace(os.Getenv("CAC_CLIP_NO_TEXT")), "true")
	defaultMaxTextSpec := strings.TrimSpace(os.Getenv("CAC_CLIP_MAX_TEXT_BYTES"))
	if defaultMaxTextSpec == "" {
		defaultMaxTextSpec = DefaultMaxTextBytesSpec
	}

	fs.StringVar(&opts.sshTarget, "ssh", os.Getenv("CAC_CLIP_SSH"), "SSH target ([user@]host[:port] or ~/.ssh/config alias)")
	fs.StringVar(&opts.targetOSSpec, "target-os", defaultTargetOS, "Remote SSH target OS: auto (default), linux, or macos")
	fs.BoolVar(&opts.noText, "no-text", defaultNoText, "Disable plain-text pushing on macOS targets")
	fs.StringVar(&opts.maxTextBytesSpec, "max-text-bytes", defaultMaxTextSpec, "Maximum plain-text payload size for macOS targets (default: 1MB)")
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
		case "target-os":
			opts.targetOSExplicit = true
		case "no-text":
			opts.noTextExplicit = true
		case "max-text-bytes":
			opts.maxTextBytesExplicit = true
		}
	})

	parsedOS, err := ParseTargetOS(opts.targetOSSpec)
	if err != nil {
		return opts, err
	}
	opts.targetOS = parsedOS

	mtb, err := parseMaxTextBytesSpec(opts.maxTextBytesSpec)
	if err != nil {
		return opts, fmt.Errorf("invalid --max-text-bytes: %w", err)
	}
	opts.maxTextBytes = mtb

	if opts.dockerContainer != "" && opts.targetOS == TargetOSMacOS {
		return opts, errors.New("--target-os macos cannot be used with --docker (Docker targets are always Linux)")
	}
	if opts.targetOS == TargetOSMacOS && opts.remoteDirExplicit {
		return opts, errors.New("--remote-dir is only supported for Linux targets; macOS receives files into ~/Library/Application Support/cac-clip/inbox/")
	}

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
			MaxTextBytes:        opts.maxTextBytes,
			TargetOS:            opts.targetOS,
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
	if ms, ok := sender.(MacClipboardSender); ok {
		info, err := ms.CheckTarget(checkCtx)
		if info.TargetOS == TargetOSMacOS {
			if err != nil {
				fmt.Fprintf(os.Stderr, "check failed (%s, target_os=macos platform=%s arch=%s receiver=%s session=%s path=%s): %v\n",
					sender.Name(), info.Platform, info.Arch, info.ReceiverVer, info.SessionState, info.SessionPath, err)
				return 1
			}
			fmt.Printf("READY target=%s target_os=macos platform=%s arch=%s receiver=%s session=%s path=%s kinds=%s\n",
				sender.Name(), info.Platform, info.Arch, info.ReceiverVer, info.SessionState, info.SessionPath, strings.Join(info.SupportedKinds, ","))
			return 0
		}
		if err != nil {
			fmt.Fprintf(os.Stderr, "check failed (%s): %v\n", sender.Name(), err)
			return 1
		}
		fmt.Printf("READY target=%s display=%s\n", sender.Name(), info.Display)
		return 0
	}
	disp, err := sender.Check(checkCtx)
	if err != nil {
		fmt.Fprintf(os.Stderr, "check failed (%s): %v\n", sender.Name(), err)
		return 1
	}
	fmt.Printf("READY target=%s display=%s\n", sender.Name(), disp)
	return 0
}

func resolveReadOptions(resolvedOS TargetOS, opts cliOptions, remoteLimits MacLimits, allowText bool) ClipboardReadOptions {
	imgCap := preCompressImageCap(opts)
	effFile := opts.maxFileBytes
	effText := opts.maxTextBytes
	if resolvedOS == TargetOSMacOS {
		effLim := EffectiveMacLimits(MacLimits{
			MaxTextBytes:      opts.maxTextBytes,
			MaxImageBytes:     opts.maxBytes,
			MaxFileBytes:      opts.maxFileBytes,
			MaxHardFileBytes:  MaxHardFileBytes,
			MaxTotalFileBytes: MaxTotalFileSyncBytes,
			MaxFiles:          MaxFilesPerSync,
		}, remoteLimits)
		effFile = effLim.MaxFileBytes
		effText = effLim.MaxTextBytes
		return ClipboardReadOptions{
			MaxImageBytes:     imgCap,
			MaxFileBytes:      effFile,
			MaxTextBytes:      effText,
			SingleImageAsFile: true,
			AllowText:         allowText && !opts.noText,
			AllowNetworkPaths: opts.allowNetworkFiles,
		}
	}
	return ClipboardReadOptions{
		MaxImageBytes:     imgCap,
		MaxFileBytes:      effFile,
		MaxTextBytes:      0,
		SingleImageAsFile: false,
		AllowText:         false,
		AllowNetworkPaths: opts.allowNetworkFiles,
	}
}

func allowTextForMacTarget(opts cliOptions, resolvedOS TargetOS) bool {
	if resolvedOS != TargetOSMacOS || opts.noText {
		return false
	}
	// Require explicit --target-os macos (or saved CAC_CLIP_TARGET_OS=macos) so plain text is
	// never sent before the user explicitly confirms/saves a macOS target.
	return opts.targetOS == TargetOSMacOS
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
	if errors.Is(err, ErrClipboardChanged) {
		fmt.Fprintf(os.Stderr, "skipped: %v\n", err)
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

func formatMacOKLine(target string, rec MacReceipt, skippedDirs []string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "OK target=%s target_os=macos type=%s count=%d bytes=%d",
		target, rec.Kind, rec.Count, rec.VerifiedBytes)
	if rec.Kind == "files" && rec.ReusedCount > 0 {
		fmt.Fprintf(&b, " uploaded=%d reused=%d", rec.UploadedCount, rec.ReusedCount)
	}
	if rec.Duplicate {
		b.WriteString(" duplicate=true")
	}
	if len(skippedDirs) > 0 {
		fmt.Fprintf(&b, " skipped_dirs=%d", len(skippedDirs))
	}
	return b.String()
}

func runPushOnce(ctx context.Context, sender Sender, opts cliOptions, preloaded *ClipboardPayload, preloadedIsCompressed bool) int {
	// Resolve target OS BEFORE reading clipboard so target policy (single image file vs PNG,
	// plain-text eligibility, and receiver limits) is strictly enforced before enqueueing.
	resolvedInfo := TargetInfo{TargetOS: TargetOSLinux}
	if ms, ok := sender.(MacClipboardSender); ok {
		resolveCtx, cancelResolve := interactiveConnectContext(ctx, opts, 20*time.Second)
		info, rerr := ms.EnsureTargetResolved(resolveCtx)
		cancelResolve()
		if rerr != nil {
			fmt.Fprintf(os.Stderr, "push failed: %v\n", rerr)
			return 1
		}
		resolvedInfo = info
		if resolvedInfo.TargetOS == TargetOSMacOS && opts.remoteDirExplicit {
			fmt.Fprintln(os.Stderr, "error: --remote-dir is only supported for Linux targets; macOS uses ~/Library/Application Support/cac-clip/inbox/")
			return 2
		}
	}

	var payload ClipboardPayload
	compressThreshold := opts.compressThreshold
	allowText := allowTextForMacTarget(opts, resolvedInfo.TargetOS)
	if preloaded != nil {
		payload = *preloaded
		if preloadedIsCompressed {
			compressThreshold = 0
		}
	} else {
		readOpts := resolveReadOptions(resolvedInfo.TargetOS, opts, resolvedInfo.Limits, allowText)
		var err error
		payload, err = readPayloadForPushWithOptions(opts, readOpts)
		if len(payload.SkippedDirs) > 0 && err == nil {
			fmt.Fprintf(os.Stderr, "warning: %s\n", formatSkippedDirsHint(payload.SkippedDirs))
		}
		if err != nil {
			if resolvedInfo.TargetOS == TargetOSMacOS && !allowText && !opts.noText && errors.Is(err, ErrNoImage) {
				fmt.Fprintln(os.Stderr, "hint: macOS target detected via auto mode; pass --target-os macos (or save target) to enable plain-text push")
			}
			return reportPushReadError(err, payload.SkippedDirs, opts.allowNoImage)
		}
	}

	if resolvedInfo.TargetOS == TargetOSMacOS {
		ms, ok := sender.(MacClipboardSender)
		if !ok {
			fmt.Fprintln(os.Stderr, "push failed: transport does not support macOS receiver protocol")
			return 1
		}
		switch payload.Kind {
		case ClipboardKindText:
			if !allowText {
				return reportPushReadError(ErrNoImage, payload.SkippedDirs, opts.allowNoImage)
			}
			pushCtx, cancel := interactiveConnectContext(ctx, opts, 30*time.Second)
			defer cancel()
			rec, err := ms.PushText(pushCtx, payload.Text)
			if err != nil {
				fmt.Fprintf(os.Stderr, "push failed: %v\n", err)
				return 1
			}
			fmt.Println(formatMacOKLine(sender.Name(), rec, payload.SkippedDirs))
			return 0

		case ClipboardKindImage:
			effImgMax := opts.maxBytes
			if resolvedInfo.Limits.MaxImageBytes > 0 && resolvedInfo.Limits.MaxImageBytes < effImgMax {
				effImgMax = resolvedInfo.Limits.MaxImageBytes
			}
			compressed, _, cerr := CompressPNGIfNeeded(payload.PNGData, compressThreshold, effImgMax)
			if cerr != nil {
				fmt.Fprintf(os.Stderr, "push failed: %v\n", cerr)
				return 1
			}
			pushCtx, cancel := interactiveConnectContext(ctx, opts, 30*time.Second)
			defer cancel()
			rec, err := ms.PushMacPNG(pushCtx, compressed, sha256Hex(compressed))
			if err != nil {
				fmt.Fprintf(os.Stderr, "push failed: %v\n", err)
				return 1
			}
			fmt.Println(formatMacOKLine(sender.Name(), rec, payload.SkippedDirs))
			return 0

		case ClipboardKindFiles:
			var totalBytes int64
			for _, f := range payload.Files {
				totalBytes += f.Size
			}
			pushCtx, cancel := interactiveConnectContext(ctx, opts, fileTransferTimeout(totalBytes))
			defer cancel()
			rec, err := ms.PushMacFiles(pushCtx, payload.Files, opts.maxFileBytes, opts.force)
			if err != nil {
				fmt.Fprintf(os.Stderr, "push failed: %v\n", err)
				return 1
			}
			fmt.Println(formatMacOKLine(sender.Name(), rec, payload.SkippedDirs))
			return 0

		default:
			return reportPushReadError(ErrNoImage, payload.SkippedDirs, opts.allowNoImage)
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
	return readPayloadForPushWithOptions(opts, resolveReadOptions(TargetOSLinux, opts, DefaultMacLimits(), false))
}

func readPayloadForPushWithOptions(opts cliOptions, readOpts ClipboardReadOptions) (ClipboardPayload, error) {
	rawLimit := rawInputCapBytes(opts.maxBytes)
	switch {
	case opts.useStdin:
		raw, rerr := readAllBounded(os.Stdin, rawLimit)
		if rerr != nil {
			return ClipboardPayload{}, rerr
		}
		pngBytes, err := NormalizeToPNGWithLimit(raw, readOpts.MaxImageBytes)
		if err != nil {
			return ClipboardPayload{}, err
		}
		return ClipboardPayload{Kind: ClipboardKindImage, PNGData: pngBytes}, nil
	case len(opts.filePaths) > 0:
		return preparePayloadFromPathsWithOptions(opts.filePaths, readOpts)
	case opts.filePath != "":
		return preparePayloadFromPathsWithOptions([]string{opts.filePath}, readOpts)
	default:
		return ReadClipboardPayloadWithOptions(readOpts)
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
	resolvedInfo := TargetInfo{TargetOS: TargetOSLinux}
	var (
		disp string
		err  error
	)
	if ms, ok := sender.(MacClipboardSender); ok {
		resolvedInfo, err = ms.CheckTarget(checkCtx)
		disp = resolvedInfo.Display
		if resolvedInfo.TargetOS == TargetOSMacOS {
			disp = "macos:" + resolvedInfo.SessionPath
		}
	} else {
		disp, err = sender.Check(checkCtx)
		resolvedInfo.Display = disp
	}
	cancel()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: failed to connect to %s: %v\n", sender.Name(), err)
		return 1
	}
	if resolvedInfo.TargetOS == TargetOSMacOS && opts.remoteDirExplicit {
		fmt.Fprintln(os.Stderr, "error: --remote-dir is only supported for Linux targets; macOS uses ~/Library/Application Support/cac-clip/inbox/")
		return 2
	}

	allowDaemonText := allowTextForMacTarget(opts, resolvedInfo.TargetOS)
	if resolvedInfo.TargetOS == TargetOSMacOS && !allowDaemonText && !opts.noText {
		logLine("macOS target detected via auto mode: plain-text hotkey push disabled until saved or started with --target-os macos")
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

	var dedup *dedupCache
	if resolvedInfo.TargetOS != TargetOSMacOS {
		dedup = loadDefaultDedupCache()
	}

	pushMacPNGNow := func(rawPNG []byte, needNormalize bool, skipCompress bool, start time.Time) string {
		ms, ok := sender.(MacClipboardSender)
		if !ok {
			return "ERR transport does not support macOS receiver"
		}
		pngData := rawPNG
		if needNormalize {
			normLimit := preCompressImageCap(opts)
			if skipCompress {
				normLimit = opts.maxBytes
			}
			norm, nerr := NormalizeToPNGWithLimit(pngData, normLimit)
			if nerr != nil {
				logLine("push failed: %v", nerr)
				return fmt.Sprintf("ERR %v", nerr)
			}
			pngData = norm
		}
		ct := opts.compressThreshold
		if skipCompress {
			ct = 0
		}
		effMax := opts.maxBytes
		if resolvedInfo.Limits.MaxImageBytes > 0 && resolvedInfo.Limits.MaxImageBytes < effMax {
			effMax = resolvedInfo.Limits.MaxImageBytes
		}
		compressed, didComp, cerr := CompressPNGIfNeeded(pngData, ct, effMax)
		if cerr != nil {
			logLine("push failed: %v", cerr)
			return fmt.Sprintf("ERR %v", cerr)
		}
		pushCtx, cancelPush := context.WithTimeout(daemonCtx, 30*time.Second)
		defer cancelPush()
		rec, perr := ms.PushMacPNG(pushCtx, compressed, sha256Hex(compressed))
		if perr != nil {
			logLine("push failed: %v", perr)
			return fmt.Sprintf("ERR %v", perr)
		}
		dur := time.Since(start).Round(time.Millisecond)
		if didComp {
			logLine("synced macOS PNG (%s -> %s in %s)", formatBytes(len(pngData)), formatBytes(len(compressed)), dur)
		} else {
			logLine("synced macOS PNG (%s in %s)", formatBytes(len(compressed)), dur)
		}
		return formatMacOKLine(sender.Name(), rec, nil)
	}

	pushMacTextNow := func(text string, start time.Time) string {
		ms, ok := sender.(MacClipboardSender)
		if !ok {
			return "ERR transport does not support macOS receiver"
		}
		pushCtx, cancelPush := context.WithTimeout(daemonCtx, 30*time.Second)
		defer cancelPush()
		rec, perr := ms.PushText(pushCtx, text)
		if perr != nil {
			logLine("text push failed: %v", perr)
			return fmt.Sprintf("ERR %v", perr)
		}
		dur := time.Since(start).Round(time.Millisecond)
		logLine("synced macOS text (%s in %s)", formatBytes64(rec.VerifiedBytes), dur)
		return formatMacOKLine(sender.Name(), rec, nil)
	}

	pushMacFilesNow := func(files []PreparedFile, skippedDirs []string, maxFileBytesOverride int64, force bool, start time.Time) string {
		ms, ok := sender.(MacClipboardSender)
		if !ok {
			return "ERR transport does not support macOS receiver"
		}
		effMaxFile := opts.maxFileBytes
		if maxFileBytesOverride > 0 {
			effMaxFile = maxFileBytesOverride
		}
		var totalBytes int64
		for _, f := range files {
			totalBytes += f.Size
		}
		pushCtx, cancelPush := context.WithTimeout(daemonCtx, fileTransferTimeout(totalBytes))
		defer cancelPush()
		rec, perr := ms.PushMacFiles(pushCtx, files, effMaxFile, force)
		if perr != nil {
			logLine("file push failed: %v", perr)
			return fmt.Sprintf("ERR %v", perr)
		}
		dur := time.Since(start).Round(time.Millisecond)
		logLine("synced macOS files (count=%d bytes=%s uploaded=%d reused=%d in %s)",
			rec.Count, formatBytes64(rec.VerifiedBytes), rec.UploadedCount, rec.ReusedCount, dur)
		return formatMacOKLine(sender.Name(), rec, skippedDirs)
	}

	pushDataNow := func(pngData []byte, skipCompress bool, force bool) string {
		if resolvedInfo.TargetOS == TargetOSMacOS {
			return pushMacPNGNow(pngData, true, skipCompress, time.Now())
		}
		pushOpts := opts
		if skipCompress {
			pushOpts.compressThreshold = 0
		}
		return daemonCompressAndPushPNGWithDedup(daemonCtx, sender, pushOpts, pngData, true, force, dedup, time.Now())
	}

	handlePayloadNow := func(payload ClipboardPayload, err error, remoteDirOverride string, maxFileBytesOverride int64, force bool, allowTextOverride bool, start time.Time) string {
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
			if errors.Is(err, ErrClipboardChanged) {
				logLine("skipped: %v", err)
				return "SKIP clipboard-changed"
			}
			if errors.Is(err, ErrNoImage) {
				logLine("skipped: clipboard has no supported content")
				return "SKIP no-image"
			}
			logLine("read clipboard error: %v", err)
			return fmt.Sprintf("ERR %v", err)
		}
		effOpts := opts
		if maxFileBytesOverride > 0 {
			effOpts.maxFileBytes = maxFileBytesOverride
		}
		if resolvedInfo.TargetOS == TargetOSMacOS {
			switch payload.Kind {
			case ClipboardKindText:
				if !allowTextOverride {
					return "SKIP no-image"
				}
				return pushMacTextNow(payload.Text, start)
			case ClipboardKindImage:
				return pushMacPNGNow(payload.PNGData, false, false, start)
			case ClipboardKindFiles:
				return pushMacFilesNow(payload.Files, payload.SkippedDirs, maxFileBytesOverride, force, start)
			default:
				return "SKIP no-image"
			}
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

	syncClipboardNow := func(remoteDirOverride string, maxFileBytesOverride int64, force bool, allowTextOverride bool) string {
		start := time.Now()
		effOpts := opts
		if maxFileBytesOverride > 0 {
			effOpts.maxFileBytes = maxFileBytesOverride
		}
		readOpts := resolveReadOptions(resolvedInfo.TargetOS, effOpts, resolvedInfo.Limits, allowTextOverride)
		payload, err := preparePayloadBounded(daemonCtx, daemonFilePrepareTimeout, func() (ClipboardPayload, error) {
			return ReadClipboardPayloadWithOptions(readOpts)
		})
		return handlePayloadNow(payload, err, remoteDirOverride, maxFileBytesOverride, force, allowTextOverride, start)
	}

	pushFilesNow := func(req ipcPushFilesRequest) string {
		if req.TargetOS != "" && TargetOS(req.TargetOS) != TargetOSAuto && TargetOS(req.TargetOS) != resolvedInfo.TargetOS {
			return fmt.Sprintf("ERR target OS mismatch (daemon targets %s, requested %s)", resolvedInfo.TargetOS, req.TargetOS)
		}
		if resolvedInfo.TargetOS == TargetOSMacOS && strings.TrimSpace(req.RemoteDir) != "" {
			return "ERR --remote-dir is not supported for macOS targets"
		}
		effAllowText := allowDaemonText
		if req.NoText != nil && *req.NoText {
			effAllowText = false
		}
		effMaxFile := opts.maxFileBytes
		if req.MaxFileBytes > 0 {
			effMaxFile = req.MaxFileBytes
		}
		if req.FromClipboard {
			return syncClipboardNow(req.RemoteDir, effMaxFile, req.Force, effAllowText)
		}
		start := time.Now()
		effOpts := opts
		effOpts.maxFileBytes = effMaxFile
		readOpts := resolveReadOptions(resolvedInfo.TargetOS, effOpts, resolvedInfo.Limits, effAllowText)
		payload, err := preparePayloadBounded(daemonCtx, daemonFilePrepareTimeout, func() (ClipboardPayload, error) {
			return preparePayloadFromPathsWithOptions(req.Paths, readOpts)
		})
		return handlePayloadNow(payload, err, req.RemoteDir, effMaxFile, req.Force, effAllowText, start)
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
					res = syncClipboardNow("", 0, req.force, allowDaemonText)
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

	onSocketInfo := func() ipcDaemonInfo {
		return ipcDaemonInfo{
			IPCVersion: CurrentIPCProtocolVersion,
			Target:     sender.Name(),
			TargetOS:   resolvedInfo.TargetOS,
			AllowText:  allowDaemonText,
			NoText:     opts.noText,
		}
	}

	initSocketAndLog := func(modeDesc string) {
		stop, serr := startTriggerSocketWithInfo(daemonCtx, opts.socketPath, opts.maxBytes, onSocketTrigger, onSocketPushPNG, onSocketPushFiles, onSocketInfo)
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
	modeSuffix := fmt.Sprintf("image+file mode, remote_dir=%s", opts.remoteDir)
	if resolvedInfo.TargetOS == TargetOSMacOS {
		if allowDaemonText {
			modeSuffix = fmt.Sprintf("target_os=macos, text+image+file mode, path=%s", resolvedInfo.SessionPath)
		} else {
			modeSuffix = fmt.Sprintf("target_os=macos, image+file mode (text disabled), path=%s", resolvedInfo.SessionPath)
		}
	}
	if opts.noHotkey {
		initSocketAndLog(fmt.Sprintf("connected target=%s display=%s hotkey=disabled (socket-only mode, %s)", sender.Name(), disp, modeSuffix))
		<-daemonCtx.Done()
	} else {
		hkErr = ListenHotkey(daemonCtx, spec, func() {
			initSocketAndLog(fmt.Sprintf("connected target=%s display=%s hotkey=%s (%s)", sender.Name(), disp, spec.FormatForOS(runtime.GOOS), modeSuffix))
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
	fmt.Printf(`cac-clip %s — Hotkey-triggered clipboard sync to Linux X11/Xvfb or remote macOS over SSH or Docker

Usage:
  cac-clip [daemon] --ssh <[user@]host[:port]> [options]
  cac-clip [daemon] --docker <container> [options]
  cac-clip push     (--ssh <target> | --docker <container> | --socket <path>) [--file <path> ...]
  cac-clip check    (--ssh <target> | --docker <container>)
  cac-clip receive  --stdio | --probe               (macOS receiver)
  cac-clip receiver install|status|uninstall|serve  (macOS GUI LaunchAgent)
  cac-clip validate [--compress-threshold <size>] [--remote-dir <path>] [--max-file-bytes <size>] [--max-text-bytes <size>] [--target-os <os>]
  cac-clip version  [--short]

Examples:
  # Remote Linux X11 / CAC container over SSH:
  cac-clip --ssh cherny@192.0.2.100:2222
  cac-clip --ssh cherny@192.0.2.100:2222 --hotkey ctrl+alt+shift+v --remote-dir /tmp/cac-clip/files

  # Remote macOS desktop host over SSH (text + screenshots + Finder files):
  cac-clip check --ssh dev@mac-mini.local:22 --target-os macos
  cac-clip --ssh dev@mac-mini.local:22 --target-os macos
  cac-clip push --ssh dev@mac-mini.local:22 --target-os macos

  # Push current clipboard content or file(s) once:
  cac-clip push --ssh cherny@192.0.2.100:2222
  cac-clip push --ssh cherny@192.0.2.100:2222 --file report.pdf --file data.csv

  # Local host Docker workstation container:
  cac-clip --docker boris-main --docker-user cherny

Options:
  --ssh <target>             SSH destination ([user@]host[:port], ssh://..., or ~/.ssh/config alias)
  --target-os <os>           Remote SSH OS: auto (default), linux, or macos
  --no-text                  Disable plain-text pushing on macOS targets
  --max-text-bytes <size>    Max plain-text payload size on macOS targets (default: 1MB)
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
  --display <display>        Remote X11 display override (Linux targets; default: auto-detect :99)
  --remote-dir <path>        Remote Unix directory for synced files (Linux targets; default: /tmp/cac-clip/files)
  --max-file-bytes <size>    Max per-file upload size (default: 50MB; up to 128MiB)
  --socket <path>            Local Unix socket path for triggering running daemon (macOS/Linux)
  --compress-threshold <s>   Auto-compress PNGs above threshold (default: 1MB; 0 to disable)
  --max-bytes <n>            Max PNG size in bytes (default: 26214400)
  --force, -f                (push) Force re-upload even if remote target already holds the same content
`, Version)
}
