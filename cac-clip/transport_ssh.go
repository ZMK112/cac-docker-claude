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
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
	"golang.org/x/term"
)

type HostKeyMode string

const (
	HostKeyAcceptNew HostKeyMode = "accept-new"
	HostKeyStrict    HostKeyMode = "strict"
	HostKeyIgnore    HostKeyMode = "ignore"
)

type SSHConfig struct {
	Target          string
	User            string
	Port            int
	IdentityFile    string
	SSHConfigPath   string
	Display         string
	HostKeyMode     HostKeyMode
	KnownHostsPath  string
	Password        string
	PasswordStdin   bool
	UseSystemSSH    bool
	SystemSSHBinary string
}

// PersistentSSHSender maintains a single multiplexed SSH connection with
// keepalives and transparent reconnects across hotkey triggers.
type PersistentSSHSender struct {
	cfg      SSHConfig
	resolved ResolvedSSH

	mu             sync.Mutex
	client         *ssh.Client
	keepaliveStop  chan struct{}
	cachedPassword string
	passwordTried  bool
	signersLoaded  bool
	signers        []ssh.Signer
	agentCleanup   func()
	closed         bool
}

func NewSSHSender(cfg SSHConfig) (Sender, error) {
	resolved, err := ResolveSSHTarget(cfg.Target, cfg.User, cfg.Port, cfg.IdentityFile, cfg.SSHConfigPath)
	if err != nil {
		return nil, err
	}

	if cfg.UseSystemSSH {
		return newSystemSSHSender(cfg, resolved), nil
	}

	if cfg.HostKeyMode == "" {
		cfg.HostKeyMode = HostKeyAcceptNew
	}
	switch cfg.HostKeyMode {
	case HostKeyAcceptNew, HostKeyStrict, HostKeyIgnore:
	default:
		return nil, fmt.Errorf("invalid --host-key-mode %q (expected accept-new, strict, or ignore)", cfg.HostKeyMode)
	}

	pw := cfg.Password
	if pw == "" {
		pw = os.Getenv("CAC_CLIP_SSH_PASSWORD")
	}
	if cfg.PasswordStdin && pw == "" {
		b, err := io.ReadAll(io.LimitReader(os.Stdin, 4096))
		if err != nil {
			return nil, fmt.Errorf("read password from stdin: %w", err)
		}
		pw = strings.TrimRight(string(b), "\r\n")
	}

	if cfg.KnownHostsPath == "" {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			cfg.KnownHostsPath = filepath.Join(home, ".ssh", "known_hosts")
		}
	}

	return &PersistentSSHSender{
		cfg:            cfg,
		resolved:       resolved,
		cachedPassword: pw,
	}, nil
}

func (s *PersistentSSHSender) Name() string {
	return fmt.Sprintf("ssh:%s@%s", s.resolved.User, s.resolved.Addr())
}

func (s *PersistentSSHSender) Check(ctx context.Context) (string, error) {
	script, err := BuildRemotePingScript(s.cfg.Display)
	if err != nil {
		return "", err
	}
	out, err := s.runRemoteScript(ctx, script, nil)
	if err != nil {
		return "", err
	}
	return parseRemoteReadyLine(out)
}

func (s *PersistentSSHSender) PushPNG(ctx context.Context, pngData []byte) (PushResult, error) {
	script, err := BuildRemotePushScript(s.cfg.Display)
	if err != nil {
		return PushResult{}, err
	}
	out, err := s.runRemoteScript(ctx, script, pngData)
	if err != nil {
		return PushResult{}, err
	}
	return parseRemoteOKLine(out, len(pngData)), nil
}

func (s *PersistentSSHSender) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.closed = true
	s.closeClientLocked()
	if s.agentCleanup != nil {
		s.agentCleanup()
		s.agentCleanup = nil
	}
	return nil
}

func (s *PersistentSSHSender) closeClientLocked() {
	if s.keepaliveStop != nil {
		close(s.keepaliveStop)
		s.keepaliveStop = nil
	}
	if s.client != nil {
		_ = s.client.Close()
		s.client = nil
	}
}

func (s *PersistentSSHSender) runRemoteScript(ctx context.Context, script string, stdinData []byte) (string, error) {
	var lastErr error
	for attempt := 0; attempt < 2; attempt++ {
		client, err := s.getOrDial(ctx)
		if err != nil {
			return "", err
		}
		out, err := execSSHSession(ctx, client, "sh -c "+shellSingleQuote(script), stdinData)
		if err == nil {
			return out, nil
		}
		lastErr = err
		// If the session failed before running cleanly because the pooled SSH
		// transport dropped, reset and retry once. Wait: don't retry exit errors
		// from remote script itself (ExitError).
		var exitErr *ssh.ExitError
		if errors.As(err, &exitErr) {
			return "", err
		}
		s.mu.Lock()
		if s.client == client {
			s.closeClientLocked()
		}
		s.mu.Unlock()
	}
	return "", lastErr
}

