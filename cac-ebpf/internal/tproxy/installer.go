package tproxy

import (
	"bytes"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"sync/atomic"
)

var (
	validNFTIdentifier = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_-]{0,63}$`)
	installTxSeq       uint64
)

// InstallConfig defines coexistence-safe nftables TPROXY + policy routing parameters
// matching docs/design/SOCKS5_GATEWAY_PERFORMANCE.md §2.2.
type InstallConfig struct {
	TableName    string         // nftables inet table name (default: cac_ebpf_tproxy)
	ListenPort   uint16         // local TPROXY listener TCP port (e.g. 12345)
	FWMark       uint32         // packet mark routed to local loopback (default: 0x2080)
	RouteTable   int            // policy route table for FWMark (default: 2080)
	RulePriority int            // ip rule priority (default: 90, below SSH bypass 85 and above main)
	OutboundMark uint32         // optional mark used by cac-ebpf outbound dials (bypassed in prerouting)
	LANSubnets   []netip.Prefix // source IPv4 subnets eligible for TPROXY capture
	AllowCoexist bool           // whether existing table inet sing-box is allowed
}

func isReservedFWMark(mark uint32) bool {
	return mark == 0x1022 || mark == 0x2023 || mark == 0x2024
}

func isReservedRouteTable(table int) bool {
	return (table >= 100 && table <= 199) || (table >= 253 && table <= 255) || table == 2022
}

// Validate normalizes defaults and rejects colliding marks, tables, or malformed subnets.
func (c *InstallConfig) Validate() error {
	if c.TableName == "" {
		c.TableName = "cac_ebpf_tproxy"
	}
	if !validNFTIdentifier.MatchString(c.TableName) {
		return fmt.Errorf("invalid nftables table name %q", c.TableName)
	}
	if c.ListenPort == 0 {
		return errors.New("listen port must be 1..65535")
	}
	if c.FWMark == 0 {
		c.FWMark = DefaultConflictConfig().FWMark
	}
	if c.RouteTable < 0 {
		return fmt.Errorf("route table %d must be positive", c.RouteTable)
	}
	if c.RouteTable == 0 {
		c.RouteTable = DefaultConflictConfig().RouteTable
	}
	if c.RulePriority <= 0 {
		c.RulePriority = 90
	}
	if isReservedFWMark(c.FWMark) {
		return fmt.Errorf("fwmark 0x%x collides with reserved gateway/sing-box mark", c.FWMark)
	}
	if isReservedRouteTable(c.RouteTable) {
		return fmt.Errorf("route table %d collides with reserved SSH/kernel/sing-box table", c.RouteTable)
	}
	if c.OutboundMark != 0 {
		if c.OutboundMark == c.FWMark {
			return fmt.Errorf("outbound mark 0x%x must differ from TPROXY fwmark", c.OutboundMark)
		}
		if isReservedFWMark(c.OutboundMark) {
			return fmt.Errorf("outbound mark 0x%x collides with reserved gateway/sing-box mark", c.OutboundMark)
		}
	}
	if len(c.LANSubnets) == 0 {
		return errors.New("at least one IPv4 LAN subnet is required for TPROXY capture")
	}
	for _, p := range c.LANSubnets {
		if !p.IsValid() || !p.Addr().Is4() {
			return fmt.Errorf("invalid IPv4 LAN subnet %q", p.String())
		}
	}
	return nil
}

// RenderNFTablesRules generates a self-contained, atomic nftables ruleset for
// IPv4 TCP TPROXY capture with explicit coexistence guards for SSH (0x1022),
// sing-box auto_redirect marks (0x2023/0x2024), and optional outbound anti-loop mark.
func RenderNFTablesRules(cfg InstallConfig) (string, error) {
	if err := cfg.Validate(); err != nil {
		return "", err
	}
	var b strings.Builder
	// Exclusively create the table so a pre-existing nftables table is never flushed or overwritten.
	fmt.Fprintf(&b, "create table inet %s\n", cfg.TableName)
	fmt.Fprintf(&b, "table inet %s {\n", cfg.TableName)
	b.WriteString("  chain prerouting {\n")
	// Priority mangle (-150) runs before filter (0) and dstnat (-100), keeping TPROXY cleanly layered.
	b.WriteString("    type filter hook prerouting priority mangle; policy accept;\n")
	b.WriteString("    iifname \"lo\" return\n")
	// Scope strictly to IPv4 TCP so IPv6, UDP (DNS/QUIC), and ICMP bypass the rest of this chain immediately.
	b.WriteString("    meta nfproto != ipv4 return\n")
	b.WriteString("    meta l4proto != tcp return\n")
	b.WriteString("    meta mark 0x1022 return\n")
	b.WriteString("    meta mark 0x2023 return\n")
	b.WriteString("    meta mark 0x2024 return\n")
	if cfg.OutboundMark != 0 {
		fmt.Fprintf(&b, "    meta mark 0x%x return\n", cfg.OutboundMark)
	}
	// Never TPROXY gateway-local services (e.g. LAN -> gateway:53 TCP DNS) or subnet broadcasts.
	b.WriteString("    fib daddr type { local, broadcast } return\n")
	// Bypass unspecified/loopback/link-local/multicast/reserved destinations at the kernel boundary.
	b.WriteString("    ip daddr { 0.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, 224.0.0.0/4, 240.0.0.0/4 } return\n")
	// Bypass LAN-to-LAN destinations (e.g. workstation -> DinD across isolated LAN subnets).
	for _, subnet := range cfg.LANSubnets {
		fmt.Fprintf(&b, "    ip daddr %s return\n", subnet.Masked().String())
	}
	// Existing established transparent sockets for configured LAN subnets bypass re-interception
	// and carry FWMark directly into local delivery without matching wildcard listeners (`socket wildcard 0`)
	// or re-marking unrelated transparent sockets (e.g. sing-box in coexistence mode).
	for _, subnet := range cfg.LANSubnets {
		fmt.Fprintf(
			&b,
			"    ip saddr %s meta l4proto tcp socket transparent 1 socket wildcard 0 meta mark set 0x%x accept\n",
			subnet.Masked().String(),
			cfg.FWMark,
		)
	}
	for _, subnet := range cfg.LANSubnets {
		fmt.Fprintf(
			&b,
			"    ip saddr %s meta l4proto tcp tproxy ip to :%d meta mark set 0x%x accept\n",
			subnet.Masked().String(),
			cfg.ListenPort,
			cfg.FWMark,
		)
	}
	b.WriteString("  }\n")
	b.WriteString("}\n")
	return b.String(), nil
}

type cmdRunner func(stdin string, name string, args ...string) ([]byte, error)

func defaultCmdRunner(stdin string, name string, args ...string) ([]byte, error) {
	cmd := exec.Command(name, args...)
	if stdin != "" {
		cmd.Stdin = bytes.NewBufferString(stdin)
	}
	return cmd.CombinedOutput()
}

var (
	reNFTChainHeader = regexp.MustCompile(`^\s*chain\s+([A-Za-z0-9_-]+)\s*\{`)
	reNFTHandle      = regexp.MustCompile(`#\s*handle\s+(\d+)\s*$`)
)

