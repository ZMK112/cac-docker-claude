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
	return func(_, address string, c syscall.RawConn) error {
		// Never bind loopback destinations (e.g. Docker 127.0.0.11:53 or systemd-resolved
		// 127.0.0.53:53) to an external NIC via SO_BINDTODEVICE, which fails with ENETUNREACH.
		bindIface := iface
		if bindIface != "" && isLoopbackDialAddress(address) {
			bindIface = ""
		}
		if mark == 0 && bindIface == "" {
			return nil
		}
		var sockErr error
		ctrlErr := c.Control(func(fd uintptr) {
			if mark != 0 {
				if err := unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_MARK, int(mark)); err != nil {
					sockErr = fmt.Errorf("setsockopt SO_MARK=0x%x: %w", mark, err)
					return
				}
			}
			if bindIface != "" {
				if err := unix.SetsockoptString(int(fd), unix.SOL_SOCKET, unix.SO_BINDTODEVICE, bindIface); err != nil {
					sockErr = fmt.Errorf("setsockopt SO_BINDTODEVICE=%q: %w", bindIface, err)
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
