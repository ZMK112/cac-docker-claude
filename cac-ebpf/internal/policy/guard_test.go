package policy

import (
	"net/netip"
	"testing"
)

func TestGuardDenyListAndAntiLoop(t *testing.T) {
	allowCIDRs, err := ParseCIDRList("192.168.31.0/24,100.64.0.0/10")
	if err != nil {
		t.Fatal(err)
	}

	g := NewGuard(GuardConfig{
		GatewayIPs: []netip.Addr{
			netip.MustParseAddr("192.168.188.2"),
			netip.MustParseAddr("192.168.189.2"),
			netip.MustParseAddr("192.168.97.2"),
		},
		LocalBroadcasts: []netip.Addr{
			netip.MustParseAddr("192.168.31.255"),
		},
		UpstreamAddrs: []netip.AddrPort{
			netip.MustParseAddrPort("203.0.113.50:1080"),
			netip.MustParseAddrPort("192.168.31.10:1080"),
		},
		AllowPrivateCIDRs: allowCIDRs,
	})

	cases := []struct {
		target string
		ok     bool
		reason RejectReason
	}{
		{"1.1.1.1:443", true, ""},
		{"203.0.113.50:443", true, ""},
		{"203.0.113.50:1080", false, RejectUpstreamLoop},
		{"192.168.31.10:1080", false, RejectUpstreamLoop}, // blocked even though in AllowPrivateCIDRs
		{"192.168.31.173:2222", true, ""},                 // allowed by AllowPrivateCIDRs
		{"192.168.188.2:12345", false, RejectGatewaySelf},
		{"192.168.189.2:80", false, RejectGatewaySelf},
		{"127.0.0.1:80", false, RejectLoopback},
		{"0.0.0.1:80", false, RejectUnspecified},
		{"169.254.169.254:80", false, RejectLinkLocal},
		{"100.100.100.200:80", false, RejectLinkLocal}, // Alibaba IMDS blocked even when 100.64.0.0/10 allowed
		{"100.64.0.1:443", true, ""},                   // Tailscale/CGNAT allowed by AllowPrivateCIDRs
		{"224.0.0.1:80", false, RejectMulticast},
		{"255.255.255.255:80", false, RejectBroadcast},
		{"192.168.31.255:80", false, RejectBroadcast}, // local subnet broadcast blocked even when 192.168.31.0/24 allowed
		{"240.0.0.1:80", false, RejectReserved},       // Class E reserved 240.0.0.0/4 blocked
		{"10.0.0.5:443", false, RejectPrivateDisallowed},
		{"172.16.0.5:443", false, RejectPrivateDisallowed},
		{"192.168.1.5:443", false, RejectPrivateDisallowed},
		{"[2001:db8::1]:443", false, RejectIPv6Unsupported},
	}

	for _, tc := range cases {
		ap := netip.MustParseAddrPort(tc.target)
		reason, ok := g.Check(ap)
		if ok != tc.ok || reason != tc.reason {
			t.Errorf("Check(%s) = (%q, %v), want (%q, %v)", tc.target, reason, ok, tc.reason, tc.ok)
		}
	}
}
