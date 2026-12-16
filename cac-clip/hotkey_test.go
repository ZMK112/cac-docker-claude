package main

import "testing"

func TestDefaultHotkey(t *testing.T) {
	if got := DefaultHotkey("darwin"); got != "ctrl+opt+v" {
		t.Fatalf("darwin default hotkey = %q, want ctrl+opt+v", got)
	}
	if got := DefaultHotkey("linux"); got != "ctrl+alt+v" {
		t.Fatalf("linux default hotkey = %q, want ctrl+alt+v", got)
	}
	if got := DefaultHotkey("windows"); got != "ctrl+alt+v" {
		t.Fatalf("windows default hotkey = %q, want ctrl+alt+v", got)
	}
}

func TestParseHotkey_Valid(t *testing.T) {
	cases := []struct {
		input string
		os    string
		want  string
	}{
		{"ctrl+opt+v", "darwin", "ctrl+opt+v"},
		{"CTRL+ALT+V", "linux", "ctrl+alt+v"},
		{"cmd+shift+y", "darwin", "shift+cmd+y"},
		{"win+alt+space", "windows", "alt+win+space"},
		{"ctrl-alt-9", "linux", "ctrl+alt+9"},
		{"f9", "linux", "f9"},
		{"ctrl+alt+-", "linux", "ctrl+alt+-"},
		{"ctrl--", "linux", "ctrl+-"},
		{"ctrl-shift--", "linux", "ctrl+shift+-"},
	}

	for _, tc := range cases {
		spec, err := ParseHotkey(tc.input)
		if err != nil {
			t.Fatalf("ParseHotkey(%q): unexpected error: %v", tc.input, err)
		}
		if got := spec.FormatForOS(tc.os); got != tc.want {
			t.Fatalf("ParseHotkey(%q).FormatForOS(%s) = %q, want %q", tc.input, tc.os, got, tc.want)
		}
	}
}

func TestParseHotkey_InvalidAndPasteGuard(t *testing.T) {
	bad := []string{
		"",
		"v",
		"ctrl",
		"ctrl+a+b",
		"ctrl+unknown",
		"ctrl+v",
		"cmd+v",
		"ctrl+shift+v",
		"ctrl+c",
	}
	for _, spec := range bad {
		if _, err := ParseHotkey(spec); err == nil {
			t.Fatalf("ParseHotkey(%q) unexpectedly succeeded", spec)
		}
	}

	if _, err := ParseHotkeyWithOptions("ctrl+v", true); err != nil {
		t.Fatalf("expected --allow-paste-override to accept ctrl+v: %v", err)
	}
}
