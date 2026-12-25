//go:build !darwin

package main

import (
	"fmt"
	"os"
	"runtime"
)

func runReceiveSubcommand(_ []string) int {
	fmt.Fprintf(os.Stderr, "error: 'cac-clip receive' is only supported on macOS (current OS: %s)\n", runtime.GOOS)
	return 2
}

func runReceiverSubcommand(_ []string) int {
	fmt.Fprintf(os.Stderr, "error: 'cac-clip receiver' is only supported on macOS (current OS: %s)\n", runtime.GOOS)
	return 2
}
