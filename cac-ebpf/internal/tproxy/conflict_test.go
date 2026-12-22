package tproxy

import (
	"errors"
	"strings"
	"testing"
)

func TestParseInterceptMode(t *testing.T) {
	for _, tc := range []struct {
		in   string
		want InterceptMode
	}{
		{"tproxy", InterceptTPROXY},
		{" TPROXY ", InterceptTPROXY},
		{"redirect", InterceptRedirect},
		{"direct", InterceptDirect},
	} {
		got, err := ParseInterceptMode(tc.in)
		if err != nil || got != tc.want {
			t.Fatalf("ParseInterceptMode(%q) = (%q, %v), want (%q, nil)", tc.in, got, err, tc.want)
		}
	}
	for _, bad := range []string{"", "bogus", "tun", "nat"} {
		if _, err := ParseInterceptMode(bad); err == nil {
			t.Fatalf("ParseInterceptMode(%q) unexpectedly succeeded", bad)
		}
	}
}

func TestRunPreflightConflictCheckFailsClosedOnProbeError(t *testing.T) {
	orig := runPreflightCmd
	defer func() { runPreflightCmd = orig }()

	runPreflightCmd = func(name string, args ...string) ([]byte, error) {
		if name == "nft" {
			return []byte("Operation not permitted"), errors.New("exit status 1")
		}
		return []byte("0:\tfrom all lookup local\n"), nil
	}

	rep, err := RunPreflightConflictCheck(DefaultConflictConfig())
	if err == nil {
		t.Fatal("expected fail-closed error when nft probe fails")
	}
	if !rep.ProbeFailed || !rep.HasConflicts() {
		t.Fatalf("expected ProbeFailed=true and HasConflicts=true, got %+v", rep)
	}
	if !strings.Contains(strings.Join(rep.Details, "; "), "nft list tables failed") {
		t.Fatalf("expected diagnostic detail mentioning nft failure, got %v", rep.Details)
	}
}

func TestInspectRulesDetectsSingBoxAndMarkCollisions(t *testing.T) {
	nftSample := `table inet cac_killswitch
table inet sing-box
table inet cac_ssh_bypass
`
	ipRulesSample := `0:	from all lookup local
85:	from 192.168.97.2 ipproto tcp sport 22 lookup 100
9000:	from all fwmark 0x2024 goto 9002
9001:	from all fwmark 0x2023 lookup 2022
32766:	from all lookup main
`

	// Standalone mode flags table inet sing-box
	rep := InspectRules(nftSample, ipRulesSample, DefaultConflictConfig())
	if !rep.HasSingBoxTable {
		t.Fatal("expected HasSingBoxTable=true")
	}
	if !rep.HasConflicts() {
		t.Fatal("expected conflict in standalone mode when table inet sing-box exists")
	}

	// Coexist mode with disjoint mark/table passes
	coexist := DefaultConflictConfig()
	coexist.AllowCoexist = true
	rep2 := InspectRules(nftSample, ipRulesSample, coexist)
	if rep2.HasConflicts() {
		t.Fatalf("unexpected conflicts in coexist mode: %v", rep2.Details)
	}

	// Colliding fwmark / route table always flagged
	bad := ConflictCheckConfig{FWMark: 0x2023, RouteTable: 2022, AllowCoexist: true}
	rep3 := InspectRules(nftSample, ipRulesSample, bad)
	if !rep3.ConflictingMark || !rep3.ConflictingTbl || !rep3.HasConflicts() {
		t.Fatalf("expected mark & table collision, got %+v", rep3)
	}

	// Reserved route table ranges (100..199, 253..255) and negative tables are rejected even if absent from ip rule show.
	for _, tbl := range []int{-5, 100, 150, 199, 253, 254, 255, 2022} {
		repTbl := InspectRules("", "0:\tfrom all lookup local\n", ConflictCheckConfig{
			FWMark:       0x2080,
			RouteTable:   tbl,
			AllowCoexist: true,
		})
		if !repTbl.ConflictingTbl || !repTbl.HasConflicts() {
			t.Fatalf("expected reserved/invalid route table %d to conflict, got %+v", tbl, repTbl)
		}
	}

	// M3: Pre-existing target nftables table must be rejected so Install() never flushes/overwrites it.
	repTarget := InspectRules("table inet cac_ebpf_tproxy\n", "0:\tfrom all lookup local\n", DefaultConflictConfig())
	if !repTarget.HasTargetTable || !repTarget.HasConflicts() {
		t.Fatalf("expected pre-existing target nftables table conflict, got %+v", repTarget)
	}

	// P2 #9: Masked fwmark selector overlapping our target mark (0x2000/0xff00 matches 0x2080) must conflict.
	repMasked := InspectRules("", "0:\tfrom all lookup local\n50:\tfrom all fwmark 0x2000/0xff00 lookup 500\n", DefaultConflictConfig())
	if !repMasked.ConflictingMark || !repMasked.HasConflicts() {
		t.Fatalf("expected masked fwmark 0x2000/0xff00 to overlap 0x2080, got %+v", repMasked)
	}
	// Non-overlapping masked selector (0x3000/0xff00 does not match 0x2080) must pass.
	repDisjointMask := InspectRules("", "0:\tfrom all lookup local\n50:\tfrom all fwmark 0x3000/0xff00 lookup 500\n", DefaultConflictConfig())
	if repDisjointMask.ConflictingMark || repDisjointMask.HasConflicts() {
		t.Fatalf("expected disjoint masked fwmark 0x3000/0xff00 not to conflict, got %+v", repDisjointMask)
	}
}

func TestRunPreflightDetectsExistingRoutesAndTreatsMissingFIBTableAsEmpty(t *testing.T) {
	orig := runPreflightCmd
	defer func() { runPreflightCmd = orig }()

	// 1. Existing unreferenced route in target table must be flagged as conflict.
	runPreflightCmd = func(name string, args ...string) ([]byte, error) {
		if name == "nft" {
			return []byte(""), nil
		}
		if name == "ip" && len(args) >= 3 && args[1] == "rule" {
			return []byte("0:\tfrom all lookup local\n"), nil
		}
		if name == "ip" && len(args) >= 4 && args[1] == "route" && args[2] == "show" {
			return []byte("default via 10.0.0.1 dev eth0\n"), nil
		}
		return nil, nil
	}
	rep, err := RunPreflightConflictCheck(DefaultConflictConfig())
	if err != nil {
		t.Fatalf("unexpected probe error: %v", err)
	}
	if !rep.HasExistingRoutes || !rep.ConflictingTbl || !rep.HasConflicts() {
		t.Fatalf("expected existing route conflict, got %+v", rep)
	}

	// 2. "FIB table does not exist" on empty custom table is NOT a conflict or probe failure.
	runPreflightCmd = func(name string, args ...string) ([]byte, error) {
		if name == "ip" && len(args) >= 4 && args[1] == "route" && args[2] == "show" {
			return []byte("Error: ipv4: FIB table does not exist.\n"), errors.New("exit status 2")
		}
		return []byte(""), nil
	}
	repEmpty, errEmpty := RunPreflightConflictCheck(DefaultConflictConfig())
	if errEmpty != nil || repEmpty.HasConflicts() {
		t.Fatalf("expected missing FIB table to be treated as clean/empty, got rep=%+v err=%v", repEmpty, errEmpty)
	}
}
