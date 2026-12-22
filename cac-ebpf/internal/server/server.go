package server

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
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
	InterceptMode    tproxy.InterceptMode
	DirectTarget     netip.AddrPort // Used ONLY when InterceptMode == InterceptDirect (testing)
	Upstream          config.UpstreamSOCKS5
	UpstreamDNS       string // Optional explicit DNS server (host or host:port; bare IP defaults to :53)
	OutboundMark      uint32 // Optional Linux SO_MARK applied to outbound upstream & DNS sockets (anti-loop)
	OutboundInterface string // Optional Linux SO_BINDTODEVICE applied to outbound upstream & DNS sockets
	DialTimeout       time.Duration
	HandshakeTimeout socks5.HandshakeTimeouts
	MaxSessions      int
	Guard            *policy.Guard
	Engine           relay.Engine
	Collector             *metrics.Collector
	StatusFile            string
	StatusRefreshInterval time.Duration
	StatusLogInterval     time.Duration
	Logger                *log.Logger
}

type statusFileReporter struct {
	mu            sync.Mutex
	path          string
	collector     *metrics.Collector
	logger        *log.Logger
	logInterval   time.Duration
	failing       bool
	lastErr       string
	lastLogTime   time.Time
	suppressed    int
	hasWritten    bool
	lastWriteTime time.Time
	lastSnap      metrics.Snapshot
}

func newStatusFileReporter(collector *metrics.Collector, path string, logger *log.Logger, logInterval time.Duration) *statusFileReporter {
	if logInterval <= 0 {
		logInterval = 30 * time.Second
	}
	return &statusFileReporter{
		path:        path,
		collector:   collector,
		logger:      logger,
		logInterval: logInterval,
	}
}

func snapshotCountersEqual(a, b metrics.Snapshot) bool {
	if a.Ready != b.Ready ||
		a.EffectiveMode != b.EffectiveMode ||
		a.FallbackReason != b.FallbackReason ||
		a.ActiveSessions != b.ActiveSessions ||
		a.TotalAccepted != b.TotalAccepted ||
		a.TotalRejectedPolicy != b.TotalRejectedPolicy ||
		a.TotalRejectedLimit != b.TotalRejectedLimit ||
		a.TotalHandshakeErrors != b.TotalHandshakeErrors ||
		a.TotalRelayErrors != b.TotalRelayErrors ||
		a.TotalCompleted != b.TotalCompleted ||
		a.BytesCopy != b.BytesCopy ||
		a.BytesSplice != b.BytesSplice ||
		a.BytesSockmap != b.BytesSockmap ||
		a.SockmapAttached != b.SockmapAttached ||
		a.SockmapFallbackPreQ != b.SockmapFallbackPreQ ||
		a.SockmapFallbackRace != b.SockmapFallbackRace ||
		a.SockmapFallbackErr != b.SockmapFallbackErr ||
		a.SockmapRedirectErr != b.SockmapRedirectErr ||
		len(a.RejectReasons) != len(b.RejectReasons) {
		return false
	}
	for k, v := range a.RejectReasons {
		if b.RejectReasons[k] != v {
			return false
		}
	}
	return true
}

