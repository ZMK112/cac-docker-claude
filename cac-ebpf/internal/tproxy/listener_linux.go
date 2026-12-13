//go:build linux

package tproxy

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

// InterceptMode selects how the listener extracts the original TCP destination.
type InterceptMode string

const (
	// InterceptTPROXY uses IP_TRANSPARENT sockets; original destination is conn.LocalAddr().
	InterceptTPROXY InterceptMode = "tproxy"
	// InterceptRedirect uses nftables/iptables REDIRECT; original destination is SO_ORIGINAL_DST.
	InterceptRedirect InterceptMode = "redirect"
	// InterceptDirect is for unit tests or explicit fixed-target smoke testing.
	InterceptDirect InterceptMode = "direct"
)

// ListenConfig configures the transparent TCP listener.
type ListenConfig struct {
	Address string
	Mode    InterceptMode
}

// Listen creates a TCP listener configured for TPROXY (IP_TRANSPARENT) or REDIRECT.
func Listen(ctx context.Context, cfg ListenConfig) (*net.TCPListener, error) {
	mode, err := ParseInterceptMode(string(cfg.Mode))
	if err != nil {
		return nil, err
	}
	cfg.Mode = mode
	lc := net.ListenConfig{
		Control: func(network, address string, c syscall.RawConn) error {
			var sockErr error
			if err := c.Control(func(fd uintptr) {
				if err := unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_REUSEADDR, 1); err != nil {
					sockErr = fmt.Errorf("SO_REUSEADDR: %w", err)
					return
				}
				if cfg.Mode == InterceptTPROXY {
					if err := unix.SetsockoptInt(int(fd), unix.SOL_IP, unix.IP_TRANSPARENT, 1); err != nil {
						sockErr = fmt.Errorf("IP_TRANSPARENT (requires CAP_NET_ADMIN): %w", err)
						return
					}
				}
			}); err != nil {
				return err
			}
			return sockErr
		},
	}
	ln, err := lc.Listen(ctx, "tcp4", cfg.Address)
	if err != nil {
		return nil, err
	}
	tcpLn, ok := ln.(*net.TCPListener)
	if !ok {
		_ = ln.Close()
		return nil, errors.New("expected *net.TCPListener")
	}
	return tcpLn, nil
}

// OriginalDst extracts the original IPv4 destination address for an accepted connection.
func OriginalDst(conn *net.TCPConn, mode InterceptMode) (netip.AddrPort, error) {
	switch mode {
	case InterceptTPROXY:
		tcpAddr, ok := conn.LocalAddr().(*net.TCPAddr)
		if !ok || tcpAddr == nil {
			return netip.AddrPort{}, errors.New("tproxy: missing local TCPAddr")
		}
		v4 := tcpAddr.IP.To4()
		if v4 == nil {
			return netip.AddrPort{}, fmt.Errorf("tproxy: non-IPv4 destination %v", tcpAddr.IP)
		}
		ip, ok := netip.AddrFromSlice(v4)
		if !ok {
			return netip.AddrPort{}, fmt.Errorf("tproxy: invalid IPv4 %v", tcpAddr.IP)
		}
		return netip.AddrPortFrom(ip, uint16(tcpAddr.Port)), nil

	case InterceptRedirect:
		return getOriginalDstIPv4(conn)

	default:
		return netip.AddrPort{}, fmt.Errorf("unsupported intercept mode %q for automatic OriginalDst", mode)
	}
}

const soOriginalDst = 80 // linux/netfilter_ipv4.h SO_ORIGINAL_DST

func getOriginalDstIPv4(conn *net.TCPConn) (netip.AddrPort, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return netip.AddrPort{}, err
	}
	var (
		ap      netip.AddrPort
		sockErr error
	)
	if err := raw.Control(func(fd uintptr) {
		var addr unix.RawSockaddrInet4
		size := uint32(unsafe.Sizeof(addr))
		_, _, errno := unix.Syscall6(
			unix.SYS_GETSOCKOPT,
			fd,
			uintptr(unix.SOL_IP),
			uintptr(soOriginalDst),
			uintptr(unsafe.Pointer(&addr)),
			uintptr(unsafe.Pointer(&size)),
			0,
		)
		if errno != 0 {
			sockErr = fmt.Errorf("getsockopt(SO_ORIGINAL_DST): %w", errno)
			return
		}
		if addr.Family != unix.AF_INET {
			sockErr = fmt.Errorf("SO_ORIGINAL_DST returned non-AF_INET family %d", addr.Family)
			return
		}
		var portBytes [2]byte
		binary.LittleEndian.PutUint16(portBytes[:], addr.Port)
		port := binary.BigEndian.Uint16(portBytes[:])
		ip := netip.AddrFrom4(addr.Addr)
		ap = netip.AddrPortFrom(ip, port)
	}); err != nil {
		return netip.AddrPort{}, err
	}
	if sockErr != nil {
		return netip.AddrPort{}, sockErr
	}
	return ap, nil
}
