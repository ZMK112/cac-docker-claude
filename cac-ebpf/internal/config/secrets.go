package config

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
)

// LoadProxyURIFromFile reads PROXY_URI from a 0600-protected regular file
// (such as /run/cac-secrets/net.env) without following symlinks so credentials
// are never exposed via CLI flags or /proc/<pid>/environ and cannot be redirected
// via TOCTOU symlink swaps.
func LoadProxyURIFromFile(path string) (string, error) {
	f, err := openSecretsNoFollow(path)
	if err != nil {
		return "", fmt.Errorf("open secrets file %s: %w", path, err)
	}
	defer f.Close()

	info, err := f.Stat()
	if err != nil {
		return "", fmt.Errorf("stat secrets file %s: %w", path, err)
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("secrets path %s must be a regular file", path)
	}
	if perm := info.Mode().Perm(); perm&0o077 != 0 {
		return "", fmt.Errorf("secrets file %s has insecure permissions %04o (require 0600 or stricter)", path, perm)
	}

	return ParseProxyURIFromReader(f)
}

// LoadProxyURIFromFD reads PROXY_URI from a controlled file descriptor
// (e.g., an inherited secret pipe/memfd) without touching argv or environ.
func LoadProxyURIFromFD(fd uintptr) (string, error) {
	f := os.NewFile(fd, "proxy-secret-fd")
	if f == nil {
		return "", fmt.Errorf("invalid secret fd: %d", fd)
	}
	defer f.Close()
	return ParseProxyURIFromReader(f)
}

// ParseProxyURIFromReader extracts PROXY_URI from KEY=VALUE lines or a single raw URI line.
func ParseProxyURIFromReader(r io.Reader) (string, error) {
	limited := io.LimitReader(r, 64*1024)
	scanner := bufio.NewScanner(limited)
	var fallbackRaw string
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "export ") {
			line = strings.TrimSpace(strings.TrimPrefix(line, "export "))
		}
		if k, v, ok := strings.Cut(line, "="); ok {
			key := strings.TrimSpace(k)
			if isEnvKey(key) {
				if key == "PROXY_URI" {
					val := unquoteEnvValue(strings.TrimSpace(v))
					if val == "" {
						return "", errors.New("PROXY_URI is empty in secrets source")
					}
					return val, nil
				}
				continue
			}
		}
		if fallbackRaw == "" {
			fallbackRaw = line
		}
	}
	if err := scanner.Err(); err != nil {
		return "", fmt.Errorf("read secrets source: %w", err)
	}
	if fallbackRaw != "" {
		return fallbackRaw, nil
	}
	return "", errors.New("PROXY_URI not found in secrets source")
}

func isEnvKey(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		isLetter := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_'
		isDigit := c >= '0' && c <= '9'
		if i == 0 && !isLetter {
			return false
		}
		if !isLetter && !isDigit {
			return false
		}
	}
	return true
}

func unquoteEnvValue(v string) string {
	if len(v) >= 2 && v[0] == '\'' && v[len(v)-1] == '\'' {
		return v[1 : len(v)-1]
	}
	if len(v) >= 2 && v[0] == '"' && v[len(v)-1] == '"' {
		inner := v[1 : len(v)-1]
		var out strings.Builder
		out.Grow(len(inner))
		for i := 0; i < len(inner); i++ {
			if inner[i] == '\\' && i+1 < len(inner) {
				i++
				switch inner[i] {
				case 'n':
					out.WriteByte('\n')
				case 'r':
					out.WriteByte('\r')
				case 't':
					out.WriteByte('\t')
				case '"', '$', '\\':
					out.WriteByte(inner[i])
				default:
					out.WriteByte('\\')
					out.WriteByte(inner[i])
				}
				continue
			}
			out.WriteByte(inner[i])
		}
		return out.String()
	}
	// Strip unquoted trailing inline comment (" #...").
	for i := 1; i < len(v); i++ {
		if v[i] == '#' && (v[i-1] == ' ' || v[i-1] == '\t') {
			return strings.TrimSpace(v[:i])
		}
	}
	return v
}
