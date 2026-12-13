package policy

import (
	"fmt"
	"net"
	"net/netip"
	"strings"
)

// RejectReason categorizes why a TPROXY destination was refused.
type RejectReason string

const (
	RejectInvalidAddr     RejectReason = "invalid_addr"
	RejectIPv6Unsupported RejectReason = "ipv6_unsupported"
	RejectLoopback        RejectReason = "loopback"
	RejectUnspecified     RejectReason = "unspecified"
	RejectMulticast       RejectReason = "multicast"
	RejectBroadcast       RejectReason = "broadcast"
	RejectLinkLocal       RejectReason = "link_local_metadata"
	RejectGatewaySelf     RejectReason = "gateway_self"
	RejectUpstreamLoop    RejectReason = "upstream_proxy_loop"
	RejectPrivateDisallowed RejectReason = "private_disallowed"
)

// GuardConfig configures the mandatory TPROXY destination deny-list and anti-loop gate.
// Mirrors docs/design/SOCKS5_GATEWAY_PERFORMANCE.md §2.2 and docker/lib/singbox.py.
type GuardConfig struct {
	// GatewayIPs are all IPv4 addresses owned by the gateway container
	// (e.g., CAC_GATEWAY_IP, CAC_DIND_GATEWAY_IP, WAN IP).
	GatewayIPs []netip.Addr
	// ListenPort is the TPROXY listener port; combined with GatewayIPs prevents self-loop.
	ListenPort uint16
	// UpstreamAddrs are resolved IP:Port endpoints of the upstream SOCKS5 proxy
	// (preventing proxy-to-self forwarding loops / FD+CPU DoS).
	UpstreamAddrs []netip.AddrPort
	// AllowPrivateCIDRs are explicitly allowed RFC1918/private CIDRs (e.g., CAC_ALLOW_LAN_CIDRS).
	// Link-local 169.254.0.0/16, loopback, unspecified, multicast, broadcast, gateway self,
	// and upstream proxy endpoints are ALWAYS denied regardless of AllowPrivateCIDRs.
	AllowPrivateCIDRs []netip.Prefix
	// AllowLoopbackForTest permits 127.0.0.0/8 targets ONLY in isolated unit tests.
	AllowLoopbackForTest bool
}

// Guard validates every accepted TPROXY original destination before dialing upstream.
type Guard struct {
	gatewayIPs       map[netip.Addr]struct{}
	listenPort       uint16
	upstreamAddrs    map[netip.AddrPort]struct{}
	allowPrivate     []netip.Prefix
	allowLoopback    bool
	privateNetworks  []netip.Prefix
	zeroNet          netip.Prefix
	linkLocalNet     netip.Prefix
	cgnatNet         netip.Prefix
	broadcastIP      netip.Addr
}

// NewGuard builds an immutable target policy guard.
func NewGuard(cfg GuardConfig) *Guard {
	gw := make(map[netip.Addr]struct{}, len(cfg.GatewayIPs))
	for _, ip := range cfg.GatewayIPs {
		if ip.IsValid() {
			gw[ip.Unmap()] = struct{}{}
		}
	}
	up := make(map[netip.AddrPort]struct{}, len(cfg.UpstreamAddrs))
	for _, ap := range cfg.UpstreamAddrs {
		if ap.IsValid() {
			up[netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port())] = struct{}{}
		}
	}
	return &Guard{
		gatewayIPs:    gw,
		listenPort:    cfg.ListenPort,
		upstreamAddrs: up,
		allowPrivate:  append([]netip.Prefix(nil), cfg.AllowPrivateCIDRs...),
		allowLoopback: cfg.AllowLoopbackForTest,
		privateNetworks: []netip.Prefix{
			netip.MustParsePrefix("10.0.0.0/8"),
			netip.MustParsePrefix("172.16.0.0/12"),
			netip.MustParsePrefix("192.168.0.0/16"),
		},
		zeroNet:      netip.MustParsePrefix("0.0.0.0/8"),
		linkLocalNet: netip.MustParsePrefix("169.254.0.0/16"),
		cgnatNet:     netip.MustParsePrefix("100.64.0.0/10"),
		broadcastIP:  netip.MustParseAddr("255.255.255.255"),
	}
}

// DiscoverLocalIPv4s collects all non-loopback IPv4 addresses on local interfaces
// so the gateway automatically blocks connections targeting any of its own NICs.
func DiscoverLocalIPv4s() ([]netip.Addr, error) {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return nil, err
	}
	var out []netip.Addr
	for _, a := range addrs {
		ipNet, ok := a.(*net.IPNet)
		if !ok || ipNet.IP == nil {
			continue
		}
		v4 := ipNet.IP.To4()
		if v4 == nil {
			continue
		}
		addr, ok := netip.AddrFromSlice(v4)
		if !ok {
			continue
		}
		out = append(out, addr)
	}
	return out, nil
}

// ParseCIDRList parses a comma-separated list of IPv4 CIDRs.
func ParseCIDRList(csv string) ([]netip.Prefix, error) {
	var out []netip.Prefix
	for _, raw := range strings.Split(csv, ",") {
		s := strings.TrimSpace(raw)
		if s == "" {
			continue
		}
		p, err := netip.ParsePrefix(s)
		if err != nil {
			return nil, fmt.Errorf("invalid CIDR %q: %w", s, err)
		}
		out = append(out, p.Masked())
	}
	return out, nil
}

// Check returns ("", true) if dst is allowed, or (reason, false) if denied.
func (g *Guard) Check(dst netip.AddrPort) (RejectReason, bool) {
	if !dst.IsValid() || dst.Port() == 0 {
		return RejectInvalidAddr, false
	}
	ip := dst.Addr().Unmap()
	if !ip.Is4() {
		return RejectIPv6Unsupported, false
	}
	norm := netip.AddrPortFrom(ip, dst.Port())

	// 1. Upstream SOCKS5 self-loop guard (must run before any allowlist).
	if _, isUpstream := g.upstreamAddrs[norm]; isUpstream {
		return RejectUpstreamLoop, false
	}

	// 2. Gateway self-address guard (blocks any gateway NIC IP; also prevents TPROXY self-loop).
	if _, isSelf := g.gatewayIPs[ip]; isSelf {
		return RejectGatewaySelf, false
	}

	// 3. Unspecified 0.0.0.0/8, multicast, broadcast.
	if g.zeroNet.Contains(ip) {
		return RejectUnspecified, false
	}
	if ip.IsMulticast() {
		return RejectMulticast, false
	}
	if ip == g.broadcastIP {
		return RejectBroadcast, false
	}

	// 4. Link-local / cloud metadata 169.254.0.0/16 is NEVER allowed.
	if g.linkLocalNet.Contains(ip) {
		return RejectLinkLocal, false
	}

	// 5. Loopback 127.0.0.0/8.
	if ip.IsLoopback() {
		if g.allowLoopback {
			return "", true
		}
		return RejectLoopback, false
	}

	// 6. Private RFC1918 & CGNAT (unless explicitly in AllowPrivateCIDRs).
	if g.isPrivate(ip) {
		for _, allowed := range g.allowPrivate {
			if allowed.Contains(ip) {
				return "", true
			}
		}
		return RejectPrivateDisallowed, false
	}

	return "", true
}

func (g *Guard) isPrivate(ip netip.Addr) bool {
	for _, p := range g.privateNetworks {
		if p.Contains(ip) {
			return true
		}
	}
	return g.cgnatNet.Contains(ip)
}
