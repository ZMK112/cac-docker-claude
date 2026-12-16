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
		"table inet cac_ebpf_tproxy",
		"meta mark 0x1022 return",
		"meta mark 0x2023 return",
		"meta mark 0x2024 return",
		"meta mark 0x2081 return",
		"socket transparent 1 meta mark set 0x2080 accept",
		"ip saddr 192.168.188.0/24 meta l4proto tcp tproxy ip to :12345 meta mark set 0x2080 accept",
		"ip saddr 192.168.189.0/24 meta l4proto tcp tproxy ip to :12345 meta mark set 0x2080 accept",
	} {
		if !strings.Contains(rules, must) {
			t.Fatalf("rendered rules missing %q:\n%s", must, rules)
		}
	}

	// Colliding outbound mark with TPROXY mark must be rejected.
	bad := cfg
	bad.OutboundMark = 0x2080
	if _, err := RenderNFTablesRules(bad); err == nil {
		t.Fatal("expected collision error when OutboundMark == FWMark")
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
