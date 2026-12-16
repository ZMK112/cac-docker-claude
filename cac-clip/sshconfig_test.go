package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestResolveSSHTarget_SpecsAndConfig(t *testing.T) {
	tmp := t.TempDir()
	incDir := filepath.Join(tmp, "conf.d")
	if err := os.MkdirAll(incDir, 0700); err != nil {
		t.Fatal(err)
	}
	incFile := filepath.Join(incDir, "10-jump.conf")
	incContent := `
Host inc-alias
  HostName 10.20.30.40
  User incuser
  Port 2202
  ProxyJump bastion.internal
  HostKeyAlias inc-hostkey-alias
  IdentityAgent /tmp/inc-agent.sock
`
	if err := os.WriteFile(incFile, []byte(incContent), 0600); err != nil {
		t.Fatal(err)
	}

	cfgPath := filepath.Join(tmp, "config")
	cfgContent := `
Include conf.d/*.conf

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

	// Include directive resolution
	resInc, err := ResolveSSHTarget("inc-alias", "", 0, "", cfgPath)
	if err != nil {
		t.Fatalf("ResolveSSHTarget include: %v", err)
	}
	if resInc.Host != "10.20.30.40" || resInc.Port != 2202 || resInc.User != "incuser" || resInc.OriginalAlias != "inc-alias" {
		t.Fatalf("unexpected Include resolution: %+v", resInc)
	}
	if resInc.ExplicitUser != "" || resInc.ExplicitPort != 0 {
		t.Fatalf("expected ExplicitUser/ExplicitPort to stay unset for bare alias, got %+v", resInc)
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
	if resExp.Host != "10.0.0.5" || resExp.Port != 3022 || resExp.User != "alice" || resExp.ExplicitUser != "alice" || resExp.ExplicitPort != 3022 {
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

	// Option-injection host/user starting with '-' must be rejected
	if _, err := ResolveSSHTarget("-oProxyCommand=evil", "", 0, "", cfgPath); err == nil {
		t.Fatalf("expected leading '-' host to be rejected")
	}
	if _, err := ResolveSSHTarget("cac-box", "-oEvil=1", 0, "", cfgPath); err == nil {
		t.Fatalf("expected leading '-' user to be rejected")
	}
}

func TestSystemSSHSender_PreservesAliasAndConfigWithSSHG(t *testing.T) {
	tmp := t.TempDir()
	incDir := filepath.Join(tmp, "conf.d")
	if err := os.MkdirAll(incDir, 0700); err != nil {
		t.Fatal(err)
	}
	incFile := filepath.Join(incDir, "alias.conf")
	incContent := `
Host my-cac-alias
  HostName 192.0.2.55
  User aliasuser
  Port 2299
  ProxyJump jump.example.internal
  HostKeyAlias verified-cac-alias
  IdentityAgent /tmp/custom-agent.sock
  RequestTTY force
`
	if err := os.WriteFile(incFile, []byte(incContent), 0600); err != nil {
		t.Fatal(err)
	}
	cfgPath := filepath.Join(tmp, "ssh_config")
	cfgContent := "Include " + incFile + "\n"
	if err := os.WriteFile(cfgPath, []byte(cfgContent), 0600); err != nil {
		t.Fatal(err)
	}

	senderAny, err := NewSSHSender(SSHConfig{
		Target:        "my-cac-alias",
		SSHConfigPath: cfgPath,
		UseSystemSSH:  true,
	})
	if err != nil {
		t.Fatalf("NewSSHSender: %v", err)
	}
	sysSender, ok := senderAny.(*SystemSSHSender)
	if !ok {
		t.Fatalf("expected *SystemSSHSender, got %T", senderAny)
	}

	args := sysSender.sshArgs("sh -c 'echo ok'")
	// Must force -T, pass -F, keep raw alias, and NOT inject -p 22 or -l cherny.
	hasT := false
	for _, a := range args {
		if a == "-T" {
			hasT = true
		}
		if a == "-p" || a == "-l" {
			t.Fatalf("unexpected override flag %q in args: %v", a, args)
		}
		if strings.Contains(a, "192.0.2.55") {
			t.Fatalf("SystemSSHSender must pass raw alias, not resolved HostName: %v", args)
		}
	}
	if !hasT {
		t.Fatalf("expected -T in sshArgs: %v", args)
	}

	sshBin, err := exec.LookPath("ssh")
	if err != nil {
		return
	}
	evalArgs := append([]string{"-G"}, sysSender.sshArgs("")...)
	outBytes, err := exec.Command(sshBin, evalArgs...).CombinedOutput()
	if err != nil {
		t.Fatalf("ssh -G %v failed: %v\n%s", evalArgs, err, string(outBytes))
	}
	out := string(outBytes)
	for _, want := range []string{
		"hostname 192.0.2.55",
		"user aliasuser",
		"port 2299",
		"proxyjump jump.example.internal",
		"hostkeyalias verified-cac-alias",
		"identityagent /tmp/custom-agent.sock",
	} {
		if !strings.Contains(strings.ToLower(out), strings.ToLower(want)) {
			t.Fatalf("ssh -G output missing %q:\n%s", want, out)
		}
	}
	lowerOut := strings.ToLower(out)
	if !strings.Contains(lowerOut, "requesttty false") && !strings.Contains(lowerOut, "requesttty no") {
		t.Fatalf("ssh -G output expected requesttty false/no with -T:\n%s", out)
	}
}

func TestSystemSSHSender_HostKeyIgnoreAndKnownHostsQuoting(t *testing.T) {
	// 1. HostKeyIgnore must NOT emit UserKnownHostsFile=<path> before UserKnownHostsFile=none.
	sAny, err := NewSSHSender(SSHConfig{
		Target:         "alice@192.0.2.10:2222",
		SSHConfigPath:  "/dev/null",
		KnownHostsPath: "/tmp/my known_hosts",
		HostKeyMode:    HostKeyIgnore,
		UseSystemSSH:   true,
	})
	if err != nil {
		t.Fatalf("NewSSHSender(ignore): %v", err)
	}
	args := sAny.(*SystemSSHSender).sshArgs("")
	joined := strings.Join(args, " ")
	if strings.Contains(joined, "my known_hosts") {
		t.Fatalf("HostKeyIgnore leaked UserKnownHostsFile path before none: %v", args)
	}
	if !strings.Contains(joined, "UserKnownHostsFile=none") {
		t.Fatalf("HostKeyIgnore missing UserKnownHostsFile=none: %v", args)
	}

	// 2. Non-ignore mode quotes KnownHostsPath with spaces and rejects embedded quotes/newlines.
	sSpace, err := NewSSHSender(SSHConfig{
		Target:         "alice@192.0.2.10:2222",
		SSHConfigPath:  "/dev/null",
		KnownHostsPath: "/tmp/my dir/known_hosts",
		HostKeyMode:    HostKeyStrict,
		UseSystemSSH:   true,
	})
	if err != nil {
		t.Fatalf("NewSSHSender(space): %v", err)
	}
	spaceArgs := strings.Join(sSpace.(*SystemSSHSender).sshArgs(""), " ")
	if !strings.Contains(spaceArgs, `UserKnownHostsFile="/tmp/my dir/known_hosts"`) {
		t.Fatalf("expected quoted UserKnownHostsFile for path with space, got: %s", spaceArgs)
	}

	if _, err := NewSSHSender(SSHConfig{
		Target:         "alice@192.0.2.10:2222",
		KnownHostsPath: `/tmp/bad"quote`,
		UseSystemSSH:   true,
	}); err == nil {
		t.Fatalf("expected quote in KnownHostsPath to be rejected")
	}

	// 3. DockerSender rejects leading '-' option injection in container name or user.
	if _, err := NewDockerSender(DockerConfig{Container: "--privileged"}); err == nil {
		t.Fatalf("expected leading '-' docker container name to be rejected")
	}
	if _, err := NewDockerSender(DockerConfig{Container: "boris-main", User: "-e"}); err == nil {
		t.Fatalf("expected leading '-' docker user to be rejected")
	}
}

