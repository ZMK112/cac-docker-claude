package tproxy

import (
	"fmt"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
)

// ParseInterceptMode validates and normalizes an intercept mode flag.
func ParseInterceptMode(raw string) (InterceptMode, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case string(InterceptTPROXY):
		return InterceptTPROXY, nil
	case string(InterceptRedirect):
		return InterceptRedirect, nil
	case string(InterceptDirect):
		return InterceptDirect, nil
	default:
		return "", fmt.Errorf("unknown intercept mode %q (want tproxy, redirect, or direct)", raw)
	}
}

// DefaultTableName is the default nftables inet table claimed by cac-ebpf TPROXY.
const DefaultTableName = "cac_ebpf_tproxy"

// ConflictReport summarizes pre-existing nftables / ip rule / route table conflicts detected
// before installing TPROXY or REDIRECT interception rules (design doc §2.2).
type ConflictReport struct {
	HasSingBoxTable    bool
	HasKillswitchTable bool
	HasSSHBypass       bool
	HasTargetTable     bool
	HasExistingRoutes  bool
	ConflictingMark    bool
	ConflictingTbl     bool
	ProbeFailed        bool
	Details            []string
}

// HasConflicts reports whether any blocking conflict or preflight probe error was detected.
func (r ConflictReport) HasConflicts() bool {
	return r.ProbeFailed || len(r.Details) > 0
}

// ConflictCheckConfig specifies the table, mark, and routing table that cac-ebpf intends to claim.
type ConflictCheckConfig struct {
	TableName    string // e.g. cac_ebpf_tproxy (defaults to DefaultTableName when empty)
	FWMark       uint32 // e.g. 0x2080 (must not collide with SSH 0x1022 or sing-box 0x2023/0x2024)
	RouteTable   int    // e.g. 2080 (must not collide with SSH table 100+ or sing-box 2022)
	AllowCoexist bool   // If false (standalone mode), table inet sing-box is flagged as conflict
}

// DefaultConflictConfig picks marks/tables disjoint from net-entrypoint.sh (0x1022 / table 100+)
// and sing-box auto_redirect (0x2023 / 0x2024 / table 2022).
func DefaultConflictConfig() ConflictCheckConfig {
	return ConflictCheckConfig{
		TableName:    DefaultTableName,
		FWMark:       0x2080,
		RouteTable:   2080,
		AllowCoexist: false,
	}
}

var (
	reFWMark   = regexp.MustCompile(`fwmark\s+(0x[0-9a-fA-F]+|[0-9]+)(?:/(0x[0-9a-fA-F]+|[0-9]+))?`)
	reLookup   = regexp.MustCompile(`lookup\s+([0-9]+)`)
	reNFTTable = regexp.MustCompile(`(?m)^table\s+(inet|ip|ip6)\s+([A-Za-z0-9_-]+)`)
)

