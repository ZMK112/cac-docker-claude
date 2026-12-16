package tproxy

import (
	"errors"
	"net/netip"
	"strings"
	"testing"
)

func TestRenderNFTablesRulesCoexistenceAndAntiLoop(t *testing.T) {
	cfg := InstallConfig{
		ListenPort:   12345,
		OutboundMark: 0x2081,
		LANSubnets: []netip.Prefix{
			netip.MustParsePrefix("192.168.188.0/24"),
			netip.MustParsePrefix("192.168.189.0/24"),
		},
	}
	rules, err := RenderNFTablesRules(cfg)
	if err != nil {
		t.Fatalf("RenderNFTablesRules: %v", err)
	}
	for _, must := range []string{
		"table inet cac_ebpf_tproxy\n",
		"flush table inet cac_ebpf_tproxy\n",
		"meta nfproto != ipv4 return",
		"meta mark 0x1022 return",
		"meta mark 0x2023 return",
		"meta mark 0x2024 return",
		"meta mark 0x2081 return",
		"fib daddr type { local, broadcast } return",
		"ip daddr { 0.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, 224.0.0.0/4, 240.0.0.0/4 } return",
		"ip daddr 192.168.188.0/24 return",
		"ip daddr 192.168.189.0/24 return",
		"ip saddr 192.168.188.0/24 meta l4proto tcp socket transparent 1 socket wildcard 0 meta mark set 0x2080 accept",
		"ip saddr 192.168.189.0/24 meta l4proto tcp socket transparent 1 socket wildcard 0 meta mark set 0x2080 accept",
		"ip saddr 192.168.188.0/24 meta l4proto tcp tproxy ip to :12345 meta mark set 0x2080 accept",
		"ip saddr 192.168.189.0/24 meta l4proto tcp tproxy ip to :12345 meta mark set 0x2080 accept",
	} {
		if !strings.Contains(rules, must) {
			t.Fatalf("rendered rules missing %q:\n%s", must, rules)
		}
	}
	if strings.Contains(rules, "\n    meta l4proto tcp socket transparent 1") {
		t.Fatalf("established transparent socket rule must be scoped to LANSubnets (not global):\n%s", rules)
	}
	if strings.Index(rules, "ip daddr 192.168.189.0/24 return") >= strings.Index(rules, "ip saddr 192.168.188.0/24 meta l4proto tcp socket transparent 1") {
		t.Fatalf("LAN destination bypass must appear BEFORE established transparent socket rules:\n%s", rules)
	}
	if strings.Index(rules, "ip saddr 192.168.189.0/24 meta l4proto tcp socket transparent 1") >= strings.Index(rules, "ip saddr 192.168.188.0/24 meta l4proto tcp tproxy ip to :12345") {
		t.Fatalf("established transparent socket rules must appear BEFORE TPROXY capture rules:\n%s", rules)
	}

	// Colliding outbound mark with TPROXY mark or reserved gateway/sing-box marks must be rejected.
	for _, badMark := range []uint32{0x2080, 0x1022, 0x2023, 0x2024} {
		bad := cfg
		bad.OutboundMark = badMark
		if _, err := RenderNFTablesRules(bad); err == nil {
			t.Fatalf("expected collision error for OutboundMark=0x%x", badMark)
		}
	}

	// Negative or reserved route tables (SSH 100..199, kernel 253..255, sing-box 2022) must be rejected.
	for _, badTbl := range []int{-1, 100, 101, 199, 253, 254, 255, 2022} {
		bad := cfg
		bad.RouteTable = badTbl
		if _, err := RenderNFTablesRules(bad); err == nil {
			t.Fatalf("expected error for reserved/invalid RouteTable=%d", badTbl)
		}
	}
}

