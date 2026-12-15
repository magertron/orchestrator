//go:build !windows

package main

import (
	"os"
	"syscall"
)

// tokenLock serializes token refreshes on this laptop: Claude Code may run the apiKeyHelper from
// several sessions at once, and a refresh token is single-use (rotated on every refresh).
func tokenLock(path string) (func(), error) {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
		f.Close()
		return nil, err
	}
	return func() { syscall.Flock(int(f.Fd()), syscall.LOCK_UN); f.Close() }, nil
}
