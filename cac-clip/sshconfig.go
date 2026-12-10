package main

import (
	"bufio"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// ResolvedSSH contains the resolved endpoint and auth metadata for an SSH target.
type ResolvedSSH struct {
	Host          string
	Port          int
	User          string
	IdentityFiles []string
	OriginalAlias string
}

type sshConfigBlock struct {
	patterns      []string
	hostName      string
	user          string
	port          int
	identityFiles []string
}

// DefaultSSHConfigPath returns ~/.ssh/config when available.
func DefaultSSHConfigPath() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	return filepath.Join(home, ".ssh", "config")
}

// ResolveSSHTarget parses specs like user@host:port, host:port, host, ssh://user@host:port
// and merges matching entries from ~/.ssh/config (first-match-wins per option).
func ResolveSSHTarget(rawTarget, explicitUser string, explicitPort int, explicitIdentity, configPath string) (ResolvedSSH, error) {
	raw := strings.TrimSpace(rawTarget)
	if raw == "" {
		return ResolvedSSH{}, fmt.Errorf("empty SSH target")
	}

	var parsedUser, parsedHost string
	var parsedPort int

	if strings.HasPrefix(raw, "ssh://") {
		u, err := url.Parse(raw)
		if err != nil {
			return ResolvedSSH{}, fmt.Errorf("invalid ssh URI %q: %w", rawTarget, err)
		}
		if u.User != nil {
			parsedUser = u.User.Username()
		}
		parsedHost = u.Hostname()
		if p := u.Port(); p != "" {
			pn, err := strconv.Atoi(p)
			if err != nil || pn < 1 || pn > 65535 {
				return ResolvedSSH{}, fmt.Errorf("invalid port %q in %q", p, rawTarget)
			}
			parsedPort = pn
		}
	} else {
		rest := raw
		if at := strings.LastIndex(rest, "@"); at >= 0 {
			parsedUser = strings.TrimSpace(rest[:at])
			rest = strings.TrimSpace(rest[at+1:])
		}
		if host, portStr, err := net.SplitHostPort(rest); err == nil {
			parsedHost = host
			pn, err := strconv.Atoi(portStr)
			if err != nil || pn < 1 || pn > 65535 {
				return ResolvedSSH{}, fmt.Errorf("invalid port %q in %q", portStr, rawTarget)
			}
			parsedPort = pn
		} else {
			parsedHost = strings.Trim(rest, "[]")
		}
	}

	if parsedHost == "" {
		return ResolvedSSH{}, fmt.Errorf("missing host in SSH target %q", rawTarget)
	}

	res := ResolvedSSH{
		Host:          parsedHost,
		Port:          22,
		User:          "cherny",
		OriginalAlias: parsedHost,
	}

	if configPath == "" {
		configPath = DefaultSSHConfigPath()
	}
	if configPath != "" {
		if blocks, err := parseSSHConfigFile(configPath); err == nil {
			matchAndMergeSSHConfig(&res, blocks)
		}
	}

	if parsedUser != "" {
		res.User = parsedUser
	}
	if parsedPort != 0 {
		res.Port = parsedPort
	}
	if strings.TrimSpace(explicitUser) != "" {
		res.User = strings.TrimSpace(explicitUser)
	}
	if explicitPort > 0 {
		if explicitPort > 65535 {
			return ResolvedSSH{}, fmt.Errorf("invalid SSH port %d", explicitPort)
		}
		res.Port = explicitPort
	}
	if strings.TrimSpace(explicitIdentity) != "" {
		res.IdentityFiles = append([]string{expandHomePath(strings.TrimSpace(explicitIdentity))}, res.IdentityFiles...)
	}

	return res, nil
}

func (r ResolvedSSH) Addr() string {
	return net.JoinHostPort(r.Host, strconv.Itoa(r.Port))
}

