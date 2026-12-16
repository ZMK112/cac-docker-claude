package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"strings"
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

// DockerSender runs xclip inside a local Docker container using `docker exec -i`.
type DockerSender struct {
	cfg DockerConfig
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
	if ctx == nil {
		ctx = context.Background()
	}
	runCtx, cancelRun := context.WithCancel(ctx)
	defer cancelRun()

	args := []string{"exec"}
	if stdinData != nil {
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
	if stdinData != nil {
		cmd.Stdin = bytes.NewReader(stdinData)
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
	return checkWithRunner(ctx, d.cfg.Display, d.execCommand)
}

func (d *DockerSender) HasPNG(ctx context.Context, expectedSHA256 string) (string, bool, error) {
	return hasPNGWithRunner(ctx, d.cfg.Display, expectedSHA256, d.execCommand)
}

func (d *DockerSender) PushPNG(ctx context.Context, pngData []byte) (PushResult, error) {
	return pushPNGWithRunner(ctx, d.cfg.Display, d.cfg.MaxBytes, pngData, d.execCommand)
}

func (d *DockerSender) CheckFiles(ctx context.Context, files []RemoteFileSpec, expectedURIListSHA256 string) (RemoteFilesStatus, error) {
	return checkFilesWithRunner(ctx, d.cfg.Display, files, expectedURIListSHA256, d.execCommand)
}

func (d *DockerSender) PushFile(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, data []byte) (FilePushResult, error) {
	effMax := maxFileBytes
	if effMax <= 0 {
		effMax = d.cfg.MaxFileBytes
	}
	return pushFileWithRunner(ctx, remoteDir, effMax, file, data, d.execCommand)
}

func (d *DockerSender) SetFilesClipboard(ctx context.Context, remotePaths []string, uriList []byte) (FilesClipboardResult, error) {
	return setFilesClipboardWithRunner(ctx, d.cfg.Display, remotePaths, uriList, d.execCommand)
}

func (d *DockerSender) Close() error {
	return nil
}
