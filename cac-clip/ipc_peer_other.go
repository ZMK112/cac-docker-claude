//go:build !linux && !darwin

package main

import "net"

func verifyUnixPeerUID(_ net.Conn) error {
	return nil
}
