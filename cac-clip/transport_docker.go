package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
)

// DockerConfig configures host-to-container transfers via `docker exec`.
type DockerConfig struct {
	Container      string
	User           string
	Display        string
	DockerBin      string
	CleanDockerEnv bool
	MaxBytes       int
}

// DockerSender runs xclip inside a local Docker container using `docker exec -i`.
type DockerSender struct {
	cfg DockerConfig
}

func NewDockerSender(cfg DockerConfig) (*DockerSender, error) {
	if strings.TrimSpace(cfg.Container) == "" {
		return nil, errors.New("container name is required for --docker mode")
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
	if strings.TrimSpace(d.cfg.User) != "" {
		args = append(args, "-u", d.cfg.User)
	}
	args = append(args, d.cfg.Container, "sh", "-c", script)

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
	script, err := BuildRemotePingScript(d.cfg.Display)
	if err != nil {
		return "", err
	}
	out, err := d.execCommand(ctx, script, nil)
	if err != nil {
		return "", err
	}
	return parseRemoteReadyLine(out)
}

func (d *DockerSender) PushPNG(ctx context.Context, pngData []byte) (PushResult, error) {
	if len(pngData) == 0 {
		return PushResult{}, ErrNoImage
	}
	expectedSHA := sha256Hex(pngData)
	maxBytes := d.cfg.MaxBytes
	if maxBytes <= 0 {
		maxBytes = MaxImageBytes
	}
	script, err := BuildRemotePushScript(d.cfg.Display, len(pngData), expectedSHA, maxBytes)
	if err != nil {
		return PushResult{}, err
	}
	out, err := d.execCommand(ctx, script, pngData)
	if err != nil {
		return PushResult{}, err
	}
	return parseRemoteOKLine(out, len(pngData), expectedSHA)
}

func (d *DockerSender) Close() error {
	return nil
}