func expandHomePath(p string) string {
	if p == "~" {
		if h, err := os.UserHomeDir(); err == nil {
			return h
		}
	}
	if strings.HasPrefix(p, "~/") || strings.HasPrefix(p, `~\`) {
		if h, err := os.UserHomeDir(); err == nil {
			return filepath.Join(h, p[2:])
		}
	}
	return p
}

func parseSSHConfigFile(path string) ([]sshConfigBlock, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	var blocks []sshConfigBlock
	var cur *sshConfigBlock
	skipMatch := false

	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		key, val, ok := splitSSHConfigDirective(line)
		if !ok {
			continue
		}
		switch strings.ToLower(key) {
		case "host":
			skipMatch = false
			blocks = append(blocks, sshConfigBlock{patterns: splitSSHConfigWords(val)})
			cur = &blocks[len(blocks)-1]
		case "match":
			skipMatch = true
			cur = nil
		default:
			if skipMatch {
				continue
			}
			if cur == nil {
				blocks = append(blocks, sshConfigBlock{patterns: []string{"*"}})
				cur = &blocks[len(blocks)-1]
			}
			switch strings.ToLower(key) {
			case "hostname":
				if cur.hostName == "" {
					cur.hostName = val
				}
			case "user":
				if cur.user == "" {
					cur.user = val
				}
			case "port":
				if cur.port == 0 {
					if pn, err := strconv.Atoi(val); err == nil && pn > 0 && pn <= 65535 {
						cur.port = pn
					}
				}
			case "identityfile":
				cur.identityFiles = append(cur.identityFiles, expandHomePath(val))
			}
		}
	}
	return blocks, scanner.Err()
}

func splitSSHConfigDirective(line string) (string, string, bool) {
	// Support both "Key Value" and "Key=Value"
	idx := strings.IndexAny(line, " \t=")
	if idx <= 0 {
		return "", "", false
	}
	key := strings.TrimSpace(line[:idx])
	rest := strings.TrimSpace(line[idx:])
	rest = strings.TrimLeft(rest, "= \t")
	rest = strings.Trim(rest, `"'`)
	return key, rest, key != "" && rest != ""
}

func splitSSHConfigWords(val string) []string {
	var out []string
	for _, w := range strings.Fields(val) {
		w = strings.Trim(w, `"'`)
		if w != "" {
			out = append(out, w)
		}
	}
	return out
}

func matchAndMergeSSHConfig(res *ResolvedSSH, blocks []sshConfigBlock) {
	var cfgHost, cfgUser string
	var cfgPort int
	seenID := make(map[string]struct{})
	alias := res.OriginalAlias

	for _, b := range blocks {
		if !sshPatternsMatch(alias, b.patterns) {
			continue
		}
		if cfgHost == "" && b.hostName != "" {
			cfgHost = strings.ReplaceAll(b.hostName, "%h", alias)
		}
		if cfgUser == "" && b.user != "" {
			cfgUser = b.user
		}
		if cfgPort == 0 && b.port > 0 {
			cfgPort = b.port
		}
		for _, id := range b.identityFiles {
			if _, ok := seenID[id]; !ok {
				seenID[id] = struct{}{}
				res.IdentityFiles = append(res.IdentityFiles, id)
			}
		}
	}

	if cfgHost != "" {
		res.Host = cfgHost
	}
	if cfgUser != "" {
		res.User = cfgUser
	}
	if cfgPort != 0 {
		res.Port = cfgPort
	}
}

func sshPatternsMatch(host string, patterns []string) bool {
	matched := false
	for _, pat := range patterns {
		if strings.HasPrefix(pat, "!") {
			if wildcardMatch(pat[1:], host) {
				return false
			}
			continue
		}
		if wildcardMatch(pat, host) {
			matched = true
		}
	}
	return matched
}

func wildcardMatch(pattern, s string) bool {
	return wildcardMatchRunes([]rune(pattern), []rune(s))
}

func wildcardMatchRunes(pat, str []rune) bool {
	pi, si := 0, 0
	starIdx, matchIdx := -1, 0
	for si < len(str) {
		if pi < len(pat) && (pat[pi] == '?' || pat[pi] == str[si]) {
			pi++
			si++
		} else if pi < len(pat) && pat[pi] == '*' {
			starIdx = pi
			matchIdx = si
			pi++
		} else if starIdx != -1 {
			pi = starIdx + 1
			matchIdx++
			si = matchIdx
		} else {
			return false
		}
	}
	for pi < len(pat) && pat[pi] == '*' {
		pi++
	}
	return pi == len(pat)
}