func (r *statusFileReporter) write(shutdown bool) {
	if r == nil || r.collector == nil || r.path == "" {
		return
	}
	snap := r.collector.Snapshot()
	now := time.Now()

	// Keep idle heartbeat well below the 10s CheckStatusFreshness ceiling so scheduling
	// or filesystem jitter cannot trigger false stale-status alarms.
	const idleHeartbeat = 5 * time.Second
	r.mu.Lock()
	if !shutdown && !r.failing && r.hasWritten &&
		now.Sub(r.lastWriteTime) < idleHeartbeat &&
		snapshotCountersEqual(snap, r.lastSnap) {
		r.mu.Unlock()
		return
	}
	r.mu.Unlock()

	err := r.collector.WriteSnapshotFile(r.path, snap)

	r.mu.Lock()
	defer r.mu.Unlock()

	if shutdown {
		if err != nil {
			r.logger.Printf("WARN failed to write shutdown status file (%s): %v", r.path, err)
			return
		}
		r.hasWritten = true
		r.lastWriteTime = now
		r.lastSnap = snap
		if r.failing {
			r.logger.Printf("INFO status file write recovered on shutdown (%s, suppressed_errors=%d)", r.path, r.suppressed)
			r.failing = false
			r.lastErr = ""
			r.suppressed = 0
		}
		return
	}

	if err != nil {
		errText := err.Error()
		if !r.failing {
			r.logger.Printf("WARN status file write failed (%s): %v", r.path, err)
			r.failing = true
			r.lastErr = errText
			r.lastLogTime = now
			r.suppressed = 0
		} else if errText != r.lastErr || now.Sub(r.lastLogTime) >= r.logInterval {
			r.logger.Printf("WARN status file write still failing (%s, suppressed=%d): %v", r.path, r.suppressed, err)
			r.lastErr = errText
			r.lastLogTime = now
			r.suppressed = 0
		} else {
			r.suppressed++
		}
		return
	}

	r.hasWritten = true
	r.lastWriteTime = now
	r.lastSnap = snap
	if r.failing {
		r.logger.Printf("INFO status file write recovered (%s, suppressed_errors=%d)", r.path, r.suppressed)
		r.failing = false
		r.lastErr = ""
		r.suppressed = 0
	}
}

const (
	upstreamDNSCacheTTL = 30 * time.Second
	serveCtxShardCount  = 16
)

// Server accepts intercepted TCP connections and forwards them via upstream SOCKS5.
type Server struct {
	opts          Options
	maxSessions   int64
	activeSlots   atomic.Int64
	dialer        *net.Dialer
	upstreamAddr  string
	upstreamIsIP  bool
	upstreamPort  string
	dnsMu         sync.Mutex
	cachedUpAddr  string
	cachedUpUntil time.Time
	localIPsMu    sync.Mutex
	cachedLocIPs  []netip.Addr
	cachedLocAt   time.Time
	logger        *log.Logger
	wg            sync.WaitGroup
}

// NormalizeDNSServer validates an optional explicit DNS server specification,
// defaulting bare IPs (e.g. "127.0.0.11") to port 53 while rejecting invalid host:port strings.
func NormalizeDNSServer(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", nil
	}
	if ip, err := netip.ParseAddr(s); err == nil {
		return net.JoinHostPort(ip.Unmap().String(), "53"), nil
	}
	host, portStr, err := net.SplitHostPort(s)
	if err != nil {
		return "", fmt.Errorf("invalid dns-server %q (expected host:port or bare IP): %w", raw, err)
	}
	if strings.TrimSpace(host) == "" {
		return "", fmt.Errorf("invalid dns-server %q: empty host", raw)
	}
	p, err := strconv.Atoi(portStr)
	if err != nil || p < 1 || p > 65535 {
		return "", fmt.Errorf("invalid dns-server %q: invalid port %q", raw, portStr)
	}
	return net.JoinHostPort(host, strconv.Itoa(p)), nil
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
	normDNS, err := NormalizeDNSServer(opts.UpstreamDNS)
	if err != nil {
		return nil, err
	}
	opts.UpstreamDNS = normDNS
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

	sockCtrl := outboundSocketControl(opts.OutboundMark, opts.OutboundInterface)
	dialer := &net.Dialer{
		Timeout:   opts.DialTimeout,
		KeepAlive: 30 * time.Second,
		Control:   sockCtrl,
	}
	if opts.UpstreamDNS != "" || sockCtrl != nil {
		dnsAddr := opts.UpstreamDNS
		dialer.Resolver = &net.Resolver{
			PreferGo: true,
			Dial: func(ctx context.Context, network, address string) (net.Conn, error) {
				target := address
				if dnsAddr != "" {
					target = dnsAddr
				}
				d := net.Dialer{
					Timeout: 3 * time.Second,
					Control: sockCtrl,
				}
				return d.DialContext(ctx, network, target)
			},
		}
	}

	_, isIPLiteral := netip.ParseAddr(opts.Upstream.Host)
	return &Server{
		opts:         opts,
		maxSessions:  int64(opts.MaxSessions),
		dialer:       dialer,
		upstreamAddr: opts.Upstream.Address(),
		upstreamIsIP: isIPLiteral == nil,
		upstreamPort: strconv.Itoa(opts.Upstream.Port),
		logger:       logger,
	}, nil
}