type injectedNFTRule struct {
	family  string
	table   string
	chain   string
	handle  string
	comment string
}

// parseNFTPreroutingChains returns all chains in an `nft -a list table ...` output
// that attach to `hook prerouting` (excluding chains that already bypass markHex).
func parseNFTPreroutingChains(tableDump, markHex, comment string) (needBypass []string) {
	var curChain string
	var isPrerouting bool
	var alreadyBypassed bool
	flush := func() {
		if curChain != "" && isPrerouting && !alreadyBypassed {
			needBypass = append(needBypass, curChain)
		}
		curChain = ""
		isPrerouting = false
		alreadyBypassed = false
	}
	for _, rawLine := range strings.Split(tableDump, "\n") {
		line := strings.TrimSpace(rawLine)
		if m := reNFTChainHeader.FindStringSubmatch(rawLine); len(m) == 2 {
			flush()
			curChain = m[1]
			continue
		}
		if line == "}" && curChain != "" {
			flush()
			continue
		}
		if curChain == "" {
			continue
		}
		if strings.Contains(line, "hook prerouting") {
			isPrerouting = true
		}
		if strings.Contains(line, comment) || (strings.Contains(line, "meta mark "+markHex) && strings.Contains(line, "accept")) {
			alreadyBypassed = true
		}
	}
	flush()
	return needBypass
}