func execSSHSession(ctx context.Context, client *ssh.Client, command string, stdinData []byte) (string, error) {
	session, err := client.NewSession()
	if err != nil {
		return "", err
	}
	defer session.Close()

	if stdinData != nil {
		session.Stdin = bytes.NewReader(stdinData)
	}
	var stdout, stderr bytes.Buffer
	session.Stdout = &stdout
	session.Stderr = &stderr

	done := make(chan error, 1)
	go func() {
		done <- session.Run(command)
	}()

	select {
	case <-ctx.Done():
		_ = session.Close()
		return "", ctx.Err()
	case err := <-done:
		if err != nil {
			msg := strings.TrimSpace(stderr.String())
			if msg != "" {
				return "", fmt.Errorf("%w: %s", err, msg)
			}
			return "", err
		}
		return stdout.String(), nil
	}
}

func (s *PersistentSSHSender) getOrDial(ctx context.Context) (*ssh.Client, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil, errors.New("SSH sender closed")
	}
	if s.client != nil {
		return s.client, nil
	}

	authMethods, err := s.buildAuthMethodsLocked()
	if err != nil {
		return nil, err
	}
	hkCallback, err := s.hostKeyCallback()
	if err != nil {
		return nil, err
	}

	sshCfg := &ssh.ClientConfig{
		User:            s.resolved.User,
		Auth:            authMethods,
		HostKeyCallback: hkCallback,
		Timeout:         10 * time.Second,
	}

	dialer := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
	rawConn, err := dialer.DialContext(ctx, "tcp", s.resolved.Addr())
	if err != nil {
		return nil, fmt.Errorf("SSH dial %s: %w", s.resolved.Addr(), err)
	}

	sshConn, chans, reqs, err := ssh.NewClientConn(rawConn, s.resolved.Addr(), sshCfg)
	if err != nil {
		_ = rawConn.Close()
		// Retry interactive password prompt once if public-key/agent failed and we have a TTY.
		if s.cachedPassword == "" && isTerminalInteractive() && !s.passwordTried {
			s.passwordTried = true
			pw, perr := promptSecret(fmt.Sprintf("%s@%s password: ", s.resolved.User, s.resolved.Host))
			if perr == nil && pw != "" {
				s.cachedPassword = pw
				return s.dialWithCachedPasswordLocked(ctx, hkCallback)
			}
		}
		return nil, fmt.Errorf("SSH handshake %s@%s: %w", s.resolved.User, s.resolved.Addr(), err)
	}

	client := ssh.NewClient(sshConn, chans, reqs)
	s.client = client
	stopCh := make(chan struct{})
	s.keepaliveStop = stopCh
	go s.runKeepalive(client, stopCh)
	return client, nil
}

func (s *PersistentSSHSender) dialWithCachedPasswordLocked(ctx context.Context, hkCallback ssh.HostKeyCallback) (*ssh.Client, error) {
	authMethods, err := s.buildAuthMethodsLocked()
	if err != nil {
		return nil, err
	}
	sshCfg := &ssh.ClientConfig{
		User:            s.resolved.User,
		Auth:            authMethods,
		HostKeyCallback: hkCallback,
		Timeout:         10 * time.Second,
	}
	dialer := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
	rawConn, err := dialer.DialContext(ctx, "tcp", s.resolved.Addr())
	if err != nil {
		return nil, fmt.Errorf("SSH dial %s: %w", s.resolved.Addr(), err)
	}
	sshConn, chans, reqs, err := ssh.NewClientConn(rawConn, s.resolved.Addr(), sshCfg)
	if err != nil {
		_ = rawConn.Close()
		return nil, fmt.Errorf("SSH auth %s@%s: %w", s.resolved.User, s.resolved.Addr(), err)
	}
	client := ssh.NewClient(sshConn, chans, reqs)
	s.client = client
	stopCh := make(chan struct{})
	s.keepaliveStop = stopCh
	go s.runKeepalive(client, stopCh)
	return client, nil
}

func (s *PersistentSSHSender) runKeepalive(client *ssh.Client, stopCh <-chan struct{}) {
	ticker := time.NewTicker(25 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-stopCh:
			return
		case <-ticker.C:
			done := make(chan error, 1)
			go func() {
				_, _, err := client.SendRequest("keepalive@openssh.com", true, nil)
				done <- err
			}()
			select {
			case <-stopCh:
				return
			case err := <-done:
				if err != nil {
					s.mu.Lock()
					if s.client == client {
						s.closeClientLocked()
					}
					s.mu.Unlock()
					return
				}
			case <-time.After(10 * time.Second):
				s.mu.Lock()
				if s.client == client {
					s.closeClientLocked()
				}
				s.mu.Unlock()
				return
			}
		}
	}
}