func TestSplitSSHConfigWords_QuotedSpaces(t *testing.T) {
	key, val, ok := splitSSHConfigDirective(`Include "/Users/John Doe/.ssh/conf.d/*.conf"  'other path/a.conf'  plain.conf`)
	if !ok || key != "Include" {
		t.Fatalf("splitSSHConfigDirective failed: key=%q val=%q ok=%v", key, val, ok)
	}
	got := splitSSHConfigWords(val)
	want := []string{"/Users/John Doe/.ssh/conf.d/*.conf", "other path/a.conf", "plain.conf"}
	if len(got) != len(want) {
		t.Fatalf("got %d words (%q), want %d (%q)", len(got), got, len(want), want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("word[%d] = %q, want %q", i, got[i], want[i])
		}
	}
}

func TestResolveSSHConfig_StripsInlineCommentsPreservingQuotes(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "config")
	content := strings.Join([]string{
		"Host devbox # alias comment",
		"  HostName 192.168.31.100 # LAN host",
		"  User cherny # container user",
		"  Port 2222 # ssh port",
		`  IdentityFile "/tmp/keys/my#key" # trailing comment`,
		"",
	}, "\n")
	if err := os.WriteFile(cfgPath, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
	res, err := ResolveSSHTarget("devbox", "", 0, "", cfgPath)
	if err != nil {
		t.Fatalf("ResolveSSHTarget failed: %v", err)
	}
	if res.Host != "192.168.31.100" || res.User != "cherny" || res.Port != 2222 {
		t.Fatalf("unexpected resolved target: host=%q user=%q port=%d", res.Host, res.User, res.Port)
	}
	if len(res.IdentityFiles) != 1 || res.IdentityFiles[0] != "/tmp/keys/my#key" {
		t.Fatalf("expected quoted '#' preserved in IdentityFile, got %q", res.IdentityFiles)
	}
}