func (s *Server) tryAcquireSlot() bool {
	for {
		cur := s.activeSlots.Load()
		if cur >= s.maxSessions {
			return false
		}
		if s.activeSlots.CompareAndSwap(cur, cur+1) {
			return true
		}
	}
}

func (s *Server) releaseSlot() {
	s.activeSlots.Add(-1)
}

func (s *Server) dialUpstream(ctx context.Context) (net.Conn, error) {
	if s.upstreamIsIP {
		return s.dialer.DialContext(ctx, "tcp4", s.upstreamAddr)
	}
	// Enforce one overall DialTimeout ceiling across cached-IP attempt, DNS resolution,
	// and all resolved IPv4 candidate dials so multi-A-record failures never multiply timeout.
	dialCtx := ctx
	var cancel context.CancelFunc
	if s.opts.DialTimeout > 0 {
		dialCtx, cancel = context.WithTimeout(ctx, s.opts.DialTimeout)
		defer cancel()
	}

	now := time.Now()
	s.dnsMu.Lock()
	cached := s.cachedUpAddr
	fresh := cached != "" && now.Before(s.cachedUpUntil)
	s.dnsMu.Unlock()

	failedCached := ""
	if fresh {
		conn, err := s.dialer.DialContext(dialCtx, "tcp4", cached)
		if err == nil {
			return conn, nil
		}
		if dialCtx.Err() != nil {
			return nil, err
		}
		failedCached = cached
		// Invalidate stale cached IP and fall through to fresh resolution.
		s.dnsMu.Lock()
		if s.cachedUpAddr == cached {
			s.cachedUpAddr = ""
			s.cachedUpUntil = time.Time{}
		}
		s.dnsMu.Unlock()
	}

	resolver := s.dialer.Resolver
	if resolver == nil {
		resolver = net.DefaultResolver
	}
	ips, err := resolver.LookupIP(dialCtx, "ip4", s.opts.Upstream.Host)
	if err == nil && len(ips) > 0 {
		candidates := make([]string, 0, len(ips))
		for _, ip := range ips {
			if v4 := ip.To4(); v4 != nil {
				addr := net.JoinHostPort(v4.String(), s.upstreamPort)
				if addr == failedCached {
					continue
				}
				candidates = append(candidates, addr)
			}
		}
		var lastErr error
		for i, resolvedAddr := range candidates {
			attemptCtx := dialCtx
			var attemptCancel context.CancelFunc
			if dl, ok := dialCtx.Deadline(); ok {
				rem := time.Until(dl)
				if rem <= 0 {
					return nil, dialCtx.Err()
				}
				left := len(candidates) - i
				if left > 1 {
					per := rem / time.Duration(left)
					if per < 250*time.Millisecond && rem >= 250*time.Millisecond {
						per = 250 * time.Millisecond
					}
					attemptCtx, attemptCancel = context.WithTimeout(dialCtx, per)
				}
			}
			conn, derr := s.dialer.DialContext(attemptCtx, "tcp4", resolvedAddr)
			if attemptCancel != nil {
				attemptCancel()
			}
			if derr == nil {
				s.dnsMu.Lock()
				s.cachedUpAddr = resolvedAddr
				s.cachedUpUntil = time.Now().Add(upstreamDNSCacheTTL)
				s.dnsMu.Unlock()
				return conn, nil
			}
			lastErr = derr
			if dialCtx.Err() != nil {
				return nil, lastErr
			}
		}
		if lastErr != nil {
			return nil, lastErr
		}
		if failedCached != "" {
			return nil, fmt.Errorf("upstream %s failed on cached address %s with no alternate IPv4 records", s.opts.Upstream.Host, failedCached)
		}
	}
	if dialCtx.Err() != nil {
		return nil, dialCtx.Err()
	}
	return s.dialer.DialContext(dialCtx, "tcp4", s.upstreamAddr)
}