// InspectRules parses nftables ruleset text and `ip -4 rule show` output for conflicts.
// Kept pure so unit tests can exhaustively verify real gateway rulesets without CAP_NET_ADMIN.
func InspectRules(nftRuleset, ipRules string, cfg ConflictCheckConfig) ConflictReport {
	var rep ConflictReport
	targetTable := strings.TrimSpace(cfg.TableName)
	if targetTable == "" {
		targetTable = DefaultTableName
	}

	for _, m := range reNFTTable.FindAllStringSubmatch(nftRuleset, -1) {
		family, name := m[1], m[2]
		if family == "inet" && name == "sing-box" {
			rep.HasSingBoxTable = true
			if !cfg.AllowCoexist {
				rep.Details = append(rep.Details, "detected existing 'table inet sing-box' (auto_redirect conflict in standalone mode)")
			}
		}
		if family == "inet" && name == "cac_killswitch" {
			rep.HasKillswitchTable = true
		}
		if name == "cac_ssh_bypass" {
			rep.HasSSHBypass = true
		}
		if family == "inet" && name == targetTable {
			rep.HasTargetTable = true
			rep.Details = append(rep.Details, fmt.Sprintf("detected existing 'table inet %s' (refusing to overwrite pre-existing nftables table)", targetTable))
		}
	}

	if cfg.FWMark == 0x1022 || cfg.FWMark == 0x2023 || cfg.FWMark == 0x2024 {
		rep.ConflictingMark = true
		rep.Details = append(rep.Details, fmt.Sprintf("fwmark 0x%x collides with reserved gateway/sing-box mark", cfg.FWMark))
	}
	if cfg.RouteTable < 0 {
		rep.ConflictingTbl = true
		rep.Details = append(rep.Details, fmt.Sprintf("route table %d must be positive", cfg.RouteTable))
	} else if isReservedRouteTable(cfg.RouteTable) {
		rep.ConflictingTbl = true
		rep.Details = append(rep.Details, fmt.Sprintf("route table %d collides with reserved SSH(100-199), kernel(253-255), or sing-box(2022) table", cfg.RouteTable))
	}

	for _, line := range strings.Split(ipRules, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if m := reFWMark.FindStringSubmatch(line); len(m) >= 2 {
			if val, err := strconv.ParseUint(m[1], 0, 32); err == nil {
				mask := uint32(0xffffffff)
				if len(m) >= 3 && m[2] != "" {
					if parsedMask, merr := strconv.ParseUint(m[2], 0, 32); merr == nil {
						mask = uint32(parsedMask)
					}
				}
				isInverted := strings.Contains(line, "\tnot ") || strings.Contains(line, " not ")
				matchesMark := (cfg.FWMark & mask) == (uint32(val) & mask)
				if isInverted {
					matchesMark = !matchesMark
				}
				if matchesMark {
					rep.ConflictingMark = true
					rep.Details = append(rep.Details, fmt.Sprintf("ip rule selector overlaps fwmark 0x%x: %s", cfg.FWMark, line))
				}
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

func isEmptyRouteTableOutput(out string) bool {
	low := strings.ToLower(out)
	return strings.Contains(low, "fib table does not exist") ||
		strings.Contains(low, "table does not exist") ||
		strings.Contains(low, "does not exist") ||
		strings.Contains(low, "no such process")
}

// InspectRouteTable records a conflict if `ip -4 route show table <tableID>` returned
// any pre-existing routes that cac-ebpf does not own.
func InspectRouteTable(routeOut string, table int, rep *ConflictReport) {
	trimmed := strings.TrimSpace(routeOut)
	if trimmed == "" {
		return
	}
	rep.HasExistingRoutes = true
	rep.ConflictingTbl = true
	firstLine := strings.SplitN(trimmed, "\n", 2)[0]
	rep.Details = append(rep.Details, fmt.Sprintf("route table %d already contains existing route(s) (refusing to overwrite): %s", table, firstLine))
}

var runPreflightCmd = func(name string, args ...string) ([]byte, error) {
	return exec.Command(name, args...).CombinedOutput()
}

// RunPreflightConflictCheck executes `nft list tables`, `ip -4 rule show`, and `ip -4 route show table <N>`
// on the local netns. Fails closed (sets ProbeFailed and returns an error) if any probe cannot be executed,
// so missing CAP_NET_ADMIN or missing nft/ip binaries never silently bypass conflict detection.
func RunPreflightConflictCheck(cfg ConflictCheckConfig) (ConflictReport, error) {
	var (
		nftOut, ipOut, routeOut string
		probeErrs               []string
	)
	if out, err := runPreflightCmd("nft", "list", "tables"); err != nil {
		msg := strings.TrimSpace(string(out))
		if msg != "" {
			probeErrs = append(probeErrs, fmt.Sprintf("nft list tables failed (%v: %s)", err, msg))
		} else {
			probeErrs = append(probeErrs, fmt.Sprintf("nft list tables failed (%v)", err))
		}
	} else {
		nftOut = string(out)
	}
	if out, err := runPreflightCmd("ip", "-4", "rule", "show"); err != nil {
		msg := strings.TrimSpace(string(out))
		if msg != "" {
			probeErrs = append(probeErrs, fmt.Sprintf("ip -4 rule show failed (%v: %s)", err, msg))
		} else {
			probeErrs = append(probeErrs, fmt.Sprintf("ip -4 rule show failed (%v)", err))
		}
	} else {
		ipOut = string(out)
	}
	if cfg.RouteTable > 0 && !isReservedRouteTable(cfg.RouteTable) {
		tblStr := strconv.Itoa(cfg.RouteTable)
		if out, err := runPreflightCmd("ip", "-4", "route", "show", "table", tblStr); err != nil {
			if !isEmptyRouteTableOutput(string(out)) {
				msg := strings.TrimSpace(string(out))
				if msg != "" {
					probeErrs = append(probeErrs, fmt.Sprintf("ip -4 route show table %s failed (%v: %s)", tblStr, err, msg))
				} else {
					probeErrs = append(probeErrs, fmt.Sprintf("ip -4 route show table %s failed (%v)", tblStr, err))
				}
			}
		} else {
			routeOut = string(out)
		}
	}

	rep := InspectRules(nftOut, ipOut, cfg)
	if cfg.RouteTable > 0 && !isReservedRouteTable(cfg.RouteTable) {
		InspectRouteTable(routeOut, cfg.RouteTable, &rep)
	}
	if len(probeErrs) > 0 {
		rep.ProbeFailed = true
		rep.Details = append(rep.Details, probeErrs...)
		return rep, fmt.Errorf("preflight probe failed: %s", strings.Join(probeErrs, "; "))
	}
	return rep, nil
}