func TestResolveSSHConfig_ConditionalIncludeIntersectsInnerHostWildcard(t *testing.T) {
	dir := t.TempDir()
	confD := filepath.Join(dir, "conf.d")
	if err := os.MkdirAll(confD, 0700); err != nil {
		t.Fatal(err)
	}
	incContent := strings.Join([]string{
		"Host *",
		"  User staging-user",
		"  Port 2244",
		"Host *-eu",
		"  HostName 10.77.0.5",
		"",
	}, "\n")
	if err := os.WriteFile(filepath.Join(confD, "staging.conf"), []byte(incContent), 0600); err != nil {
		t.Fatal(err)
	}
	mainContent := strings.Join([]string{
		"Host staging-*",
		"  Include conf.d/*.conf",
		"",
		"Host prod-1",
		"  HostName 10.88.0.1",
		"",
	}, "\n")
	cfgPath := filepath.Join(dir, "config")
	if err := os.WriteFile(cfgPath, []byte(mainContent), 0600); err != nil {
		t.Fatal(err)
	}

	// Non-matching host `prod-1` must NOT inherit inner `Host *` from conditional Include.
	prod, err := ResolveSSHTarget("prod-1", "", 0, "", cfgPath)
	if err != nil {
		t.Fatalf("ResolveSSHTarget(prod-1): %v", err)
	}
	if prod.User != "cherny" || prod.Port != 22 || prod.Host != "10.88.0.1" {
		t.Fatalf("conditional Include leaked inner Host * to prod-1: %+v", prod)
	}

	// Matching host `staging-eu` inherits both inner `Host *` and inner `Host *-eu`.
	stgEU, err := ResolveSSHTarget("staging-eu", "", 0, "", cfgPath)
	if err != nil {
		t.Fatalf("ResolveSSHTarget(staging-eu): %v", err)
	}
	if stgEU.User != "staging-user" || stgEU.Port != 2244 || stgEU.Host != "10.77.0.5" {
		t.Fatalf("staging-eu did not inherit conditional Include settings: %+v", stgEU)
	}

	// `staging-us` matches outer `staging-*` + inner `Host *`, but NOT inner `Host *-eu`.
	stgUS, err := ResolveSSHTarget("staging-us", "", 0, "", cfgPath)
	if err != nil {
		t.Fatalf("ResolveSSHTarget(staging-us): %v", err)
	}
	if stgUS.User != "staging-user" || stgUS.Port != 2244 || stgUS.Host != "staging-us" {
		t.Fatalf("staging-us matched unexpected Host *-eu: %+v", stgUS)
	}
}

func TestResolveSSHTarget_IdentitiesOnly(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "config")
	content := strings.Join([]string{
		"Host strict-key",
		"  HostName 10.10.0.1",
		"  IdentitiesOnly yes",
		"  IdentityFile ~/.ssh/custom_cac",
		"",
		"Host override-no",
		"  HostName 10.10.0.2",
		"  IdentitiesOnly no",
		"",
		"Host *",
		"  IdentitiesOnly yes",
		"",
	}, "\n")
	if err := os.WriteFile(cfgPath, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
	rStrict, err := ResolveSSHTarget("strict-key", "", 0, "", cfgPath)
	if err != nil {
		t.Fatalf("ResolveSSHTarget(strict-key): %v", err)
	}
	if !rStrict.IdentitiesOnly {
		t.Fatalf("expected IdentitiesOnly=true for strict-key, got %+v", rStrict)
	}
	rNo, err := ResolveSSHTarget("override-no", "", 0, "", cfgPath)
	if err != nil {
		t.Fatalf("ResolveSSHTarget(override-no): %v", err)
	}
	if rNo.IdentitiesOnly {
		t.Fatalf("expected first-match-wins IdentitiesOnly=false for override-no, got %+v", rNo)
	}
}
