package config

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseSOCKS5URIAllFormats(t *testing.T) {
	b64UserPass := base64.StdEncoding.EncodeToString([]byte("alice:s3cr3t"))
	b64Full := base64.StdEncoding.EncodeToString([]byte("bob:p@ss@198.51.100.7:1080"))

	cases := []struct {
		name     string
		uri      string
		wantHost string
		wantPort int
		wantUser string
		wantPass string
		wantErr  bool
	}{
		{
			name:     "compact no auth",
			uri:      "203.0.113.10:1080",
			wantHost: "203.0.113.10",
			wantPort: 1080,
		},
		{
			name:     "compact with auth and colon in password",
			uri:      "203.0.113.10:1080:myuser:pa:ss:word",
			wantHost: "203.0.113.10",
			wantPort: 1080,
			wantUser: "myuser",
			wantPass: "pa:ss:word",
		},
		{
			name:     "socks5 URL with percent-encoded auth",
			uri:      "socks5://user%40x:p%3Ass@proxy.example.com:1081",
			wantHost: "proxy.example.com",
			wantPort: 1081,
			wantUser: "user@x",
			wantPass: "p:ss",
		},
		{
			name:     "socks5h default port",
			uri:      "socks5h://host.docker.internal",
			wantHost: "host.docker.internal",
			wantPort: 1080,
		},
		{
			name:     "socks scheme base64 userinfo",
			uri:      "socks://" + b64UserPass + "@198.51.100.5:7891#tag",
			wantHost: "198.51.100.5",
			wantPort: 7891,
			wantUser: "alice",
			wantPass: "s3cr3t",
		},
		{
			name:     "socks scheme full base64",
			uri:      "socks://" + b64Full + "#remark",
			wantHost: "198.51.100.7",
			wantPort: 1080,
			wantUser: "bob",
			wantPass: "p@ss",
		},
		{
			name:     "socks scheme plain host:port",
			uri:      "socks://198.51.100.8:1088",
			wantHost: "198.51.100.8",
			wantPort: 1088,
		},
		{
			name:    "reject non-socks5 scheme",
			uri:     "vless://uuid@example.com:443",
			wantErr: true,
		},
		{
			name:    "reject RFC 1929 empty password when user set",
			uri:     "socks5://onlyuser@203.0.113.10:1080",
			wantErr: true,
		},
		{
			name:    "reject RFC 1929 username > 255 bytes",
			uri:     "203.0.113.10:1080:" + strings.Repeat("a", 256) + ":pw",
			wantErr: true,
		},
		{
			name:    "reject RFC 1929 password > 255 bytes",
			uri:     "203.0.113.10:1080:user:" + strings.Repeat("b", 256),
			wantErr: true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := ParseSOCKS5URI(tc.uri)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error, got %+v", got)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got.Host != tc.wantHost || got.Port != tc.wantPort || got.Username != tc.wantUser || got.Password != tc.wantPass {
				t.Fatalf("got (%q,%d,%q,%q), want (%q,%d,%q,%q)",
					got.Host, got.Port, got.Username, got.Password,
					tc.wantHost, tc.wantPort, tc.wantUser, tc.wantPass)
			}
			if tc.wantPass != "" && strings.Contains(got.String(), tc.wantPass) {
				t.Fatalf("String() leaked password: %s", got.String())
			}
		})
	}
}

func TestLoadProxyURIFromFilePermissions(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "net.env")
	content := "# comment\nexport PROXY_URI=\"socks5://alice:secret@203.0.113.1:1080\"\n"
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadProxyURIFromFile(path); err == nil {
		t.Fatal("expected error for 0644 secrets file")
	}
	if err := os.Chmod(path, 0o600); err != nil {
		t.Fatal(err)
	}
	got, err := LoadProxyURIFromFile(path)
	if err != nil {
		t.Fatalf("unexpected error for 0600 file: %v", err)
	}
	if got != "socks5://alice:secret@203.0.113.1:1080" {
		t.Fatalf("unexpected URI: %q", got)
	}

	// Symlink must be rejected on Linux via O_NOFOLLOW.
	linkPath := filepath.Join(dir, "net-link.env")
	if err := os.Symlink(path, linkPath); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadProxyURIFromFile(linkPath); err == nil {
		t.Fatal("expected symlink secrets file to be rejected")
	}
}

func TestParseSOCKS5URIRedactsPasswordOnParseError(t *testing.T) {
	secret := "UltraSecretPass999"
	_, err := ParseSOCKS5URI("socks5://alice:" + secret + "%ZZ@203.0.113.1:1080")
	if err == nil {
		t.Fatal("expected parse error for malformed percent escape")
	}
	if strings.Contains(err.Error(), secret) {
		t.Fatalf("parse error leaked plaintext password: %v", err)
	}
}

func TestParseProxyURIFromReaderRawURIWithEquals(t *testing.T) {
	b64 := base64.StdEncoding.EncodeToString([]byte("alice:pw")) // contains '=' padding
	raw := "socks://" + b64 + "@198.51.100.5:1080\n"
	got, err := ParseProxyURIFromReader(strings.NewReader(raw))
	if err != nil {
		t.Fatalf("unexpected error for raw URI with '=': %v", err)
	}
	if got != strings.TrimSpace(raw) {
		t.Fatalf("got %q, want %q", got, strings.TrimSpace(raw))
	}
}

