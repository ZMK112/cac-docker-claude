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
		"create table inet cac_ebpf_tproxy\n",
		"table inet cac_ebpf_tproxy {\n",
		"meta nfproto != ipv4 return",
		"meta l4proto != tcp return",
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
		"ip -4 route show table 2080",
		"ip -4 route add local 0.0.0.0/0 dev lo table 2080",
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
		if name == "ip" && len(args) >= 3 && args[1] == "route" && args[2] == "show" {
			return nil, nil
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

func TestInstallerCoexistSingBoxAndKillswitchInjectionAndRollback(t *testing.T) {
	cfg := InstallConfig{
		ListenPort:   12345,
		LANSubnets:   []netip.Prefix{netip.MustParsePrefix("192.168.188.0/24")},
		AllowCoexist: true,
	}
	ins, err := NewInstaller(cfg)
	if err != nil {
		t.Fatalf("NewInstaller: %v", err)
	}

	const singBoxDump = `table inet sing-box {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
		meta l4proto tcp redirect to :7892 # handle 11
	}
	chain output {
		type route hook output priority mangle; policy accept;
	}
}`
	const killswitchDump = `table inet cac_killswitch {
	chain input {
		type filter hook input priority filter; policy accept;
		iifname "lo" accept # handle 2
		iifname "eth1" drop # handle 5
	}
	chain forward {
		type filter hook forward priority filter; policy drop;
	}
}`

	var cmds []string
	var sbComment, ksComment string
	extractComment := func(line string) string {
		if idx := strings.Index(line, `comment "`); idx >= 0 {
			rest := line[idx+len(`comment "`):]
			if end := strings.IndexByte(rest, '"'); end >= 0 {
				return rest[:end]
			}
		}
		return ""
	}
	ins.run = func(_ string, name string, args ...string) ([]byte, error) {
		line := name + " " + strings.Join(args, " ")
		cmds = append(cmds, line)
		switch line {
		case "nft list tables":
			return []byte("table inet sing-box\ntable inet cac_killswitch\n"), nil
		case "ip -4 rule show":
			return []byte("0:\tfrom all lookup local\n9001:\tfrom all fwmark 0x2023 lookup 2022\n"), nil
		case "nft -a list table inet sing-box":
			return []byte(singBoxDump), nil
		case "nft -a list table inet cac_killswitch":
			return []byte(killswitchDump), nil
		case "nft -a list chain inet sing-box prerouting":
			return []byte("chain prerouting {\n\tmeta mark 0x2080 accept comment \"" + sbComment + "\" # handle 41\n}\n"), nil
		case "nft -a list chain inet cac_killswitch input":
			return []byte("chain input {\n\tmeta l4proto tcp meta mark 0x2080 socket transparent 1 accept comment \"" + ksComment + "\" # handle 42\n}\n"), nil
		}
		if strings.HasPrefix(line, "nft -a -e insert rule inet sing-box prerouting ") {
			sbComment = extractComment(line)
			return []byte(line + " # handle 41"), nil
		}
		if strings.HasPrefix(line, "nft -a -e insert rule inet cac_killswitch input ") {
			ksComment = extractComment(line)
			return []byte(line + " # handle 42"), nil
		}
		return nil, nil
	}

	if err := ins.Install(); err != nil {
		t.Fatalf("Install() failed: %v", err)
	}
	if err := ins.Rollback(); err != nil {
		t.Fatalf("Rollback() failed: %v", err)
	}

	joined := strings.Join(cmds, "\n")
	for _, must := range []string{
		`nft -a -e insert rule inet sing-box prerouting meta mark 0x2080 accept comment "cac-ebpf-coexist-0x2080-tx-`,
		`nft -a -e insert rule inet cac_killswitch input meta l4proto tcp meta mark 0x2080 socket transparent 1 accept comment "cac-ebpf-tproxy-0x2080-tx-`,
		"nft delete rule inet cac_killswitch input handle 42",
		"nft delete rule inet sing-box prerouting handle 41",
		"nft delete table inet cac_ebpf_tproxy",
	} {
		if !strings.Contains(joined, must) {
			t.Fatalf("expected command %q in:\n%s", must, joined)
		}
	}
	if strings.Index(joined, "nft delete rule inet cac_killswitch input handle 42") >= strings.Index(joined, "nft delete rule inet sing-box prerouting handle 41") {
		t.Fatalf("expected LIFO rollback order for injected rules:\n%s", joined)
	}

	// Partial failure on killswitch injection must roll back sing-box rule + TPROXY table + ip rule + route.
	insFail, err := NewInstaller(cfg)
	if err != nil {
		t.Fatalf("NewInstaller(fail): %v", err)
	}
	var failCmds []string
	var failSBComment string
	insFail.run = func(_ string, name string, args ...string) ([]byte, error) {
		line := name + " " + strings.Join(args, " ")
		failCmds = append(failCmds, line)
		switch line {
		case "nft list tables":
			return []byte("table inet sing-box\ntable inet cac_killswitch\n"), nil
		case "ip -4 rule show":
			return []byte("0:\tfrom all lookup local\n"), nil
		case "nft -a list table inet sing-box":
			return []byte(singBoxDump), nil
		case "nft -a list table inet cac_killswitch":
			return []byte(killswitchDump), nil
		case "nft -a list chain inet sing-box prerouting":
			return []byte("chain prerouting {\n\tmeta mark 0x2080 accept comment \"" + failSBComment + "\" # handle 77\n}\n"), nil
		}
		if strings.HasPrefix(line, "nft -a -e insert rule inet sing-box prerouting ") {
			failSBComment = extractComment(line)
			return []byte(line + " # handle 77"), nil
		}
		if strings.HasPrefix(line, "nft -a -e insert rule inet cac_killswitch input ") {
			return []byte("permission denied"), errors.New("exit status 1")
		}
		return nil, nil
	}
	if err := insFail.Install(); err == nil || !strings.Contains(err.Error(), "cac_killswitch") {
		t.Fatalf("expected cac_killswitch injection failure, got %v", err)
	}
	failJoined := strings.Join(failCmds, "\n")
	for _, must := range []string{
		"nft delete rule inet sing-box prerouting handle 77",
		"nft delete table inet cac_ebpf_tproxy",
		"ip -4 rule del pref 90 fwmark 0x2080 lookup 2080",
		"ip -4 route del local 0.0.0.0/0 dev lo table 2080",
	} {
		if !strings.Contains(failJoined, must) {
			t.Fatalf("expected rollback command %q after partial failure:\n%s", must, failJoined)
		}
	}
}

func TestInstallerRejectsExistingTableOrRoutesBeforeMutating(t *testing.T) {
	cfg := InstallConfig{
		ListenPort: 12345,
		LANSubnets: []netip.Prefix{netip.MustParsePrefix("192.168.188.0/24")},
	}
	// Case 1: Pre-existing target nftables table.
	ins1, err := NewInstaller(cfg)
	if err != nil {
		t.Fatalf("NewInstaller: %v", err)
	}
	mutated := false
	ins1.run = func(_ string, name string, args ...string) ([]byte, error) {
		line := name + " " + strings.Join(args, " ")
		switch line {
		case "nft list tables":
			return []byte("table inet cac_ebpf_tproxy\n"), nil
		case "ip -4 rule show":
			return []byte("0:\tfrom all lookup local\n"), nil
		case "ip -4 route show table 2080":
			return []byte(""), nil
		}
		mutated = true
		return nil, nil
	}
	if err := ins1.Install(); err == nil || !strings.Contains(err.Error(), "cac_ebpf_tproxy") {
		t.Fatalf("expected conflict on pre-existing target table, got %v", err)
	}
	if mutated {
		t.Fatal("mutated state despite pre-existing target nftables table")
	}

	// Case 2: Pre-existing unreferenced route in RouteTable.
	ins2, err := NewInstaller(cfg)
	if err != nil {
		t.Fatalf("NewInstaller: %v", err)
	}
	ins2.run = func(_ string, name string, args ...string) ([]byte, error) {
		line := name + " " + strings.Join(args, " ")
		switch line {
		case "nft list tables":
			return []byte(""), nil
		case "ip -4 rule show":
			return []byte("0:\tfrom all lookup local\n"), nil
		case "ip -4 route show table 2080":
			return []byte("10.9.0.0/24 via 10.0.0.1 dev eth0\n"), nil
		}
		mutated = true
		return nil, nil
	}
	if err := ins2.Install(); err == nil || !strings.Contains(err.Error(), "already contains existing route") {
		t.Fatalf("expected conflict on pre-existing route table entries, got %v", err)
	}
	if mutated {
		t.Fatal("mutated state despite pre-existing routes in route table")
	}
}

func TestInstallerRollbackRetainsFailedStateForRetryAndErrorsOnUnresolvedHandle(t *testing.T) {
	cfg := InstallConfig{
		ListenPort:   12345,
		LANSubnets:   []netip.Prefix{netip.MustParsePrefix("192.168.188.0/24")},
		AllowCoexist: true,
	}
	ins, err := NewInstaller(cfg)
	if err != nil {
		t.Fatalf("NewInstaller: %v", err)
	}

	const sbDump = `table inet sing-box {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
		meta l4proto tcp redirect to :7892 # handle 11
	}
}`

	var injectedComment string
	failOnce := true
	var cmds []string
	ins.run = func(_ string, name string, args ...string) ([]byte, error) {
		line := name + " " + strings.Join(args, " ")
		cmds = append(cmds, line)
		switch line {
		case "nft list tables":
			return []byte("table inet sing-box\n"), nil
		case "ip -4 rule show":
			return []byte("0:\tfrom all lookup local\n"), nil
		case "ip -4 route show table 2080":
			return []byte(""), nil
		case "nft -a list table inet sing-box":
			return []byte(sbDump), nil
		}
		if strings.HasPrefix(line, "nft -a -e insert rule inet sing-box prerouting ") {
			idx := strings.Index(line, `"cac-ebpf-coexist-`)
			if idx >= 0 {
				injectedComment = strings.Trim(line[idx:], `"`)
			}
			// Simulate initial insert returning handle 51.
			return []byte(line + " # handle 51"), nil
		}
		if failOnce && (strings.HasPrefix(line, "nft delete rule inet sing-box prerouting handle 51") ||
			line == "nft delete table inet cac_ebpf_tproxy") {
			return []byte("transient busy"), errors.New("exit status 1")
		}
		if line == "nft -a list chain inet sing-box prerouting" {
			if failOnce {
				return []byte("chain prerouting {\n\tmeta mark 0x2080 accept comment \"" + injectedComment + "\" # handle 51\n}\n"), nil
			}
			// After reload, handle changed from 51 -> 88, found via unique transaction comment!
			return []byte("chain prerouting {\n\tmeta mark 0x2080 accept comment \"" + injectedComment + "\" # handle 88\n}\n"), nil
		}
		return nil, nil
	}

	if err := ins.Install(); err != nil {
		t.Fatalf("Install() failed: %v", err)
	}
	// First Rollback encounters transient errors on injected rule & nft table; ip rule & route succeed.
	if err := ins.Rollback(); err == nil || !strings.Contains(err.Error(), "transient busy") {
		t.Fatalf("expected transient rollback failure, got %v", err)
	}
	if !ins.nftCreated || len(ins.injectedRules) != 1 || ins.ruleCreated || ins.routeCreated {
		t.Fatalf("expected failed items retained and succeeded items cleared: nft=%v rule=%v route=%v injected=%+v",
			ins.nftCreated, ins.ruleCreated, ins.routeCreated, ins.injectedRules)
	}
	// Install must still be blocked while rollback is incomplete.
	if err := ins.Install(); err == nil || !strings.Contains(err.Error(), "already installed") {
		t.Fatalf("expected Install() blocked while partial rollback state remains, got %v", err)
	}

	// Second Rollback succeeds by re-resolving new handle 88 via unique comment and deleting remaining table.
	failOnce = false
	if err := ins.Rollback(); err != nil {
		t.Fatalf("retry Rollback() failed: %v", err)
	}
	joined := strings.Join(cmds, "\n")
	if !strings.Contains(joined, "nft delete rule inet sing-box prerouting handle 88") {
		t.Fatalf("expected retry rollback to resolve updated handle 88 via unique comment:\n%s", joined)
	}
	if ins.nftCreated || len(ins.injectedRules) != 0 {
		t.Fatalf("expected clean state after retry Rollback, got nft=%v injected=%+v", ins.nftCreated, ins.injectedRules)
	}

	// Unresolved handle with empty/unrecognized list output must return an explicit error (never silently skip).
	insUnresolved, err := NewInstaller(cfg)
	if err != nil {
		t.Fatalf("NewInstaller: %v", err)
	}
	insUnresolved.injectedRules = []injectedNFTRule{{
		family:  "inet",
		table:   "sing-box",
		chain:   "prerouting",
		handle:  "",
		comment: "cac-ebpf-coexist-0x2080-tx-missing",
	}}
	insUnresolved.run = func(_ string, name string, args ...string) ([]byte, error) {
		return []byte(""), nil
	}
	if err := insUnresolved.Rollback(); err == nil || !strings.Contains(err.Error(), "unable to locate handle") {
		t.Fatalf("expected explicit error when handle cannot be resolved, got %v", err)
	}
	if len(insUnresolved.injectedRules) != 1 {
		t.Fatalf("expected unresolved injected rule retained for retry, got %+v", insUnresolved.injectedRules)
	}

	// P2 #8: Cached handle reused by an UNRELATED rule after table recreation must NOT be deleted.
	insStaleHandle, err := NewInstaller(cfg)
	if err != nil {
		t.Fatalf("NewInstaller: %v", err)
	}
	insStaleHandle.injectedRules = []injectedNFTRule{{
		family:  "inet",
		table:   "sing-box",
		chain:   "prerouting",
		handle:  "41",
		comment: "cac-ebpf-coexist-0x2080-tx-mine",
	}}
	deletedUnrelated := false
	insStaleHandle.run = func(_ string, name string, args ...string) ([]byte, error) {
		line := name + " " + strings.Join(args, " ")
		if line == "nft -a list chain inet sing-box prerouting" {
			return []byte("chain prerouting {\n\tmeta mark 0x9999 accept comment \"unrelated-other-rule\" # handle 41\n}\n"), nil
		}
		if strings.HasPrefix(line, "nft delete rule ") {
			deletedUnrelated = true
		}
		return nil, nil
	}
	if err := insStaleHandle.Rollback(); err != nil {
		t.Fatalf("expected clean skip when unique comment is confirmed absent, got %v", err)
	}
	if deletedUnrelated {
		t.Fatal("Rollback deleted unrelated rule reusing stale cached handle 41")
	}
}
