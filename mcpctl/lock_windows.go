//go:build windows

package main

import (
	"errors"
	"os"
	"time"
)

// tokenLock: an exclusive lock file, retried for up to 20 s; a lock older than a minute is stale.
func tokenLock(path string) (func(), error) {
	deadline := time.Now().Add(20 * time.Second)
	for {
		f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
		if err == nil {
			f.Close()
			return func() { os.Remove(path) }, nil
		}
		if st, e := os.Stat(path); e == nil && time.Since(st.ModTime()) > time.Minute {
			os.Remove(path)
			continue
		}
		if time.Now().After(deadline) {
			return nil, errors.New("another mcpctl holds the token lock")
		}
		time.Sleep(100 * time.Millisecond)
	}
}
