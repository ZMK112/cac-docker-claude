package tproxy

import (
	"bytes"
	"errors"
	"fmt"
	"net/netip"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
)

var validNFTIdentifier = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_-]{0,63}$`)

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
	if c.RouteTable == 0 {
		c.RouteTable = DefaultConflictConfig().RouteTable
	}
	if c.RulePriority <= 0 {
		c.RulePriority = 90
	}
	if c.FWMark == 0x1022 || c.FWMark == 0x2023 || c.FWMark == 0x2024 {
		return fmt.Errorf("fwmark 0x%x collides with reserved gateway/sing-box mark", c.FWMark)
	}
	if c.RouteTable == 100 || c.RouteTable == 2022 {
		return fmt.Errorf("route table %d collides with reserved SSH/sing-box table", c.RouteTable)
	}
	if c.OutboundMark != 0 && c.OutboundMark == c.FWMark {
		return fmt.Errorf("outbound mark 0x%x must differ from TPROXY fwmark", c.OutboundMark)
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
	fmt.Fprintf(&b, "table inet %s {\n", cfg.TableName)
	b.WriteString("  chain prerouting {\n")
	// Priority mangle (-150) runs before filter (0) and dstnat (-100), keeping TPROXY cleanly layered.
	b.WriteString("    type filter hook prerouting priority mangle; policy accept;\n")
	b.WriteString("    iifname \"lo\" return\n")
	b.WriteString("    meta mark 0x1022 return\n")
	b.WriteString("    meta mark 0x2023 return\n")
	b.WriteString("    meta mark 0x2024 return\n")
	if cfg.OutboundMark != 0 {
		fmt.Fprintf(&b, "    meta mark 0x%x return\n", cfg.OutboundMark)
	}
	// Existing transparent sockets bypass re-interception and carry FWMark directly into local delivery.
	fmt.Fprintf(&b, "    meta l4proto tcp socket transparent 1 meta mark set 0x%x accept\n", cfg.FWMark)
	// Bypass link-local/loopback/multicast/broadcast destinations at the kernel boundary as defense-in-depth.
	b.WriteString("    ip daddr { 127.0.0.0/8, 169.254.0.0/16, 224.0.0.0/4, 240.0.0.0/4 } return\n")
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

// Installer manages atomic installation and deterministic rollback of nftables TPROXY
// rules and Linux policy routing objects created for this process.
type Installer struct {
	cfg           InstallConfig
	run           cmdRunner
	routeCreated  bool
	ruleCreated   bool
	nftCreated    bool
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

// Install verifies preflight conflicts and installs policy route, ip rule, and nftables table.
// Any intermediate failure triggers an immediate atomic rollback of only the objects created in this call.
func (ins *Installer) Install() error {
	rules, err := RenderNFTablesRules(ins.cfg)
	if err != nil {
		return err
	}

	markHex := fmt.Sprintf("0x%x", ins.cfg.FWMark)
	tblStr := strconv.Itoa(ins.cfg.RouteTable)
	prefStr := strconv.Itoa(ins.cfg.RulePriority)

	// 1. Add local delivery route for TPROXY table.
	if out, err := ins.run("", "ip", "-4", "route", "replace", "local", "0.0.0.0/0", "dev", "lo", "table", tblStr); err != nil {
		return fmt.Errorf("install TPROXY local route (table %s): %v (%s)", tblStr, err, strings.TrimSpace(string(out)))
	}
	ins.routeCreated = true

	// 2. Add ip rule routing marked packets into TPROXY table.
	if out, err := ins.run("", "ip", "-4", "rule", "add", "pref", prefStr, "fwmark", markHex, "lookup", tblStr); err != nil {
		_ = ins.Rollback()
		return fmt.Errorf("install TPROXY ip rule (fwmark %s -> table %s): %v (%s)", markHex, tblStr, err, strings.TrimSpace(string(out)))
	}
	ins.ruleCreated = true

	// 3. Load nftables TPROXY table atomically via `nft -f -`.
	if out, err := ins.run(rules, "nft", "-f", "-"); err != nil {
		_ = ins.Rollback()
		return fmt.Errorf("install nftables table inet %s: %v (%s)", ins.cfg.TableName, err, strings.TrimSpace(string(out)))
	}
	ins.nftCreated = true
	return nil
}

// Rollback removes only the nftables table, ip rule, and local route created by this Installer
// in reverse installation order. Safe to call multiple times.
func (ins *Installer) Rollback() error {
	var errs []string
	markHex := fmt.Sprintf("0x%x", ins.cfg.FWMark)
	tblStr := strconv.Itoa(ins.cfg.RouteTable)
	prefStr := strconv.Itoa(ins.cfg.RulePriority)

	if ins.nftCreated {
		if out, err := ins.run("", "nft", "delete", "table", "inet", ins.cfg.TableName); err != nil {
			errs = append(errs, fmt.Sprintf("delete nft table %s: %v (%s)", ins.cfg.TableName, err, strings.TrimSpace(string(out))))
		}
		ins.nftCreated = false
	}
	if ins.ruleCreated {
		if out, err := ins.run("", "ip", "-4", "rule", "del", "pref", prefStr, "fwmark", markHex, "lookup", tblStr); err != nil {
			errs = append(errs, fmt.Sprintf("delete ip rule: %v (%s)", err, strings.TrimSpace(string(out))))
		}
		ins.ruleCreated = false
	}
	if ins.routeCreated {
		if out, err := ins.run("", "ip", "-4", "route", "del", "local", "0.0.0.0/0", "dev", "lo", "table", tblStr); err != nil {
			errs = append(errs, fmt.Sprintf("delete local route: %v (%s)", err, strings.TrimSpace(string(out))))
		}
		ins.routeCreated = false
	}
	if len(errs) > 0 {
		return errors.New(strings.Join(errs, "; "))
	}
	return nil
}
