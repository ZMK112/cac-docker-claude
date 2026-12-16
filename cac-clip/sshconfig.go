package main

import (
	"bufio"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// ResolvedSSH contains the resolved endpoint and auth metadata for an SSH target.
//
// User & Port precedence:
//   - Built-in Go SSH client: CLI (--user/--port) > target (user@host:port) > ~/.ssh/config (including Include) > defaults (cherny / 22).
//   - System OpenSSH (--ssh-cmd): passes OriginalAlias directly to `ssh -T` and only overrides User (-l) or Port (-p)
//     when explicitly specified on the CLI or in the --ssh target, delegating ~/.ssh/config (Host, Include, Match,
//     HostName, User, Port, ProxyJump, IdentityAgent, HostKeyAlias) directly to OpenSSH.
type ResolvedSSH struct {
	Host           string
	Port           int
	User           string
	IdentityFiles  []string
	IdentitiesOnly bool
	OriginalAlias  string
	ExplicitUser   string
	ExplicitPort   int
}

type sshConfigBlock struct {
	patternGroups  [][]string
	hostName       string
	user           string
	port           int
	identityFiles  []string
	identitiesOnly string
}

const maxSSHConfigIncludeDepth = 8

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
	if strings.HasPrefix(parsedHost, "-") {
		return ResolvedSSH{}, fmt.Errorf("invalid SSH host %q: must not start with '-'", parsedHost)
	}
	if parsedUser != "" && strings.HasPrefix(parsedUser, "-") {
		return ResolvedSSH{}, fmt.Errorf("invalid SSH user %q: must not start with '-'", parsedUser)
	}

	trimmedExplicitUser := strings.TrimSpace(explicitUser)
	if trimmedExplicitUser != "" && strings.HasPrefix(trimmedExplicitUser, "-") {
		return ResolvedSSH{}, fmt.Errorf("invalid SSH user %q: must not start with '-'", trimmedExplicitUser)
	}
	if explicitPort < 0 || explicitPort > 65535 {
		return ResolvedSSH{}, fmt.Errorf("invalid SSH port %d", explicitPort)
	}

	res := ResolvedSSH{
		Host:          parsedHost,
		Port:          22,
		User:          "cherny",
		OriginalAlias: parsedHost,
	}

	if parsedUser != "" {
		res.ExplicitUser = parsedUser
	}
	if trimmedExplicitUser != "" {
		res.ExplicitUser = trimmedExplicitUser
	}
	if parsedPort > 0 {
		res.ExplicitPort = parsedPort
	}
	if explicitPort > 0 {
		res.ExplicitPort = explicitPort
	}

	cfgToLoad := configPath
	if cfgToLoad == "" {
		cfgToLoad = DefaultSSHConfigPath()
	}
	if cfgToLoad != "" {
		if blocks, err := parseSSHConfigFile(cfgToLoad); err == nil {
			matchAndMergeSSHConfig(&res, blocks)
		}
	}

	if res.ExplicitUser != "" {
		res.User = res.ExplicitUser
	}
	if res.ExplicitPort > 0 {
		res.Port = res.ExplicitPort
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
	visited := make(map[string]bool)
	return parseSSHConfigFileRecursive(expandHomePath(path), visited, 0, nil)
}

func clonePatternGroups(groups [][]string) [][]string {
	if len(groups) == 0 {
		return nil
	}
	out := make([][]string, len(groups))
	for i, g := range groups {
		cp := make([]string, len(g))
		copy(cp, g)
		out[i] = cp
	}
	return out
}

func appendPatternGroup(base [][]string, pats []string) [][]string {
	out := clonePatternGroups(base)
	cp := make([]string, len(pats))
	copy(cp, pats)
	return append(out, cp)
}

func parseSSHConfigFileRecursive(path string, visited map[string]bool, depth int, inheritedGroups [][]string) ([]sshConfigBlock, error) {
	if depth > maxSSHConfigIncludeDepth {
		return nil, nil
	}
	absPath, err := filepath.Abs(path)
	if err == nil {
		if realPath, rerr := filepath.EvalSymlinks(absPath); rerr == nil {
			absPath = realPath
		}
		if visited[absPath] {
			return nil, nil
		}
		visited[absPath] = true
		defer delete(visited, absPath)
	}

	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	baseDir := filepath.Dir(path)
	var blocks []sshConfigBlock
	var cur *sshConfigBlock
	activeGroups := clonePatternGroups(inheritedGroups)
	skipMatch := false

	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := stripSSHConfigInlineComment(strings.TrimSpace(scanner.Text()))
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
			// Intersect this Host block's patterns with any enclosing conditional Include
			// Host blocks so an inner `Host *` cannot escape an outer `Host foo-*`.
			activeGroups = appendPatternGroup(inheritedGroups, splitSSHConfigWords(val))
			blocks = append(blocks, sshConfigBlock{patternGroups: clonePatternGroups(activeGroups)})
			cur = &blocks[len(blocks)-1]
		case "match":
			skipMatch = true
			cur = nil
		case "include":
			if skipMatch {
				continue
			}
			for _, pat := range splitSSHConfigWords(val) {
				expanded := expandHomePath(pat)
				if !filepath.IsAbs(expanded) {
					expanded = filepath.Join(baseDir, expanded)
				}
				matches, gerr := filepath.Glob(expanded)
				if gerr != nil || len(matches) == 0 {
					continue
				}
				sort.Strings(matches)
				for _, incPath := range matches {
					incBlocks, ierr := parseSSHConfigFileRecursive(incPath, visited, depth+1, activeGroups)
					if ierr == nil && len(incBlocks) > 0 {
						blocks = append(blocks, incBlocks...)
						cur = nil
					}
				}
			}
		default:
			if skipMatch {
				continue
			}
			if cur == nil {
				groups := clonePatternGroups(activeGroups)
				if len(groups) == 0 {
					groups = [][]string{{"*"}}
				}
				blocks = append(blocks, sshConfigBlock{patternGroups: groups})
				cur = &blocks[len(blocks)-1]
			}
			switch strings.ToLower(key) {
			case "hostname":
				if cur.hostName == "" {
					cur.hostName = unquoteSSHConfigValue(val)
				}
			case "user":
				if cur.user == "" {
					cur.user = unquoteSSHConfigValue(val)
				}
			case "port":
				if cur.port == 0 {
					if pn, err := strconv.Atoi(unquoteSSHConfigValue(val)); err == nil && pn > 0 && pn <= 65535 {
						cur.port = pn
					}
				}
			case "identityfile":
				cur.identityFiles = append(cur.identityFiles, expandHomePath(unquoteSSHConfigValue(val)))
			case "identitiesonly":
				if cur.identitiesOnly == "" {
					switch strings.ToLower(unquoteSSHConfigValue(val)) {
					case "yes", "true":
						cur.identitiesOnly = "yes"
					case "no", "false":
						cur.identitiesOnly = "no"
					}
				}
			}
		}
	}
	return blocks, scanner.Err()
}