func (s *PersistentSSHSender) buildAuthMethodsLocked() ([]ssh.AuthMethod, error) {
	if !s.signersLoaded {
		s.signers = s.loadKeySignersLocked()
		s.signersLoaded = true
	}

	var methods []ssh.AuthMethod
	if len(s.signers) > 0 {
		methods = append(methods, ssh.PublicKeys(s.signers...))
	}

	if ag, cleanup, err := dialSSHAgent(); err == nil && ag != nil {
		if s.agentCleanup != nil {
			s.agentCleanup()
		}
		s.agentCleanup = cleanup
		methods = append(methods, ssh.PublicKeysCallback(ag.Signers))
	}

	methods = append(methods,
		ssh.PasswordCallback(func() (string, error) {
			if s.cachedPassword != "" {
				return s.cachedPassword, nil
			}
			if !isTerminalInteractive() {
				return "", errors.New("no SSH password provided (set CAC_CLIP_SSH_PASSWORD or use key auth)")
			}
			pw, err := promptSecret(fmt.Sprintf("%s@%s password: ", s.resolved.User, s.resolved.Host))
			if err != nil {
				return "", err
			}
			s.cachedPassword = pw
			return pw, nil
		}),
		ssh.KeyboardInteractive(func(user, instruction string, questions []string, echos []bool) ([]string, error) {
			answers := make([]string, len(questions))
			for i, q := range questions {
				if s.cachedPassword != "" && strings.Contains(strings.ToLower(q), "password") {
					answers[i] = s.cachedPassword
					continue
				}
				if !isTerminalInteractive() {
					return nil, errors.New("interactive SSH prompt unsupported without TTY")
				}
				if echos[i] {
					ans, err := promptPlain(q)
					if err != nil {
						return nil, err
					}
					answers[i] = ans
				} else {
					ans, err := promptSecret(q)
					if err != nil {
						return nil, err
					}
					if strings.Contains(strings.ToLower(q), "password") {
						s.cachedPassword = ans
					}
					answers[i] = ans
				}
			}
			return answers, nil
		}),
	)

	return methods, nil
}

func (s *PersistentSSHSender) loadKeySignersLocked() []ssh.Signer {
	candidates := append([]string{}, s.resolved.IdentityFiles...)
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		for _, name := range []string{"id_ed25519", "id_ecdsa", "id_rsa"} {
			p := filepath.Join(home, ".ssh", name)
			if !containsString(candidates, p) {
				candidates = append(candidates, p)
			}
		}
	}

	var signers []ssh.Signer
	seen := make(map[string]struct{})
	for _, path := range candidates {
		if path == "" {
			continue
		}
		if _, ok := seen[path]; ok {
			continue
		}
		seen[path] = struct{}{}
		pemBytes, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		signer, err := ssh.ParsePrivateKey(pemBytes)
		if err == nil {
			signers = append(signers, signer)
			continue
		}
		var passErr *ssh.PassphraseMissingError
		if errors.As(err, &passErr) && isTerminalInteractive() {
			pass, perr := promptSecret(fmt.Sprintf("Enter passphrase for key %s: ", path))
			if perr == nil && pass != "" {
				if signer, err2 := ssh.ParsePrivateKeyWithPassphrase(pemBytes, []byte(pass)); err2 == nil {
					signers = append(signers, signer)
				}
			}
		}
	}
	return signers
}

