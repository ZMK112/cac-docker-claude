//go:build !linux

package config

import "os"

func openSecretsNoFollow(path string) (*os.File, error) {
	return os.Open(path)
}
