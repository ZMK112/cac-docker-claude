package server

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/netip"
	"sync"
	"time"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/config"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/metrics"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/policy"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/relay"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/socks5"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/tproxy"
)

// Options configures the transparent SOCKS5 forwarding server.
type Options struct {
	ListenAddr       string
	InterceptMode    tproxy.InterceptMode
	DirectTarget     netip.AddrPort // Used ONLY when InterceptMode == InterceptDirect (testing)
	Upstream         config.UpstreamSOCKS5
	UpstreamDNS      string // Optional explicit DNS server (host:port) for upstream hostname resolution
	DialTimeout      time.Duration
	HandshakeTimeout socks5.HandshakeTimeouts
	MaxSessions      int
	Guard            *policy.Guard
	Engine           relay.Engine
	Collector        *metrics.Collector
	StatusFile       string
	Logger           *log.Logger
}

// Server accepts intercepted TCP connections and forwards them via upstream SOCKS5.
type Server struct {
	opts      Options
	sem       chan struct{}
	dialer    *net.Dialer
	logger    *log.Logger
	wg        sync.WaitGroup
}

func New(opts Options) (*Server, error) {
	if opts.Engine == nil {
		return nil, errors.New("relay engine is required")
	}
	if opts.Guard == nil {
		return nil, errors.New("policy guard is required")
	}
	if err := opts.Upstream.Validate(); err != nil {
		return nil, err
	}
	if opts.MaxSessions <= 0 {
		opts.MaxSessions = 512
	}
	if opts.DialTimeout <= 0 {
		opts.DialTimeout = 5 * time.Second
	}
	logger := opts.Logger
	if logger == nil {
		logger = log.Default()
	}

	dialer := &net.Dialer{
		Timeout:   opts.DialTimeout,
		KeepAlive: 30 * time.Second,
	}
	if opts.UpstreamDNS != "" {
		dnsAddr := opts.UpstreamDNS
		dialer.Resolver = &net.Resolver{
			PreferGo: true,
			Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
				d := net.Dialer{Timeout: 3 * time.Second}
				return d.DialContext(ctx, network, dnsAddr)
			},
		}
	}

	return &Server{
		opts:   opts,
		sem:    make(chan struct{}, opts.MaxSessions),
		dialer: dialer,
		logger: logger,
	}, nil
}

// Serve runs the accept loop on ln until ctx is cancelled, then waits for active sessions to drain.
func (s *Server) Serve(ctx context.Context, ln *net.TCPListener) error {
	if s.opts.Collector != nil {
		s.opts.Collector.SetReady(true)
		_ = s.opts.Collector.WriteStatusFile(s.opts.StatusFile)
	}
	defer func() {
		if s.opts.Collector != nil {
			s.opts.Collector.SetReady(false)
			_ = s.opts.Collector.WriteStatusFile(s.opts.StatusFile)
		}
	}()

	stopAccept := context.AfterFunc(ctx, func() {
		_ = ln.Close()
	})
	defer stopAccept()

	var statusDone chan struct{}
	if s.opts.Collector != nil && s.opts.StatusFile != "" {
		statusDone = make(chan struct{})
		go func() {
			defer close(statusDone)
			ticker := time.NewTicker(2 * time.Second)
			defer ticker.Stop()
			for {
				select {
				case <-ctx.Done():
					return
				case <-ticker.C:
					_ = s.opts.Collector.WriteStatusFile(s.opts.StatusFile)
				}
			}
		}()
	}

	var acceptErr error
	for {
		conn, err := ln.AcceptTCP()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				break
			}
			acceptErr = err
			break
		}

		if s.opts.Collector != nil {
			s.opts.Collector.TotalAccepted.Add(1)
		}

		// Fast-reject above configured session budget so existing sessions stay healthy.
		select {
		case s.sem <- struct{}{}:
		default:
			if s.opts.Collector != nil {
				s.opts.Collector.TotalRejectedLimit.Add(1)
			}
			_ = conn.Close()
			continue
		}

		s.wg.Add(1)
		go func(c *net.TCPConn) {
			defer s.wg.Done()
			defer func() { <-s.sem }()
			s.handleConn(ctx, c)
		}(conn)
	}

	s.wg.Wait()
	if statusDone != nil {
		<-statusDone
	}
	return acceptErr
}

func (s *Server) handleConn(ctx context.Context, client *net.TCPConn) {
	defer client.Close()
	_ = client.SetNoDelay(true)

	var (
		dst netip.AddrPort
		err error
	)
	if s.opts.InterceptMode == tproxy.InterceptDirect {
		dst = s.opts.DirectTarget
	} else {
		dst, err = tproxy.OriginalDst(client, s.opts.InterceptMode)
		if err != nil {
			s.logger.Printf("extract original dst failed: %v", err)
			return
		}
	}

	if reason, ok := s.opts.Guard.Check(dst); !ok {
		if s.opts.Collector != nil {
			s.opts.Collector.IncRejectReason(string(reason))
		}
		return
	}

	if s.opts.Collector != nil {
		s.opts.Collector.ActiveSessions.Add(1)
		defer s.opts.Collector.ActiveSessions.Add(-1)
	}

	rawUp, err := s.dialer.DialContext(ctx, "tcp4", s.opts.Upstream.Address())
	if err != nil {
		if s.opts.Collector != nil {
			s.opts.Collector.TotalHandshakeErrors.Add(1)
		}
		return
	}
	upstream, ok := rawUp.(*net.TCPConn)
	if !ok {
		_ = rawUp.Close()
		if s.opts.Collector != nil {
			s.opts.Collector.TotalHandshakeErrors.Add(1)
		}
		return
	}
	defer upstream.Close()
	_ = upstream.SetNoDelay(true)

	hsRes, err := socks5.Handshake(ctx, upstream, s.opts.Upstream, dst, s.opts.HandshakeTimeout)
	if err != nil {
		if s.opts.Collector != nil {
			s.opts.Collector.TotalHandshakeErrors.Add(1)
		}
		return
	}

	_ = s.opts.Engine.Relay(ctx, client, upstream, hsRes.TrailingBytes)
	if s.opts.Collector != nil {
		s.opts.Collector.TotalCompleted.Add(1)
	}
}

// ResolveUpstreamEndpoints resolves the upstream SOCKS5 host into IPv4 AddrPorts
// for the anti-loop policy guard.
func ResolveUpstreamEndpoints(ctx context.Context, upstream config.UpstreamSOCKS5, dnsServer string) ([]netip.AddrPort, error) {
	if ip, err := netip.ParseAddr(upstream.Host); err == nil {
		return []netip.AddrPort{netip.AddrPortFrom(ip.Unmap(), uint16(upstream.Port))}, nil
	}
	resolver := net.DefaultResolver
	if dnsServer != "" {
		resolver = &net.Resolver{
			PreferGo: true,
			Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
				d := net.Dialer{Timeout: 3 * time.Second}
				return d.DialContext(ctx, network, dnsServer)
			},
		}
	}
	ips, err := resolver.LookupIP(ctx, "ip4", upstream.Host)
	if err != nil {
		return nil, fmt.Errorf("resolve upstream host %q: %w", upstream.Host, err)
	}
	out := make([]netip.AddrPort, 0, len(ips))
	for _, ip := range ips {
		if v4 := ip.To4(); v4 != nil {
			if addr, ok := netip.AddrFromSlice(v4); ok {
				out = append(out, netip.AddrPortFrom(addr, uint16(upstream.Port)))
			}
		}
	}
	return out, nil
}