func stripSSHConfigInlineComment(line string) string {
	var quote rune
	for i, r := range line {
		if quote != 0 {
			if r == quote {
				quote = 0
			}
			continue
		}
		if r == '"' || r == '\'' {
			quote = r
			continue
		}
		if r == '#' && (i == 0 || line[i-1] == ' ' || line[i-1] == '\t') {
			return strings.TrimSpace(line[:i])
		}
	}
	return line
}

func splitSSHConfigDirective(line string) (string, string, bool) {
	// Support both "Key Value" and "Key=Value" without stripping quotes across multi-word directives.
	idx := strings.IndexAny(line, " \t=")
	if idx <= 0 {
		return "", "", false
	}
	key := strings.TrimSpace(line[:idx])
	rest := strings.TrimSpace(line[idx:])
	rest = strings.TrimLeft(rest, "= \t")
	return key, rest, key != "" && rest != ""
}

func unquoteSSHConfigValue(val string) string {
	val = strings.TrimSpace(val)
	if len(val) >= 2 && ((val[0] == '"' && val[len(val)-1] == '"') || (val[0] == '\'' && val[len(val)-1] == '\'')) {
		return val[1 : len(val)-1]
	}
	return val
}

func splitSSHConfigWords(val string) []string {
	var out []string
	var cur strings.Builder
	var quote rune
	inToken := false
	for _, r := range val {
		if quote != 0 {
			if r == quote {
				quote = 0
			} else {
				cur.WriteRune(r)
			}
			inToken = true
			continue
		}
		if r == '"' || r == '\'' {
			quote = r
			inToken = true
			continue
		}
		if r == ' ' || r == '\t' {
			if inToken {
				out = append(out, cur.String())
				cur.Reset()
				inToken = false
			}
			continue
		}
		cur.WriteRune(r)
		inToken = true
	}
	if inToken {
		out = append(out, cur.String())
	}
	return out
}

func matchAndMergeSSHConfig(res *ResolvedSSH, blocks []sshConfigBlock) {
	var cfgHost, cfgUser, cfgIdentitiesOnly string
	var cfgPort int
	seenID := make(map[string]struct{})
	alias := res.OriginalAlias

	for _, b := range blocks {
		if !sshPatternGroupsMatch(alias, b.patternGroups) {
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
		if cfgIdentitiesOnly == "" && b.identitiesOnly != "" {
			cfgIdentitiesOnly = b.identitiesOnly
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
	if cfgIdentitiesOnly == "yes" {
		res.IdentitiesOnly = true
	}
}

func sshPatternGroupsMatch(host string, groups [][]string) bool {
	if len(groups) == 0 {
		return true
	}
	for _, pats := range groups {
		if !sshPatternsMatch(host, pats) {
			return false
		}
	}
	return true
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