// parseNFTKillswitchInputChain reports whether `table inet cac_killswitch` has an
// `input` chain (hook input) that lacks an accept rule for TPROXY markHex.
func parseNFTKillswitchInputChain(tableDump, markHex, comment string) (chainName string, needsRule bool) {
	var curChain string
	var isInput bool
	var hasRule bool
	flush := func() bool {
		if curChain != "" && isInput {
			chainName = curChain
			needsRule = !hasRule
			return true
		}
		curChain = ""
		isInput = false
		hasRule = false
		return false
	}
	for _, rawLine := range strings.Split(tableDump, "\n") {
		line := strings.TrimSpace(rawLine)
		if m := reNFTChainHeader.FindStringSubmatch(rawLine); len(m) == 2 {
			if flush() {
				return chainName, needsRule
			}
			curChain = m[1]
			continue
		}
		if line == "}" && curChain != "" {
			if flush() {
				return chainName, needsRule
			}
			continue
		}
		if curChain == "" {
			continue
		}
		if strings.Contains(line, "hook input") {
			isInput = true
		}
		if strings.Contains(line, comment) || (strings.Contains(line, "meta mark "+markHex) && strings.Contains(line, "socket transparent 1")) {
			hasRule = true
		}
	}
	flush()
	return chainName, needsRule
}

func extractHandleByComment(nftOut, comment string) string {
	for _, line := range strings.Split(nftOut, "\n") {
		if !strings.Contains(line, comment) {
			continue
		}
		if m := reNFTHandle.FindStringSubmatch(strings.TrimSpace(line)); len(m) == 2 {
			return m[1]
		}
	}
	return ""
}

// Installer manages atomic installation and deterministic rollback of nftables TPROXY
// rules and Linux policy routing objects created for this process.
type Installer struct {
	cfg           InstallConfig
	run           cmdRunner
	routeCreated  bool
	ruleCreated   bool
	nftCreated    bool
	injectedRules []injectedNFTRule
}

// NewInstaller validates cfg and prepares an Installer.
func NewInstaller(cfg InstallConfig) (*Installer, error) {
	if err := cfg.Validate(); err != nil {
		return nil, err
	}
	return &Installer{
		cfg: cfg,
		run: defaultCmdRunner,
	}, nil
}

func (ins *Installer) insertTaggedRule(family, table, chain, comment string, ruleExpr ...string) error {
	args := []string{"-a", "-e", "insert", "rule", family, table, chain}
	args = append(args, ruleExpr...)
	args = append(args, "comment", fmt.Sprintf("%q", comment))
	out, err := ins.run("", "nft", args...)
	if err != nil {
		return fmt.Errorf("insert rule in %s %s/%s: %v (%s)", family, table, chain, err, strings.TrimSpace(string(out)))
	}
	handle := extractHandleByComment(string(out), comment)
	if handle == "" {
		if listOut, listErr := ins.run("", "nft", "-a", "list", "chain", family, table, chain); listErr == nil {
			handle = extractHandleByComment(string(listOut), comment)
		}
	}
	ins.injectedRules = append(ins.injectedRules, injectedNFTRule{
		family:  family,
		table:   table,
		chain:   chain,
		handle:  handle,
		comment: comment,
	})
	return nil
}

func isNFTResourceMissing(out string) bool {
	low := strings.ToLower(out)
	return strings.Contains(low, "no such file or directory") ||
		strings.Contains(low, "does not exist") ||
		strings.Contains(low, "not found")
}

func isIPResourceMissing(out string) bool {
	low := strings.ToLower(out)
	return strings.Contains(low, "no such file or directory") ||
		strings.Contains(low, "no such process") ||
		strings.Contains(low, "cannot find") ||
		strings.Contains(low, "fib table does not exist") ||
		strings.Contains(low, "does not exist") ||
		strings.Contains(low, "not found")
}

