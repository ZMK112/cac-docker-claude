package config

import (
	"encoding/base64"
	"errors"
	"fmt"
	"net"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

var schemePrefixRe = regexp.MustCompile(`^([A-Za-z][A-Za-z0-9+.-]*)://`)

// UpstreamSOCKS5 holds parsed upstream SOCKS5 connection details.
// String() intentionally redacts credentials so secrets never leak to logs.
type UpstreamSOCKS5 struct {
	Host     string
	Port     int
	Username string
	Password string
}

// Address returns host:port formatted for net.Dial.
func (u UpstreamSOCKS5) Address() string {
	return net.JoinHostPort(u.Host, strconv.Itoa(u.Port))
}

// HasAuth reports whether explicit RFC 1929 username/password credentials are set.
func (u UpstreamSOCKS5) HasAuth() bool {
	return u.Username != "" || u.Password != ""
}

// Redacted returns a log-safe representation without credentials.
func (u UpstreamSOCKS5) Redacted() string {
	if u.HasAuth() {
		return fmt.Sprintf("socks5://***:***@%s", u.Address())
	}
	return fmt.Sprintf("socks5://%s", u.Address())
}

// String implements fmt.Stringer with credential redaction.
func (u UpstreamSOCKS5) String() string {
	return u.Redacted()
}

// Validate checks host, port, and RFC 1929 credential length constraints (1..255 bytes).
func (u UpstreamSOCKS5) Validate() error {
	if strings.TrimSpace(u.Host) == "" {
		return errors.New("upstream SOCKS5 host is empty")
	}
	if u.Port < 1 || u.Port > 65535 {
		return fmt.Errorf("upstream SOCKS5 port out of range: %d", u.Port)
	}
	if u.HasAuth() {
		if len(u.Username) < 1 || len(u.Username) > 255 {
			return fmt.Errorf("RFC 1929 username length must be 1..255 bytes (got %d)", len(u.Username))
		}
		if len(u.Password) < 1 || len(u.Password) > 255 {
			return fmt.Errorf("RFC 1929 password length must be 1..255 bytes (got %d)", len(u.Password))
		}
	}
	return nil
}

// ParseSOCKS5URI parses all three SOCKS5 formats supported by docker/lib/protocols.py:
//   - ip:port or ip:port:user:pass (compact)
//   - socks5://[user:pass@]host[:port] and socks5h://[user:pass@]host[:port]
//   - socks://[base64(user:pass)@]host:port or socks://base64(user:pass@host:port)
func ParseSOCKS5URI(raw string) (UpstreamSOCKS5, error) {
	uri := strings.TrimSpace(raw)
	if uri == "" {
		return UpstreamSOCKS5{}, errors.New("empty proxy URI")
	}

	var cfg UpstreamSOCKS5
	var err error
	if m := schemePrefixRe.FindStringSubmatch(uri); len(m) == 2 {
		scheme := strings.ToLower(m[1])
		switch scheme {
		case "socks5", "socks5h":
			cfg, err = parseSOCKS5URL(uri)
		case "socks":
			cfg, err = parseSocksScheme(uri)
		default:
			if len(scheme) > 24 {
				scheme = scheme[:24]
			}
			return UpstreamSOCKS5{}, fmt.Errorf("unsupported non-SOCKS5 protocol scheme: %q", scheme)
		}
	} else {
		cfg, err = parseCompact(uri)
	}
	if err != nil {
		return UpstreamSOCKS5{}, err
	}
	if err := cfg.Validate(); err != nil {
		return UpstreamSOCKS5{}, err
	}
	return cfg, nil
}

func parseCompact(uri string) (UpstreamSOCKS5, error) {
	// Match docker/lib/protocols.py _parse_compact: split(":", 3)
	parts := strings.SplitN(uri, ":", 4)
	switch len(parts) {
	case 2:
		port, err := strconv.Atoi(parts[1])
		if err != nil {
			return UpstreamSOCKS5{}, fmt.Errorf("invalid port in compact SOCKS5 URI")
		}
		return UpstreamSOCKS5{Host: parts[0], Port: port}, nil
	case 4:
		port, err := strconv.Atoi(parts[1])
		if err != nil {
			return UpstreamSOCKS5{}, fmt.Errorf("invalid port in compact SOCKS5 URI")
		}
		return UpstreamSOCKS5{
			Host:     parts[0],
			Port:     port,
			Username: parts[2],
			Password: parts[3],
		}, nil
	default:
		return UpstreamSOCKS5{}, errors.New("invalid compact SOCKS5 format (expect ip:port or ip:port:user:pass)")
	}
}

func parseSOCKS5URL(uri string) (UpstreamSOCKS5, error) {
	parsed, err := url.Parse(uri)
	if err != nil {
		// Unwrap *url.Error so raw URLs containing plaintext passwords never reach logs.
		var ue *url.Error
		if errors.As(err, &ue) && ue.Err != nil {
			return UpstreamSOCKS5{}, fmt.Errorf("invalid socks5 URL: %v", ue.Err)
		}
		return UpstreamSOCKS5{}, errors.New("invalid socks5 URL")
	}
	host := parsed.Hostname()
	port := 1080
	if p := parsed.Port(); p != "" {
		v, err := strconv.Atoi(p)
		if err != nil {
			return UpstreamSOCKS5{}, fmt.Errorf("invalid port in socks5 URL")
		}
		port = v
	}
	var user, pass string
	if parsed.User != nil {
		user = parsed.User.Username()
		pass, _ = parsed.User.Password()
	}
	return UpstreamSOCKS5{
		Host:     host,
		Port:     port,
		Username: user,
		Password: pass,
	}, nil
}

func parseSocksScheme(uri string) (UpstreamSOCKS5, error) {
	// Strip fragment (#tag)
	if idx := strings.IndexByte(uri, '#'); idx != -1 {
		uri = uri[:idx]
	}
	body := uri[len("socks://"):]
	if idx := strings.IndexByte(body, '?'); idx != -1 {
		body = body[:idx]
	}
	body = strings.TrimRight(body, "/")

	var user, pass, hostport string
	if idx := strings.LastIndexByte(body, '@'); idx != -1 {
		userinfo := body[:idx]
		hostport = body[idx+1:]
		if colon := strings.IndexByte(userinfo, ':'); colon != -1 {
			// Split raw userinfo on ':' BEFORE percent-unescaping (parity with docker/lib/protocols.py)
			// so percent-encoded colons (%3A) in username or literal '%' in password stay intact.
			user = unescapeUserinfoPart(userinfo[:colon])
			pass = unescapeUserinfoPart(userinfo[colon+1:])
		} else {
			decoded := tryB64DecodeUserinfo(userinfo)
			if colon := strings.IndexByte(decoded, ':'); colon != -1 {
				user = decoded[:colon]
				pass = decoded[colon+1:]
			} else {
				user = decoded
			}
		}
	} else if !strings.HasPrefix(body, "[") && isPlainHostPort(body) {
		hostport = body
	} else if strings.HasPrefix(body, "[") && strings.Contains(body, "]:") {
		hostport = body
	} else {
		raw, err := b64Decode(body)
		if err != nil {
			return UpstreamSOCKS5{}, fmt.Errorf("invalid base64 in socks:// URI: %w", err)
		}
		if idx := strings.LastIndexByte(raw, '@'); idx != -1 {
			decoded := raw[:idx]
			hostport = raw[idx+1:]
			if colon := strings.IndexByte(decoded, ':'); colon != -1 {
				user = decoded[:colon]
				pass = decoded[colon+1:]
			} else {
				user = decoded
			}
		} else {
			hostport = raw
		}
	}

	host, port, err := splitHostPort(hostport)
	if err != nil {
		return UpstreamSOCKS5{}, err
	}
	return UpstreamSOCKS5{
		Host:     host,
		Port:     port,
		Username: user,
		Password: pass,
	}, nil
}

func unescapeUserinfoPart(s string) string {
	if !strings.ContainsRune(s, '%') {
		return s
	}
	if u, err := url.PathUnescape(s); err == nil {
		return u
	}
	return s
}

func isPlainHostPort(s string) bool {
	idx := strings.LastIndexByte(s, ':')
	if idx == -1 || idx == len(s)-1 {
		return false
	}
	for _, r := range s[idx+1:] {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

func tryB64DecodeUserinfo(s string) string {
	unescaped := s
	if strings.ContainsRune(s, '%') {
		if u, err := url.PathUnescape(s); err == nil {
			unescaped = u
		}
	}
	if strings.ContainsRune(unescaped, ':') {
		return unescaped
	}
	if decoded, err := b64Decode(unescaped); err == nil && strings.ContainsRune(decoded, ':') {
		return decoded
	}
	return unescaped
}

func b64Decode(s string) (string, error) {
	s = strings.TrimSpace(s)
	s = strings.NewReplacer("-", "+", "_", "/").Replace(s)
	if mod := len(s) % 4; mod != 0 {
		s += strings.Repeat("=", 4-mod)
	}
	b, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

func splitHostPort(raw string) (string, int, error) {
	hp := raw
	if idx := strings.IndexByte(hp, '?'); idx != -1 {
		hp = hp[:idx]
	}
	hp = strings.TrimRight(hp, "/")
	if strings.HasPrefix(hp, "[") {
		end := strings.IndexByte(hp, ']')
		if end == -1 {
			return "", 0, fmt.Errorf("invalid IPv6 host:port")
		}
		host := hp[1:end]
		rest := hp[end+1:]
		if !strings.HasPrefix(rest, ":") {
			return "", 0, fmt.Errorf("missing port in IPv6 host:port")
		}
		port, err := strconv.Atoi(rest[1:])
		if err != nil {
			return "", 0, fmt.Errorf("invalid port in IPv6 host:port")
		}
		return host, port, nil
	}
	idx := strings.LastIndexByte(hp, ':')
	if idx == -1 {
		return "", 0, fmt.Errorf("missing port in host:port")
	}
	host := strings.TrimPrefix(strings.TrimSuffix(hp[:idx], "]"), "[")
	port, err := strconv.Atoi(hp[idx+1:])
	if err != nil {
		return "", 0, fmt.Errorf("invalid port in host:port")
	}
	return host, port, nil
}
