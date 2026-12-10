package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestResolveSSHTarget_SpecsAndConfig(t *testing.T) {
	tmp := t.TempDir()
	cfgPath := filepath.Join(tmp, "config")
	cfgContent := `
Host prod-ignore
  HostName 9.9.9.9

Host cac-* !cac-skip
  HostName 192.168.31.173
  User remoteuser
  Port 2222
  IdentityFile ~/.ssh/id_lan

Host *
  User fallbackuser
  Port 2200
`
	if err := os.WriteFile(cfgPath, []byte(cfgContent), 0600); err != nil {
		t.Fatal(err)
	}

	// Alias match in ~/.ssh/config
	res, err := ResolveSSHTarget("cac-box", "", 0, "", cfgPath)
	if err != nil {
		t.Fatalf("ResolveSSHTarget alias: %v", err)
	}
	if res.Host != "192.168.31.173" || res.Port != 2222 || res.User != "remoteuser" {
		t.Fatalf("unexpected resolved config: %+v", res)
	}
	if len(res.IdentityFiles) == 0 {
		t.Fatalf("expected IdentityFile from config")
	}

	// Negated host skips cac-* block and falls back to *
	resNeg, err := ResolveSSHTarget("cac-skip", "", 0, "", cfgPath)
	if err != nil {
		t.Fatalf("ResolveSSHTarget negated: %v", err)
	}
	if resNeg.Port != 2200 || resNeg.User != "fallbackuser" {
		t.Fatalf("unexpected negated resolution: %+v", resNeg)
	}

	// Explicit user@host:port overrides config
	resExp, err := ResolveSSHTarget("alice@10.0.0.5:3022", "", 0, "", cfgPath)
	if err != nil {
		t.Fatalf("ResolveSSHTarget explicit: %v", err)
	}
	if resExp.Host != "10.0.0.5" || resExp.Port != 3022 || resExp.User != "alice" {
		t.Fatalf("unexpected explicit resolution: %+v", resExp)
	}

	// ssh:// URI + missing ssh config defaults to cherny:22
	resURI, err := ResolveSSHTarget("ssh://192.168.1.50:2222", "", 0, "", filepath.Join(tmp, "missing"))
	if err != nil {
		t.Fatalf("ResolveSSHTarget ssh://: %v", err)
	}
	if resURI.Host != "192.168.1.50" || resURI.Port != 2222 || resURI.User != "cherny" {
		t.Fatalf("unexpected URI resolution: %+v", resURI)
	}
}
