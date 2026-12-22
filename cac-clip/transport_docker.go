package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"time"
)

var validDockerContainerRe = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]*$`)

// DockerConfig configures host-to-container transfers via `docker exec`.
type DockerConfig struct {
	Container      string
	User           string
	Display        string
	DockerBin      string
	CleanDockerEnv bool
	MaxBytes       int
	MaxFileBytes   int64
}

const displayCacheTTL = 60 * time.Second

// DockerSender runs xclip inside a local Docker container using `docker exec -i`.
type DockerSender struct {
	cfg               DockerConfig
	mu                sync.Mutex
	detectedDisplay   string
	detectedDisplayAt time.Time
}

func (d *DockerSender) effectiveDisplay() string {
	if d.cfg.Display != "" {
		return d.cfg.Display
	}
	d.mu.Lock()
	disp := d.detectedDisplay
	if disp != "" && time.Since(d.detectedDisplayAt) > displayCacheTTL {
		d.detectedDisplay = ""
		d.detectedDisplayAt = time.Time{}
		disp = ""
	}
	d.mu.Unlock()
	return disp
}

func (d *DockerSender) cacheDisplay(disp string) {
	if d.cfg.Display != "" || disp == "" {
		return
	}
	d.mu.Lock()
	d.detectedDisplay = disp
	d.detectedDisplayAt = time.Now()
	d.mu.Unlock()
}

func (d *DockerSender) clearCachedDisplay() {
	if d.cfg.Display != "" {
		return
	}
	d.mu.Lock()
	d.detectedDisplay = ""
	d.detectedDisplayAt = time.Time{}
	d.mu.Unlock()
}

func NewDockerSender(cfg DockerConfig) (*DockerSender, error) {
	cfg.Container = strings.TrimSpace(cfg.Container)
	if cfg.Container == "" {
		return nil, errors.New("container name is required for --docker mode")
	}
	if !validDockerContainerRe.MatchString(cfg.Container) {
		return nil, fmt.Errorf("invalid docker container name %q", cfg.Container)
	}
	cfg.User = strings.TrimSpace(cfg.User)
	if strings.HasPrefix(cfg.User, "-") || strings.ContainsAny(cfg.User, "\r\n") {
		return nil, fmt.Errorf("invalid docker user %q", cfg.User)
	}
	if strings.TrimSpace(cfg.DockerBin) == "" {
		cfg.DockerBin = "docker"
	}
	return &DockerSender{cfg: cfg}, nil
}

func (d *DockerSender) Name() string {
	return fmt.Sprintf("docker:%s", d.cfg.Container)
}

func (d *DockerSender) execCommand(ctx context.Context, script string, stdinData []byte) (string, error) {
	var stdin io.Reader
	if stdinData != nil {
		stdin = bytes.NewReader(stdinData)
	}
	return d.execCommandReader(ctx, script, stdin)
}

func (d *DockerSender) execCommandReader(ctx context.Context, script string, stdin io.Reader) (string, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	runCtx, cancelRun := context.WithCancel(ctx)
	defer cancelRun()

	args := []string{"exec"}
	if stdin != nil {
		args = append(args, "-i")
	}
	if d.cfg.User != "" {
		args = append(args, "-u", d.cfg.User)
	}
	args = append(args, "--", d.cfg.Container, "sh", "-c", script)

	cmd := exec.CommandContext(runCtx, d.cfg.DockerBin, args...)
	if d.cfg.CleanDockerEnv {
		var env []string
		for _, kv := range os.Environ() {
			if strings.HasPrefix(kv, "DOCKER_HOST=") || strings.HasPrefix(kv, "DOCKER_CONTEXT=") {
				continue
			}
			env = append(env, kv)
		}
		cmd.Env = env
	}
	if stdin != nil {
		cmd.Stdin = stdin
	}
	stdout := newLimitedBuffer(MaxRemoteOutputBytes, cancelRun)
	stderr := newLimitedBuffer(MaxRemoteOutputBytes, cancelRun)
	cmd.Stdout = stdout
	cmd.Stderr = stderr

	err := cmd.Run()
	if stdout.Overflowed() || stderr.Overflowed() {
		return "", fmt.Errorf("docker exec failed: %w (> %d bytes)", ErrOutputOverflow, MaxRemoteOutputBytes)
	}
	if err != nil {
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		errMsg := strings.TrimSpace(stderr.String())
		if errMsg == "" {
			errMsg = err.Error()
		}
		return "", fmt.Errorf("docker exec failed: %s", errMsg)
	}
	return stdout.String(), nil
}

func (d *DockerSender) Check(ctx context.Context) (string, error) {
	disp, err := checkWithRunner(ctx, d.effectiveDisplay(), d.execCommand)
	if err != nil {
		d.clearCachedDisplay()
		return "", err
	}
	d.cacheDisplay(disp)
	return disp, nil
}

func (d *DockerSender) HasPNG(ctx context.Context, expectedSHA256 string) (string, bool, error) {
	disp, hit, err := hasPNGWithRunner(ctx, d.effectiveDisplay(), expectedSHA256, d.execCommand)
	if err != nil {
		d.clearCachedDisplay()
		return "", false, err
	}
	d.cacheDisplay(disp)
	return disp, hit, nil
}

func (d *DockerSender) PushPNG(ctx context.Context, pngData []byte) (PushResult, error) {
	return d.PushPNGWithSHA(ctx, pngData, "")
}

func (d *DockerSender) PushPNGWithSHA(ctx context.Context, pngData []byte, expectedSHA256 string) (PushResult, error) {
	res, err := pushPNGWithRunnerAndSHA(ctx, d.effectiveDisplay(), d.cfg.MaxBytes, pngData, expectedSHA256, d.execCommand)
	if err != nil {
		d.clearCachedDisplay()
		return PushResult{}, err
	}
	d.cacheDisplay(res.Display)
	return res, nil
}

func (d *DockerSender) CheckFiles(ctx context.Context, files []RemoteFileSpec, expectedURIListSHA256 string) (RemoteFilesStatus, error) {
	st, err := checkFilesWithRunner(ctx, d.effectiveDisplay(), files, expectedURIListSHA256, d.execCommand)
	if err != nil {
		d.clearCachedDisplay()
		return RemoteFilesStatus{}, err
	}
	d.cacheDisplay(st.Display)
	return st, nil
}

func (d *DockerSender) PushFile(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, data []byte) (FilePushResult, error) {
	effMax := maxFileBytes
	if effMax <= 0 {
		effMax = d.cfg.MaxFileBytes
	}
	return pushFileWithRunner(ctx, remoteDir, effMax, file, data, d.execCommand)
}

func (d *DockerSender) PushFileReader(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, r io.Reader) (FilePushResult, error) {
	effMax := maxFileBytes
	if effMax <= 0 {
		effMax = d.cfg.MaxFileBytes
	}
	return pushFileReaderWithRunner(ctx, remoteDir, effMax, file, r, d.execCommandReader)
}

func (d *DockerSender) PushFilesBatch(ctx context.Context, remoteDir string, maxFileBytes int64, uploads []BatchFileUpload) ([]FilePushResult, error) {
	effMax := maxFileBytes
	if effMax <= 0 {
		effMax = d.cfg.MaxFileBytes
	}
	return pushFilesBatchWithRunner(ctx, remoteDir, effMax, uploads, d.execCommandReader)
}

func (d *DockerSender) SetFilesClipboard(ctx context.Context, remotePaths []string, uriList []byte) (FilesClipboardResult, error) {
	res, err := setFilesClipboardWithRunner(ctx, d.effectiveDisplay(), remotePaths, uriList, d.execCommand)
	if err != nil {
		d.clearCachedDisplay()
		return FilesClipboardResult{}, err
	}
	d.cacheDisplay(res.Display)
	return res, nil
}

func (d *DockerSender) Close() error {
	return nil
}
