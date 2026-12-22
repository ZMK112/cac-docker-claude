//go:build !linux

package relay

import (
	"context"
	"errors"
	"net"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/metrics"
)

type KernelSupportResult struct {
	Supported bool   `json:"supported"`
	Kernel    string `json:"kernel"`
	Detail    string `json:"detail"`
}

func ProbeKernelSockmap() KernelSupportResult {
	return KernelSupportResult{
		Supported: false,
		Kernel:    "non-linux",
		Detail:    "eBPF sockmap is only supported on Linux >= 5.13",
	}
}

type SockmapEngine struct{}

func NewSockmapEngine(_ *metrics.Collector) (*SockmapEngine, error) {
	return nil, errors.New("eBPF sockmap is only supported on Linux")
}

func NewSockmapEngineWithCapacity(_ *metrics.Collector, _ int) (*SockmapEngine, error) {
	return nil, errors.New("eBPF sockmap is only supported on Linux")
}

func (e *SockmapEngine) Mode() Mode   { return ModeSockmap }
func (e *SockmapEngine) Close() error { return nil }
func (e *SockmapEngine) Relay(_ context.Context, _, _ *net.TCPConn, _ []byte) error {
	return errors.New("eBPF sockmap is only supported on Linux")
}
