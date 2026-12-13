//go:build darwin

package main

import (
	"fmt"
	"net"
	"os"

	"golang.org/x/sys/unix"
)

func verifyUnixPeerUID(c net.Conn) error {
	uc, ok := c.(*net.UnixConn)
	if !ok {
		return nil
	}
	raw, err := uc.SyscallConn()
	if err != nil {
		return fmt.Errorf("peer cred syscall conn: %w", err)
	}
	var (
		cred  *unix.Xucred
		opErr error
	)
	if err := raw.Control(func(fd uintptr) {
		cred, opErr = unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
	}); err != nil {
		return fmt.Errorf("peer cred control: %w", err)
	}
	if opErr != nil {
		return fmt.Errorf("getsockopt LOCAL_PEERCRED: %w", opErr)
	}
	if int(cred.Uid) != os.Geteuid() {
		return fmt.Errorf("unauthorized IPC peer uid %d", cred.Uid)
	}
	return nil
}