func (s *Server) isLocalIPv4(ip netip.Addr) bool {
	// Fast positive hit against startup gateway IPs, but always fall through to the
	// 30-second dynamic interface cache on misses so post-startup IPs are caught.
	if s.opts.Guard != nil && s.opts.Guard.IsGatewayIP(ip) {
		return true
	}
	now := time.Now()
	s.localIPsMu.Lock()
	ips := s.cachedLocIPs
	if len(ips) == 0 || now.Sub(s.cachedLocAt) > 30*time.Second {
		if fresh, err := policy.DiscoverLocalIPv4s(); err == nil {
			ips = fresh
			s.cachedLocIPs = fresh
			s.cachedLocAt = now
		}
	}
	s.localIPsMu.Unlock()
	for _, lip := range ips {
		if lip == ip {
			return true
		}
	}
	return false
}

// Serve runs the accept loop on ln until ctx is cancelled, then waits for active sessions to drain.
func (s *Server) Serve(ctx context.Context, ln *net.TCPListener) error {
	statusReporter := newStatusFileReporter(s.opts.Collector, s.opts.StatusFile, s.logger, s.opts.StatusLogInterval)
	if s.opts.Collector != nil {
		s.opts.Collector.SetReady(true)
		statusReporter.write(false)
	}
	defer func() {
		if s.opts.Collector != nil {
			s.opts.Collector.SetReady(false)
			statusReporter.write(true)
		}
	}()

	serveCtx, cancelServe := context.WithCancel(ctx)
	defer cancelServe()

	// Shard derived session contexts to eliminate single-mutex contention in
	// context.AfterFunc across hundreds of concurrent handshakes/relays.
	var serveShards [serveCtxShardCount]context.Context
	for i := range serveShards {
		var cancelShard context.CancelFunc
		serveShards[i], cancelShard = context.WithCancel(serveCtx)
		defer cancelShard()
	}
	var connSeq uint64

	stopAccept := context.AfterFunc(serveCtx, func() {
		_ = ln.Close()
	})
	defer stopAccept()

	var statusDone chan struct{}
	if s.opts.Collector != nil && s.opts.StatusFile != "" {
		refreshInterval := s.opts.StatusRefreshInterval
		if refreshInterval <= 0 {
			refreshInterval = 2 * time.Second
		}
		statusDone = make(chan struct{})
		go func() {
			defer close(statusDone)
			ticker := time.NewTicker(refreshInterval)
			defer ticker.Stop()
			for {
				select {
				case <-serveCtx.Done():
					return
				case <-ticker.C:
					statusReporter.write(false)
				}
			}
		}()
	}

	var (
		acceptErr    error
		backoff      = 10 * time.Millisecond
		listenerAddr netip.AddrPort
	)
	if ap, err := netip.ParseAddrPort(ln.Addr().String()); err == nil {
		listenerAddr = netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port())
	}

	for {
		conn, err := ln.AcceptTCP()
		if err != nil {
			if serveCtx.Err() != nil || errors.Is(err, net.ErrClosed) {
				break
			}
			if isTransientAcceptErr(err) {
				timer := time.NewTimer(backoff)
				select {
				case <-serveCtx.Done():
					timer.Stop()
					break
				case <-timer.C:
				}
				if serveCtx.Err() != nil {
					break
				}
				if backoff < 200*time.Millisecond {
					backoff *= 2
				}
				continue
			}
			acceptErr = err
			break
		}
		backoff = 10 * time.Millisecond

		if s.opts.Collector != nil {
			s.opts.Collector.TotalAccepted.Add(1)
		}

		// Fast-reject above configured session budget so existing sessions stay healthy.
		if !s.tryAcquireSlot() {
			if s.opts.Collector != nil {
				s.opts.Collector.TotalRejectedLimit.Add(1)
			}
			_ = conn.Close()
			continue
		}

		shardCtx := serveShards[connSeq&(serveCtxShardCount-1)]
		connSeq++
		s.wg.Add(1)
		go func(c *net.TCPConn, cctx context.Context) {
			defer s.wg.Done()
			defer s.releaseSlot()
			s.handleConn(cctx, c, listenerAddr)
		}(conn, shardCtx)
	}

	// Cancel derived context before waiting so active sessions and the status writer
	// cannot deadlock when AcceptTCP exits with a non-context error.
	cancelServe()
	s.wg.Wait()
	if statusDone != nil {
		<-statusDone
	}
	return acceptErr
}

func isTransientAcceptErr(err error) bool {
	return errors.Is(err, syscall.EMFILE) ||
		errors.Is(err, syscall.ENFILE) ||
		errors.Is(err, syscall.ECONNABORTED) ||
		errors.Is(err, syscall.EAGAIN)
}

