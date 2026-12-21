//go:build !windows

package main

import (
	"errors"
	"unicode/utf8"
)

func decodeWindowsANSI(raw []byte) (string, error) {
	if utf8.Valid(raw) {
		return string(raw), nil
	}
	return "", errors.New("non-UTF-8 ANSI CF_HDROP bytes require Windows CP_ACP code page decoding")
}
