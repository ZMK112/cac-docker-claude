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

// maxSecretsBytes bounds secrets file parsing while still comfortably accommodating
// large base64-encoded Mihomo/sing-box configs co-located in /run/cac-secrets/net.env.
const maxSecretsBytes = 4 * 1024 * 1024

// ParseProxyURIFromReader extracts PROXY_URI from KEY=VALUE lines or a single raw URI line.
func ParseProxyURIFromReader(r io.Reader) (string, error) {
	limited := io.LimitReader(r, maxSecretsBytes+1)
	br := bufio.NewReaderSize(limited, 64*1024)
	var (
		fallbackRaw   string
		foundProxyKey bool
		lastProxyVal  string
		totalRead     int64
	)
	for {
		rawLine, err := br.ReadString('\n')
		totalRead += int64(len(rawLine))
		if totalRead > maxSecretsBytes {
			return "", fmt.Errorf("secrets source exceeds maximum allowed size (%d bytes)", maxSecretsBytes)
		}
		if err != nil && !errors.Is(err, io.EOF) {
			return "", fmt.Errorf("read secrets source: %w", err)
		}
		line := strings.TrimSpace(rawLine)
		if line != "" && !strings.HasPrefix(line, "#") {
			if strings.HasPrefix(line, "export ") {
				line = strings.TrimSpace(strings.TrimPrefix(line, "export "))
			}
			if k, v, ok := strings.Cut(line, "="); ok {
				key := strings.TrimSpace(k)
				if isEnvKey(key) {
					if key == "PROXY_URI" {
						foundProxyKey = true
						lastProxyVal = unquoteEnvValue(strings.TrimSpace(v))
					}
					goto nextLine
				}
			}
			if fallbackRaw == "" {
				fallbackRaw = line
			}
		}
	nextLine:
		if errors.Is(err, io.EOF) {
			break
		}
	}
	if foundProxyKey {
		if lastProxyVal == "" {
			return "", errors.New("PROXY_URI is empty in secrets source")
		}
		return lastProxyVal, nil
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
	if v == "" {
		return ""
	}
	if v[0] == '\'' {
		if end := strings.IndexByte(v[1:], '\''); end >= 0 {
			rest := strings.TrimSpace(v[1+end+1:])
			if rest == "" || strings.HasPrefix(rest, "#") {
				return v[1 : 1+end]
			}
		}
	}
	if v[0] == '"' {
		var out strings.Builder
		out.Grow(len(v))
		for i := 1; i < len(v); i++ {
			if v[i] == '"' {
				rest := strings.TrimSpace(v[i+1:])
				if rest == "" || strings.HasPrefix(rest, "#") {
					return out.String()
				}
				break
			}
			if v[i] == '\\' && i+1 < len(v) {
				i++
				switch v[i] {
				case 'n':
					out.WriteByte('\n')
				case 'r':
					out.WriteByte('\r')
				case 't':
					out.WriteByte('\t')
				case '"', '$', '\\':
					out.WriteByte(v[i])
				default:
					out.WriteByte('\\')
					out.WriteByte(v[i])
				}
				continue
			}
			out.WriteByte(v[i])
		}
	}
	if strings.HasPrefix(v, "#") {
		return ""
	}
	// Strip unquoted trailing inline comment (" #...").
	for i := 1; i < len(v); i++ {
		if v[i] == '#' && (v[i-1] == ' ' || v[i-1] == '\t') {
			return strings.TrimSpace(v[:i])
		}
	}
	return v
}
