package tproxy

import (
	"fmt"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
)

// ConflictReport summarizes pre-existing nftables / ip rule conflicts detected
// before installing TPROXY or REDIRECT interception rules (design doc §2.2).
type ConflictReport struct {
	HasSingBoxTable bool
	HasSSHBypass    bool
	ConflictingMark bool
	ConflictingTbl  bool
	Details         []string
}

// HasConflicts reports whether any blocking conflict was detected.
func (r ConflictReport) HasConflicts() bool {
	return len(r.Details) > 0
}

// ConflictCheckConfig specifies the mark and routing table that cac-ebpf intends to claim.
type ConflictCheckConfig struct {
	FWMark         uint32 // e.g. 0x2080 (must not collide with SSH 0x1022 or sing-box 0x2023/0x2024)
	RouteTable     int    // e.g. 2080 (must not collide with SSH table 100+ or sing-box 2022)
	AllowCoexist   bool   // If false (standalone mode), table inet sing-box is flagged as conflict
}

// DefaultConflictConfig picks marks/tables disjoint from net-entrypoint.sh (0x1022 / table 100+)
// and sing-box auto_redirect (0x2023 / 0x2024 / table 2022).
func DefaultConflictConfig() ConflictCheckConfig {
	return ConflictCheckConfig{
		FWMark:       0x2080,
		RouteTable:   2080,
		AllowCoexist: false,
	}
}

var (
	reFWMark   = regexp.MustCompile(`fwmark\s+(0x[0-9a-fA-F]+|[0-9]+)`)
	reLookup   = regexp.MustCompile(`lookup\s+([0-9]+)`)
	reNFTTable = regexp.MustCompile(`(?m)^table\s+(inet|ip|ip6)\s+([A-Za-z0-9_-]+)`)
)

// InspectRules parses nftables ruleset text and `ip -4 rule show` output for conflicts.
// Kept pure so unit tests can exhaustively verify real gateway rulesets without CAP_NET_ADMIN.
func InspectRules(nftRuleset, ipRules string, cfg ConflictCheckConfig) ConflictReport {
	var rep ConflictReport

	for _, m := range reNFTTable.FindAllStringSubmatch(nftRuleset, -1) {
		family, name := m[1], m[2]
		if family == "inet" && name == "sing-box" {
			rep.HasSingBoxTable = true
			if !cfg.AllowCoexist {
				rep.Details = append(rep.Details, "detected existing 'table inet sing-box' (auto_redirect conflict in standalone mode)")
			}
		}
		if name == "cac_ssh_bypass" {
			rep.HasSSHBypass = true
		}
	}

	if cfg.FWMark == 0x1022 || cfg.FWMark == 0x2023 || cfg.FWMark == 0x2024 {
		rep.ConflictingMark = true
		rep.Details = append(rep.Details, fmt.Sprintf("fwmark 0x%x collides with reserved gateway/sing-box mark", cfg.FWMark))
	}
	if cfg.RouteTable == 100 || cfg.RouteTable == 2022 {
		rep.ConflictingTbl = true
		rep.Details = append(rep.Details, fmt.Sprintf("route table %d collides with reserved SSH(100) or sing-box(2022) table", cfg.RouteTable))
	}

	for _, line := range strings.Split(ipRules, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if m := reFWMark.FindStringSubmatch(line); len(m) == 2 {
			if val, err := strconv.ParseUint(m[1], 0, 32); err == nil && uint32(val) == cfg.FWMark {
				rep.ConflictingMark = true
				rep.Details = append(rep.Details, fmt.Sprintf("ip rule already uses fwmark 0x%x: %s", cfg.FWMark, line))
			}
		}
		if m := reLookup.FindStringSubmatch(line); len(m) == 2 {
			if val, err := strconv.Atoi(m[1]); err == nil && val == cfg.RouteTable {
				rep.ConflictingTbl = true
				rep.Details = append(rep.Details, fmt.Sprintf("ip rule already uses route table %d: %s", cfg.RouteTable, line))
			}
		}
	}

	return rep
}

// RunPreflightConflictCheck executes `nft list tables` and `ip -4 rule show` on the local netns.
func RunPreflightConflictCheck(cfg ConflictCheckConfig) (ConflictReport, error) {
	var nftOut, ipOut string
	if out, err := exec.Command("nft", "list", "tables").CombinedOutput(); err == nil {
		nftOut = string(out)
	}
	if out, err := exec.Command("ip", "-4", "rule", "show").CombinedOutput(); err == nil {
		ipOut = string(out)
	}
	return InspectRules(nftOut, ipOut, cfg), nil
}