// Install verifies preflight conflicts and installs policy route, ip rule, and nftables table.
// Any intermediate failure triggers an immediate atomic rollback of only the objects created in this call.
func (ins *Installer) Install() error {
	if ins.routeCreated || ins.ruleCreated || ins.nftCreated || len(ins.injectedRules) > 0 {
		return errors.New("TPROXY rules are already installed by this Installer; call Rollback before reinstalling")
	}
	rules, err := RenderNFTablesRules(ins.cfg)
	if err != nil {
		return err
	}

	markHex := fmt.Sprintf("0x%x", ins.cfg.FWMark)
	tblStr := strconv.Itoa(ins.cfg.RouteTable)
	prefStr := strconv.Itoa(ins.cfg.RulePriority)

	// 0. Mandatory fail-closed preflight conflict check (including table & route-table ownership).
	nftOut, err := ins.run("", "nft", "list", "tables")
	if err != nil {
		return fmt.Errorf("preflight nft list tables failed: %v (%s)", err, strings.TrimSpace(string(nftOut)))
	}
	ipOut, err := ins.run("", "ip", "-4", "rule", "show")
	if err != nil {
		return fmt.Errorf("preflight ip -4 rule show failed: %v (%s)", err, strings.TrimSpace(string(ipOut)))
	}
	routeOut, routeErr := ins.run("", "ip", "-4", "route", "show", "table", tblStr)
	if routeErr != nil && !isEmptyRouteTableOutput(string(routeOut)) {
		return fmt.Errorf("preflight ip -4 route show table %s failed: %v (%s)", tblStr, routeErr, strings.TrimSpace(string(routeOut)))
	}
	rep := InspectRules(string(nftOut), string(ipOut), ConflictCheckConfig{
		TableName:    ins.cfg.TableName,
		FWMark:       ins.cfg.FWMark,
		RouteTable:   ins.cfg.RouteTable,
		AllowCoexist: ins.cfg.AllowCoexist,
	})
	if routeErr == nil {
		InspectRouteTable(string(routeOut), ins.cfg.RouteTable, &rep)
	}
	if rep.HasConflicts() {
		return fmt.Errorf("TPROXY preflight conflict: %s", strings.Join(rep.Details, "; "))
	}

	txID := fmt.Sprintf("%d-%d", os.Getpid(), atomic.AddUint64(&installTxSeq, 1))

	// 1. Exclusively add local delivery route for TPROXY table (never overwrite existing routes).
	if out, err := ins.run("", "ip", "-4", "route", "add", "local", "0.0.0.0/0", "dev", "lo", "table", tblStr); err != nil {
		return fmt.Errorf("install TPROXY local route (table %s): %v (%s)", tblStr, err, strings.TrimSpace(string(out)))
	}
	ins.routeCreated = true

	// 2. Add ip rule routing marked packets into TPROXY table.
	if out, err := ins.run("", "ip", "-4", "rule", "add", "pref", prefStr, "fwmark", markHex, "lookup", tblStr); err != nil {
		_ = ins.Rollback()
		return fmt.Errorf("install TPROXY ip rule (fwmark %s -> table %s): %v (%s)", markHex, tblStr, err, strings.TrimSpace(string(out)))
	}
	ins.ruleCreated = true

	// 3. Exclusively create and load nftables TPROXY table atomically via `nft -f -`.
	if out, err := ins.run(rules, "nft", "-f", "-"); err != nil {
		_ = ins.Rollback()
		return fmt.Errorf("install nftables table inet %s: %v (%s)", ins.cfg.TableName, err, strings.TrimSpace(string(out)))
	}
	ins.nftCreated = true

	// 4. In coexistence mode with `table inet sing-box`, bypass sing-box prerouting chains
	// (priority dstnat -100) for TPROXY-marked packets so sing-box does not double-DNAT
	// packets already claimed by `cac_ebpf_tproxy` at priority mangle (-150).
	if rep.HasSingBoxTable && ins.cfg.AllowCoexist {
		sbDump, err := ins.run("", "nft", "-a", "list", "table", "inet", "sing-box")
		if err != nil {
			_ = ins.Rollback()
			return fmt.Errorf("inspect table inet sing-box for coexistence bypass: %v (%s)", err, strings.TrimSpace(string(sbDump)))
		}
		coexistPrefix := fmt.Sprintf("cac-ebpf-coexist-%s", markHex)
		coexistComment := fmt.Sprintf("%s-tx-%s", coexistPrefix, txID)
		for _, chain := range parseNFTPreroutingChains(string(sbDump), markHex, coexistPrefix) {
			if err := ins.insertTaggedRule("inet", "sing-box", chain, coexistComment, "meta", "mark", markHex, "accept"); err != nil {
				_ = ins.Rollback()
				return fmt.Errorf("install sing-box coexistence bypass: %w", err)
			}
		}
	}

	// 5. When deployed alongside `table inet cac_killswitch` (net-entrypoint.sh), permit
	// locally-claimed TPROXY packets (`meta mark <FWMark> socket transparent 1`) in `chain input`
	// so `iifname <lan_dev> drop` does not drop new TPROXY connections.
	if rep.HasKillswitchTable {
		ksDump, err := ins.run("", "nft", "-a", "list", "table", "inet", "cac_killswitch")
		if err != nil {
			_ = ins.Rollback()
			return fmt.Errorf("inspect table inet cac_killswitch for TPROXY input bypass: %v (%s)", err, strings.TrimSpace(string(ksDump)))
		}
		ksPrefix := fmt.Sprintf("cac-ebpf-tproxy-%s", markHex)
		ksComment := fmt.Sprintf("%s-tx-%s", ksPrefix, txID)
		if chain, needs := parseNFTKillswitchInputChain(string(ksDump), markHex, ksPrefix); needs {
			if err := ins.insertTaggedRule("inet", "cac_killswitch", chain, ksComment, "meta", "l4proto", "tcp", "meta", "mark", markHex, "socket", "transparent", "1", "accept"); err != nil {
				_ = ins.Rollback()
				return fmt.Errorf("install cac_killswitch TPROXY input rule: %w", err)
			}
		}
	}

	return nil
}

