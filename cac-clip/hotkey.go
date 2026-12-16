package main

import (
	"fmt"
	"runtime"
	"strings"
)

// Modifiers describes modifier keys held alongside a trigger key.
type Modifiers struct {
	Ctrl  bool
	Alt   bool // Alt on Windows/Linux, Option on macOS
	Shift bool
	Super bool // Command on macOS, Win on Windows, Super on Linux
}

func (m Modifiers) any() bool {
	return m.Ctrl || m.Alt || m.Shift || m.Super
}

// HotkeySpec is a normalized cross-platform global hotkey combination.
type HotkeySpec struct {
	Mods Modifiers
	Key  string
}

func (h HotkeySpec) String() string {
	return h.FormatForOS(runtime.GOOS)
}

// FormatForOS formats the hotkey using platform-idiomatic modifier labels.
func (h HotkeySpec) FormatForOS(goos string) string {
	var parts []string
	if h.Mods.Ctrl {
		parts = append(parts, "ctrl")
	}
	if h.Mods.Alt {
		if goos == "darwin" {
			parts = append(parts, "opt")
		} else {
			parts = append(parts, "alt")
		}
	}
	if h.Mods.Shift {
		parts = append(parts, "shift")
	}
	if h.Mods.Super {
		if goos == "darwin" {
			parts = append(parts, "cmd")
		} else if goos == "windows" {
			parts = append(parts, "win")
		} else {
			parts = append(parts, "super")
		}
	}
	parts = append(parts, h.Key)
	return strings.Join(parts, "+")
}

// DefaultHotkey returns the default non-conflicting image sync shortcut for an OS.
func DefaultHotkey(goos string) string {
	if goos == "darwin" {
		return "ctrl+opt+v"
	}
	return "ctrl+alt+v"
}

var supportedNamedKeys = map[string]string{
	"space":     "space",
	"ins":       "insert",
	"insert":    "insert",
	"home":      "home",
	"end":       "end",
	"pgup":      "pageup",
	"pageup":    "pageup",
	"page_up":   "pageup",
	"pgdn":      "pagedown",
	"pagedown":  "pagedown",
	"page_down": "pagedown",
	"grave":     "`",
	"backtick":  "`",
	"minus":     "-",
	"equal":     "=",
	"equals":    "=",
	"comma":     ",",
	"period":    ".",
	"dot":       ".",
	"slash":     "/",
	"backslash": "\\",
	"semicolon": ";",
	"quote":     "'",
}

// ParseHotkey parses a hotkey specification (e.g. "ctrl+opt+v", "ctrl+alt+v")
// while rejecting standard copy/paste shortcuts to avoid breaking normal usage.
func ParseHotkey(spec string) (HotkeySpec, error) {
	return ParseHotkeyWithOptions(spec, false)
}

// ParseHotkeyWithOptions parses a hotkey specification with optional paste-collision override.
func ParseHotkeyWithOptions(spec string, allowPasteOverride bool) (HotkeySpec, error) {
	trimmed := strings.TrimSpace(strings.ToLower(spec))
	if trimmed == "" {
		return HotkeySpec{}, fmt.Errorf("empty hotkey specification")
	}

	// Normalize '-' separator when used between tokens, while preserving trailing/escaped '-'.
	tokens := splitHotkeyTokens(trimmed)
	if len(tokens) == 0 {
		return HotkeySpec{}, fmt.Errorf("empty hotkey specification")
	}

	var mods Modifiers
	var key string
	for _, tok := range tokens {
		switch tok {
		case "ctrl", "control", "ctl":
			mods.Ctrl = true
		case "alt", "opt", "option":
			mods.Alt = true
		case "shift":
			mods.Shift = true
		case "cmd", "command", "super", "win", "meta":
			mods.Super = true
		default:
			if key != "" {
				return HotkeySpec{}, fmt.Errorf("hotkey %q specifies multiple keys (%q and %q)", spec, key, tok)
			}
			normKey, ok := normalizeKeyToken(tok)
			if !ok {
				return HotkeySpec{}, fmt.Errorf("unsupported key %q in hotkey %q", tok, spec)
			}
			key = normKey
		}
	}

	if key == "" {
		return HotkeySpec{}, fmt.Errorf("hotkey %q has no trigger key", spec)
	}
	if !mods.any() && !isFunctionKey(key) {
		return HotkeySpec{}, fmt.Errorf("hotkey %q must include at least one modifier (ctrl/alt/opt/shift/cmd) or use a function key f1-f12", spec)
	}

	res := HotkeySpec{Mods: mods, Key: key}
	if !allowPasteOverride {
		if err := checkConflictingShortcut(res); err != nil {
			return HotkeySpec{}, err
		}
	}
	return res, nil
}

func splitHotkeyTokens(spec string) []string {
	var raw []string
	if strings.Contains(spec, "+") {
		raw = strings.Split(spec, "+")
	} else if strings.HasSuffix(spec, "--") {
		raw = append(strings.Split(spec[:len(spec)-2], "-"), "-")
	} else {
		raw = strings.Split(spec, "-")
	}
	var out []string
	for _, part := range raw {
		p := strings.TrimSpace(part)
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

func normalizeKeyToken(tok string) (string, bool) {
	if mapped, ok := supportedNamedKeys[tok]; ok {
		return mapped, true
	}
	if len(tok) == 1 {
		ch := tok[0]
		if (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') {
			return tok, true
		}
		switch ch {
		case '`', '-', '=', '[', ']', '\\', ';', '\'', ',', '.', '/':
			return tok, true
		}
	}
	if isFunctionKey(tok) {
		return tok, true
	}
	return "", false
}

func isFunctionKey(tok string) bool {
	if !strings.HasPrefix(tok, "f") || len(tok) < 2 || len(tok) > 3 {
		return false
	}
	var n int
	for i := 1; i < len(tok); i++ {
		if tok[i] < '0' || tok[i] > '9' {
			return false
		}
		n = n*10 + int(tok[i]-'0')
	}
	return n >= 1 && n <= 12
}

func checkConflictingShortcut(h HotkeySpec) error {
	switch {
	case h.Key == "v" && h.Mods == (Modifiers{Ctrl: true}):
		return fmt.Errorf("hotkey ctrl+v conflicts with paste; use %s or pass --allow-paste-override", DefaultHotkey(runtime.GOOS))
	case h.Key == "v" && h.Mods == (Modifiers{Super: true}):
		return fmt.Errorf("hotkey cmd/super+v conflicts with paste; use %s or pass --allow-paste-override", DefaultHotkey(runtime.GOOS))
	case h.Key == "v" && h.Mods == (Modifiers{Ctrl: true, Shift: true}):
		return fmt.Errorf("hotkey ctrl+shift+v conflicts with terminal paste; use %s or pass --allow-paste-override", DefaultHotkey(runtime.GOOS))
	case h.Key == "c" && (h.Mods == (Modifiers{Ctrl: true}) || h.Mods == (Modifiers{Super: true}) || h.Mods == (Modifiers{Ctrl: true, Shift: true})):
		return fmt.Errorf("hotkey %s conflicts with copy/interrupt shortcuts; use %s or pass --allow-paste-override", h.String(), DefaultHotkey(runtime.GOOS))
	}
	return nil
}