func TestInstallerAtomicRollbackOnPartialFailure(t *testing.T) {
	cfg := InstallConfig{
		ListenPort: 12345,
		LANSubnets: []netip.Prefix{netip.MustParsePrefix("192.168.188.0/24")},
	}
	ins, err := NewInstaller(cfg)
	if err != nil {
		t.Fatalf("NewInstaller: %v", err)
	}

	var cmds []string
	ins.run = func(_ string, name string, args ...string) ([]byte, error) {
		line := name + " " + strings.Join(args, " ")
		cmds = append(cmds, line)
		if name == "nft" && len(args) > 0 && args[0] == "-f" {
			return []byte("syntax error"), errors.New("exit status 1")
		}
		return nil, nil
	}

	err = ins.Install()
	if err == nil || !strings.Contains(err.Error(), "install nftables table") {
		t.Fatalf("expected nft failure error, got %v", err)
	}
	want := []string{
		"nft list tables",
		"ip -4 rule show",
		"ip -4 route replace local 0.0.0.0/0 dev lo table 2080",
		"ip -4 rule add pref 90 fwmark 0x2080 lookup 2080",
		"nft -f -",
		"ip -4 rule del pref 90 fwmark 0x2080 lookup 2080",
		"ip -4 route del local 0.0.0.0/0 dev lo table 2080",
	}
	if len(cmds) != len(want) {
		t.Fatalf("got commands:\n%s\nwant:\n%s", strings.Join(cmds, "\n"), strings.Join(want, "\n"))
	}
	for i := range want {
		if cmds[i] != want[i] {
			t.Fatalf("cmd[%d] = %q, want %q", i, cmds[i], want[i])
		}
	}
}

func TestInstallerPreflightConflictCoexistAndDoubleInstallGuard(t *testing.T) {
	// 1. Standalone mode rejects existing table inet sing-box before mutating kernel state.
	cfg := InstallConfig{
		ListenPort:   12345,
		LANSubnets:   []netip.Prefix{netip.MustParsePrefix("192.168.188.0/24")},
		AllowCoexist: false,
	}
	ins, err := NewInstaller(cfg)
	if err != nil {
		t.Fatalf("NewInstaller: %v", err)
	}
	var mutated bool
	ins.run = func(_ string, name string, args ...string) ([]byte, error) {
		if name == "nft" && len(args) > 0 && args[0] == "list" {
			return []byte("table inet sing-box\n"), nil
		}
		if name == "ip" && len(args) >= 3 && args[1] == "rule" && args[2] == "show" {
			return []byte("0:\tfrom all lookup local\n"), nil
		}
		mutated = true
		return nil, nil
	}
	if err := ins.Install(); err == nil || !strings.Contains(err.Error(), "preflight conflict") {
		t.Fatalf("expected preflight conflict error, got %v", err)
	}
	if mutated {
		t.Fatal("Installer mutated routes/rules despite preflight conflict")
	}

	// 2. AllowCoexist=true succeeds with table inet sing-box and rejects double-install until Rollback.
	cfg.AllowCoexist = true
	ins2, err := NewInstaller(cfg)
	if err != nil {
		t.Fatalf("NewInstaller(coexist): %v", err)
	}
	ins2.run = func(_ string, name string, args ...string) ([]byte, error) {
		if name == "nft" && len(args) > 0 && args[0] == "list" {
			return []byte("table inet sing-box\n"), nil
		}
		if name == "ip" && len(args) >= 3 && args[1] == "rule" && args[2] == "show" {
			return []byte("0:\tfrom all lookup local\n9001:\tfrom all fwmark 0x2023 lookup 2022\n"), nil
		}
		return nil, nil
	}
	if err := ins2.Install(); err != nil {
		t.Fatalf("coexist Install() failed unexpectedly: %v", err)
	}
	if err := ins2.Install(); err == nil || !strings.Contains(err.Error(), "already installed") {
		t.Fatalf("expected double-install error, got %v", err)
	}
	if err := ins2.Rollback(); err != nil {
		t.Fatalf("Rollback() failed: %v", err)
	}
	if err := ins2.Install(); err != nil {
		t.Fatalf("re-Install() after Rollback() failed: %v", err)
	}
}