// Rollback removes only the injected coexistence/killswitch rules, nftables table, ip rule,
// and local route created by this Installer in reverse installation order.
// Failed deletions retain their tracking state so callers can safely retry Rollback().
func (ins *Installer) Rollback() error {
	var errs []string
	markHex := fmt.Sprintf("0x%x", ins.cfg.FWMark)
	tblStr := strconv.Itoa(ins.cfg.RouteTable)
	prefStr := strconv.Itoa(ins.cfg.RulePriority)

	var remainingRev []injectedNFTRule
	for i := len(ins.injectedRules) - 1; i >= 0; i-- {
		r := ins.injectedRules[i]
		// Always verify our unique transaction comment in the live chain before deleting
		// by handle so a recreated table reusing numeric handles can never lose an unrelated rule.
		listOut, listErr := ins.run("", "nft", "-a", "list", "chain", r.family, r.table, r.chain)
		if listErr != nil {
			if isNFTResourceMissing(string(listOut)) {
				continue
			}
			errs = append(errs, fmt.Sprintf("list chain %s %s/%s to verify injected rule %q: %v (%s)", r.family, r.table, r.chain, r.comment, listErr, strings.TrimSpace(string(listOut))))
			remainingRev = append(remainingRev, r)
			continue
		}
		listText := string(listOut)
		handle := extractHandleByComment(listText, r.comment)
		if handle == "" {
			// Confirm rule absence only if we got a valid chain dump without our unique transaction comment.
			if reNFTChainHeader.MatchString(listText) && !strings.Contains(listText, r.comment) {
				continue
			}
			errs = append(errs, fmt.Sprintf("unable to locate handle for injected nft rule %s %s/%s (%q)", r.family, r.table, r.chain, r.comment))
			remainingRev = append(remainingRev, r)
			continue
		}
		if out, err := ins.run("", "nft", "delete", "rule", r.family, r.table, r.chain, "handle", handle); err != nil {
			if isNFTResourceMissing(string(out)) {
				continue
			}
			errs = append(errs, fmt.Sprintf("delete injected nft rule %s %s/%s handle %s: %v (%s)", r.family, r.table, r.chain, handle, err, strings.TrimSpace(string(out))))
			r.handle = ""
			remainingRev = append(remainingRev, r)
		}
	}
	if len(remainingRev) == 0 {
		ins.injectedRules = nil
	} else {
		// Restore original insertion order so the next Rollback() still executes LIFO.
		ins.injectedRules = make([]injectedNFTRule, len(remainingRev))
		for i := range remainingRev {
			ins.injectedRules[len(remainingRev)-1-i] = remainingRev[i]
		}
	}

	if ins.nftCreated {
		if out, err := ins.run("", "nft", "delete", "table", "inet", ins.cfg.TableName); err != nil {
			if isNFTResourceMissing(string(out)) {
				ins.nftCreated = false
			} else {
				errs = append(errs, fmt.Sprintf("delete nft table %s: %v (%s)", ins.cfg.TableName, err, strings.TrimSpace(string(out))))
			}
		} else {
			ins.nftCreated = false
		}
	}
	if ins.ruleCreated {
		if out, err := ins.run("", "ip", "-4", "rule", "del", "pref", prefStr, "fwmark", markHex, "lookup", tblStr); err != nil {
			if isIPResourceMissing(string(out)) {
				ins.ruleCreated = false
			} else {
				errs = append(errs, fmt.Sprintf("delete ip rule: %v (%s)", err, strings.TrimSpace(string(out))))
			}
		} else {
			ins.ruleCreated = false
		}
	}
	if ins.routeCreated {
		if out, err := ins.run("", "ip", "-4", "route", "del", "local", "0.0.0.0/0", "dev", "lo", "table", tblStr); err != nil {
			if isIPResourceMissing(string(out)) {
				ins.routeCreated = false
			} else {
				errs = append(errs, fmt.Sprintf("delete local route: %v (%s)", err, strings.TrimSpace(string(out))))
			}
		} else {
			ins.routeCreated = false
		}
	}
	if len(errs) > 0 {
		return errors.New(strings.Join(errs, "; "))
	}
	return nil
}
