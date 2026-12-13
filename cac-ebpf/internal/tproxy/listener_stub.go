//go:build !linux

package tproxy

import (
	"context"
	"errors"
	"net"
	"net/netip"
)

type InterceptMode string

const (
	InterceptTPROXY   InterceptMode = "tproxy"
	InterceptRedirect InterceptMode = "redirect"
	InterceptDirect   InterceptMode = "direct"
)

type ListenConfig struct {
	Address string
	Mode    InterceptMode
}

func Listen(ctx context.Context, cfg ListenConfig) (*net.TCPListener, error) {
	return nil, errors.New("transparent listener is only supported on Linux")
}

func OriginalDst(conn *net.TCPConn, mode InterceptMode) (netip.AddrPort, error) {
	return netip.AddrPort{}, errors.New("OriginalDst is only supported on Linux")
}
