//go:build linux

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
		ucred *unix.Ucred
		opErr error
	)
	if err := raw.Control(func(fd uintptr) {
		ucred, opErr = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	}); err != nil {
		return fmt.Errorf("peer cred control: %w", err)
	}
	if opErr != nil {
		return fmt.Errorf("getsockopt SO_PEERCRED: %w", opErr)
	}
	if int(ucred.Uid) != os.Geteuid() {
		return fmt.Errorf("unauthorized IPC peer uid %d", ucred.Uid)
	}
	return nil
}
