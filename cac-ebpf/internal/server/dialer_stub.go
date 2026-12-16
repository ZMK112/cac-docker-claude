//go:build !linux

package server

import (
	"fmt"
	"syscall"
)

func outboundSocketControl(mark uint32, iface string) func(network, address string, c syscall.RawConn) error {
	if mark == 0 && iface == "" {
		return nil
	}
	return func(_, _ string, _ syscall.RawConn) error {
		return fmt.Errorf("outbound SO_MARK/SO_BINDTODEVICE is only supported on Linux")
	}
}