func (s *Server) handleConn(ctx context.Context, client *net.TCPConn, listenerAddr netip.AddrPort) {
	defer client.Close()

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

	rawUp, err := s.dialUpstream(ctx)
	if err != nil {
		s.logger.Printf("upstream dial failed (%s): %v", s.upstreamAddr, err)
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

	// Live post-dial anti-loop guard: catches upstream DNS rotation or startup DNS
	// resolution failure by checking the actual connected upstream peer against dst
	// and our own listener socket (including wildcard 0.0.0.0 / :: binds).
	if upTCP, ok := upstream.RemoteAddr().(*net.TCPAddr); ok {
		if upIP, ok := netip.AddrFromSlice(upTCP.IP); ok {
			upNormIP := upIP.Unmap()
			upAP := netip.AddrPortFrom(upNormIP, uint16(upTCP.Port))
			dstNorm := netip.AddrPortFrom(dst.Addr().Unmap(), dst.Port())
			hitsListener := false
			if listenerAddr.IsValid() {
				if upAP == listenerAddr {
					hitsListener = true
				} else if listenerAddr.Addr().IsUnspecified() && upAP.Port() == listenerAddr.Port() {
					if upNormIP.IsLoopback() || s.isLocalIPv4(upNormIP) {
						hitsListener = true
					}
				}
			}
			if upAP == dstNorm || hitsListener {
				if s.opts.Collector != nil {
					s.opts.Collector.IncRejectReason(string(policy.RejectUpstreamLoop))
				}
				return
			}
		}
	}

	hsRes, err := socks5.HandshakeFast(ctx, upstream, s.opts.Upstream, dst, s.opts.HandshakeTimeout)
	if err != nil {
		if s.opts.Collector != nil {
			s.opts.Collector.TotalHandshakeErrors.Add(1)
		}
		return
	}

	relayErr := s.opts.Engine.Relay(ctx, client, upstream, hsRes.TrailingBytes)
	if s.opts.Collector != nil {
		if relayErr != nil {
			s.opts.Collector.TotalRelayErrors.Add(1)
		} else {
			s.opts.Collector.TotalCompleted.Add(1)
		}
	}
}

// ResolveUpstreamEndpoints resolves the upstream SOCKS5 host into IPv4 AddrPorts
// for the anti-loop policy guard.
func ResolveUpstreamEndpoints(ctx context.Context, upstream config.UpstreamSOCKS5, dnsServer string) ([]netip.AddrPort, error) {
	return ResolveUpstreamEndpointsWithOutbound(ctx, upstream, dnsServer, 0, "")
}

// ResolveUpstreamEndpointsWithOutbound resolves the upstream SOCKS5 host into IPv4 AddrPorts
// while applying optional outbound SO_MARK / SO_BINDTODEVICE anti-loop controls to DNS lookups.
func ResolveUpstreamEndpointsWithOutbound(
	ctx context.Context,
	upstream config.UpstreamSOCKS5,
	dnsServer string,
	outboundMark uint32,
	outboundIface string,
) ([]netip.AddrPort, error) {
	if ip, err := netip.ParseAddr(upstream.Host); err == nil {
		return []netip.AddrPort{netip.AddrPortFrom(ip.Unmap(), uint16(upstream.Port))}, nil
	}
	normDNS, err := NormalizeDNSServer(dnsServer)
	if err != nil {
		return nil, err
	}
	sockCtrl := outboundSocketControl(outboundMark, outboundIface)
	resolver := net.DefaultResolver
	if normDNS != "" || sockCtrl != nil {
		resolver = &net.Resolver{
			PreferGo: true,
			Dial: func(ctx context.Context, network, address string) (net.Conn, error) {
				target := address
				if normDNS != "" {
					target = normDNS
				}
				d := net.Dialer{
					Timeout: 3 * time.Second,
					Control: sockCtrl,
				}
				return d.DialContext(ctx, network, target)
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

func isLoopbackDialAddress(address string) bool {
	host := strings.TrimSpace(address)
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	ip, err := netip.ParseAddr(strings.Trim(host, "[]"))
	if err != nil {
		return false
	}
	return ip.Unmap().IsLoopback()
}
