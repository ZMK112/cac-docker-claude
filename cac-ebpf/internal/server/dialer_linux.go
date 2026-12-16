//go:build linux

package server

import (
	"fmt"
	"syscall"

	"golang.org/x/sys/unix"
)

func outboundSocketControl(mark uint32, iface string) func(network, address string, c syscall.RawConn) error {
	if mark == 0 && iface == "" {
		return nil
	}
	return func(_, _ string, c syscall.RawConn) error {
		var sockErr error
		ctrlErr := c.Control(func(fd uintptr) {
			if mark != 0 {
				if err := unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_MARK, int(mark)); err != nil {
					sockErr = fmt.Errorf("setsockopt SO_MARK=0x%x: %w", mark, err)
					return
				}
			}
			if iface != "" {
				if err := unix.SetsockoptString(int(fd), unix.SOL_SOCKET, unix.SO_BINDTODEVICE, iface); err != nil {
					sockErr = fmt.Errorf("setsockopt SO_BINDTODEVICE=%q: %w", iface, err)
					return
				}
			}
		})
		if ctrlErr != nil {
			return ctrlErr
		}
		return sockErr
	}
}