func (s *PersistentSSHSender) hostKeyCallback() (ssh.HostKeyCallback, error) {
	if s.cfg.HostKeyMode == HostKeyIgnore {
		return ssh.InsecureIgnoreHostKey(), nil
	}

	khPath := s.cfg.KnownHostsPath
	if khPath == "" {
		if s.cfg.HostKeyMode == HostKeyStrict {
			return nil, errors.New("strict host key mode requires a known_hosts path")
		}
		return ssh.InsecureIgnoreHostKey(), nil
	}

	if _, err := os.Stat(khPath); os.IsNotExist(err) {
		if s.cfg.HostKeyMode == HostKeyStrict {
			return nil, fmt.Errorf("known_hosts file not found at %s", khPath)
		}
		if mkErr := os.MkdirAll(filepath.Dir(khPath), 0700); mkErr != nil {
			return nil, mkErr
		}
		if f, err := os.OpenFile(khPath, os.O_CREATE|os.O_WRONLY, 0600); err == nil {
			_ = f.Close()
		}
	}

	cb, err := knownhosts.New(khPath)
	if err != nil {
		return nil, fmt.Errorf("load known_hosts (%s): %w", khPath, err)
	}
	if s.cfg.HostKeyMode == HostKeyStrict {
		return cb, nil
	}

	// HostKeyAcceptNew: verify existing keys strictly, trust on first use for unknown hosts.
	return func(hostname string, remote net.Addr, key ssh.PublicKey) error {
		err := cb(hostname, remote, key)
		if err == nil {
			return nil
		}
		var keyErr *knownhosts.KeyError
		if errors.As(err, &keyErr) {
			if len(keyErr.Want) > 0 {
				return fmt.Errorf(
					"REMOTE HOST IDENTIFICATION HAS CHANGED for %s (%s): %w\n"+
						"  Fix with: ssh-keygen -R %s\n"+
						"  Or bypass (container rebuild testing): --insecure-ignore-host-key",
					hostname, khPath, err, knownhosts.Normalize(hostname),
				)
			}
			line := knownhosts.Line([]string{knownhosts.Normalize(hostname)}, key)
			f, ferr := os.OpenFile(khPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
			if ferr == nil {
				_, _ = fmt.Fprintln(f, line)
				_ = f.Close()
			}
			return nil
		}
		return err
	}, nil
}

func containsString(items []string, target string) bool {
	for _, it := range items {
		if it == target {
			return true
		}
	}
	return false
}

func isTerminalInteractive() bool {
	return term.IsTerminal(int(os.Stdin.Fd()))
}

func promptSecret(prompt string) (string, error) {
	fmt.Fprint(os.Stderr, prompt)
	b, err := term.ReadPassword(int(os.Stdin.Fd()))
	fmt.Fprintln(os.Stderr)
	if err != nil {
		return "", err
	}
	return strings.TrimRight(string(b), "\r\n"), nil
}

func promptPlain(prompt string) (string, error) {
	fmt.Fprint(os.Stderr, prompt)
	r := bufio.NewReader(os.Stdin)
	line, err := r.ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return "", err
	}
	return strings.TrimRight(line, "\r\n"), nil
}

// SystemSSHSender shells out to the user's native `ssh` binary so ProxyJump /
// ProxyCommand / custom agent plugins in ~/.ssh/config work identically.
type SystemSSHSender struct {
	cfg      SSHConfig
	resolved ResolvedSSH
}

func newSystemSSHSender(cfg SSHConfig, resolved ResolvedSSH) *SystemSSHSender {
	if cfg.SystemSSHBinary == "" {
		cfg.SystemSSHBinary = "ssh"
	}
	return &SystemSSHSender{cfg: cfg, resolved: resolved}
}

func (s *SystemSSHSender) Name() string {
	return fmt.Sprintf("ssh-cmd:%s@%s", s.resolved.User, s.resolved.Addr())
}

func (s *SystemSSHSender) sshArgs(remoteCmd string) []string {
	var args []string
	if s.cfg.SSHConfigPath != "" {
		args = append(args, "-F", s.cfg.SSHConfigPath)
	}
	if s.cfg.IdentityFile != "" {
		args = append(args, "-i", expandHomePath(s.cfg.IdentityFile))
	}
	if s.resolved.Port > 0 {
		args = append(args, "-p", strconv.Itoa(s.resolved.Port))
	}
	if s.cfg.HostKeyMode == HostKeyIgnore {
		args = append(args, "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null")
	} else if s.cfg.HostKeyMode == HostKeyStrict {
		args = append(args, "-o", "StrictHostKeyChecking=yes")
	} else {
		args = append(args, "-o", "StrictHostKeyChecking=accept-new")
	}
	args = append(args, "-o", "ConnectTimeout=10")
	args = append(args, s.resolved.User+"@"+s.resolved.Host, remoteCmd)
	return args
}

func (s *SystemSSHSender) runScript(ctx context.Context, script string, stdinData []byte) (string, error) {
	args := s.sshArgs("sh -c " + shellSingleQuote(script))
	cmd := exec.CommandContext(ctx, s.cfg.SystemSSHBinary, args...)
	if stdinData != nil {
		cmd.Stdin = bytes.NewReader(stdinData)
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = err.Error()
		}
		return "", fmt.Errorf("system ssh failed: %s", msg)
	}
	return stdout.String(), nil
}

func (s *SystemSSHSender) Check(ctx context.Context) (string, error) {
	script, err := BuildRemotePingScript(s.cfg.Display)
	if err != nil {
		return "", err
	}
	out, err := s.runScript(ctx, script, nil)
	if err != nil {
		return "", err
	}
	return parseRemoteReadyLine(out)
}

func (s *SystemSSHSender) PushPNG(ctx context.Context, pngData []byte) (PushResult, error) {
	script, err := BuildRemotePushScript(s.cfg.Display)
	if err != nil {
		return PushResult{}, err
	}
	out, err := s.runScript(ctx, script, pngData)
	if err != nil {
		return PushResult{}, err
	}
	return parseRemoteOKLine(out, len(pngData)), nil
}

func (s *SystemSSHSender) Close() error {
	return nil
}