func TestParseSOCKS5URI_UrlEncodedBase64PaddingAndDotenvEscapes(t *testing.T) {
	// %3D-encoded base64 padding in socks:// userinfo must still base64-decode cleanly.
	b64 := strings.ReplaceAll(base64.StdEncoding.EncodeToString([]byte("alice:pw")), "=", "%3D")
	got, err := ParseSOCKS5URI("socks://" + b64 + "@198.51.100.5:1080")
	if err != nil {
		t.Fatalf("unexpected error for percent-encoded base64 socks URI: %v", err)
	}
	if got.Username != "alice" || got.Password != "pw" {
		t.Fatalf("got (%q,%q), want (alice,pw)", got.Username, got.Password)
	}

	// Double-quoted dotenv escapes written by docker/lib/dotenv.py and unquoted inline comments.
	envEsc := "PROXY_URI=\"socks5://u:p'a\\$s\\\\x@198.51.100.5:1080\"\n"
	parsed, err := ParseProxyURIFromReader(strings.NewReader(envEsc))
	if err != nil {
		t.Fatalf("unexpected error for escaped dotenv value: %v", err)
	}
	if parsed != "socks5://u:p'a$s\\x@198.51.100.5:1080" {
		t.Fatalf("got %q, want unescaped password", parsed)
	}

	envComment := "PROXY_URI=socks5://198.51.100.5:1080 # gateway proxy\n"
	parsed2, err := ParseProxyURIFromReader(strings.NewReader(envComment))
	if err != nil || parsed2 != "socks5://198.51.100.5:1080" {
		t.Fatalf("inline comment stripping failed: got %q, err=%v", parsed2, err)
	}

	// Quoted values with trailing inline comments and last-wins duplicate keys.
	envQuotedComment := "PROXY_URI='socks5://198.51.100.5:1080' # first comment\n" +
		"PROXY_URI=\"socks5://u:p\\$1@198.51.100.6:1080\" # overriding value\n"
	parsed3, err := ParseProxyURIFromReader(strings.NewReader(envQuotedComment))
	if err != nil || parsed3 != "socks5://u:p$1@198.51.100.6:1080" {
		t.Fatalf("quoted inline comment / last-wins failed: got %q, err=%v", parsed3, err)
	}

	envSingleQuotedComment := "PROXY_URI='socks5://198.51.100.7:1080' # single quoted\n"
	parsed4, err := ParseProxyURIFromReader(strings.NewReader(envSingleQuotedComment))
	if err != nil || parsed4 != "socks5://198.51.100.7:1080" {
		t.Fatalf("single-quoted inline comment failed: got %q, err=%v", parsed4, err)
	}

	// Split socks:// userinfo on ':' BEFORE percent-unescaping (parity with docker/lib/protocols.py).
	encColon, err := ParseSOCKS5URI("socks://alice%3Aops:sec%25ret@198.51.100.10:1080")
	if err != nil {
		t.Fatalf("ParseSOCKS5URI percent-encoded colon failed: %v", err)
	}
	if encColon.Username != "alice:ops" || encColon.Password != "sec%ret" {
		t.Fatalf("got (%q,%q), want (alice:ops,sec%%ret)", encColon.Username, encColon.Password)
	}

	// Literal unescaped '%' in password must not prevent %XX decoding in username.
	litPct, err := ParseSOCKS5URI("socks://alice%3Aops:100%pass@198.51.100.10:1080")
	if err != nil {
		t.Fatalf("ParseSOCKS5URI literal percent failed: %v", err)
	}
	if litPct.Username != "alice:ops" || litPct.Password != "100%pass" {
		t.Fatalf("got (%q,%q), want (alice:ops,100%%pass)", litPct.Username, litPct.Password)
	}

	// Large CAC_SINGBOX_CONFIG_B64 (>64 KiB) preceding PROXY_URI must not truncate PROXY_URI.
	bigB64 := strings.Repeat("A", 128*1024)
	largeSecrets := "CAC_SINGBOX_CONFIG_B64=" + bigB64 + "\nPROXY_URI=socks5://u:p@198.51.100.11:1080\n"
	parsedLarge, err := ParseProxyURIFromReader(strings.NewReader(largeSecrets))
	if err != nil || parsedLarge != "socks5://u:p@198.51.100.11:1080" {
		t.Fatalf("large secrets parse failed: got %q, err=%v", parsedLarge, err)
	}

	// P1 #1: Compact proxy password containing "://" must parse as compact SOCKS5
	// and never leak credentials into an unsupported-scheme error.
	compSep, err := ParseSOCKS5URI("example.org:1080:alice:DEMO_SECRET://xyz")
	if err != nil {
		t.Fatalf("ParseSOCKS5URI compact password with '://': %v", err)
	}
	if compSep.Host != "example.org" || compSep.Port != 1080 || compSep.Username != "alice" || compSep.Password != "DEMO_SECRET://xyz" {
		t.Fatalf("unexpected compact parse result: %+v", compSep)
	}
}
