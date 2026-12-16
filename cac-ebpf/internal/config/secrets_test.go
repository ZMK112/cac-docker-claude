package config

import (
	"bytes"
	"strings"
	"testing"
)

func TestParseProxyURIFromReaderFailClosedOnOversizeInput(t *testing.T) {
	prefix := "PROXY_URI=socks5://user:pass@127.0.0.1:1080\n"

	// Exactly maxSecretsBytes must succeed.
	exactPad := maxSecretsBytes - len(prefix)
	exactInput := prefix + strings.Repeat("#", exactPad-1) + "\n"
	if len(exactInput) != maxSecretsBytes {
		t.Fatalf("test bug: exactInput len=%d want=%d", len(exactInput), maxSecretsBytes)
	}
	got, err := ParseProxyURIFromReader(strings.NewReader(exactInput))
	if err != nil {
		t.Fatalf("expected exact %d-byte input to succeed, got err: %v", maxSecretsBytes, err)
	}
	if got != "socks5://user:pass@127.0.0.1:1080" {
		t.Fatalf("got URI %q, want socks5://user:pass@127.0.0.1:1080", got)
	}

	// maxSecretsBytes + 1 must fail closed even when PROXY_URI appeared on line 1 (a later
	// override could have been silently truncated otherwise).
	var over bytes.Buffer
	over.Grow(maxSecretsBytes + 1)
	over.WriteString(prefix)
	over.Write(bytes.Repeat([]byte("A"), maxSecretsBytes-len(prefix)+1))
	if _, err := ParseProxyURIFromReader(&over); err == nil || !strings.Contains(err.Error(), "exceeds maximum allowed size") {
		t.Fatalf("expected oversize error for %d-byte input, got err=%v", over.Len(), err)
	}
}
