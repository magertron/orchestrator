//go:build linux

package main

import (
	"os"
	"testing"
)

// The real libsecret, when MCPCTL_TEST_VAULT=1 (a desktop session with a keyring). A throwaway item.
func TestRealVault(t *testing.T) {
	if os.Getenv("MCPCTL_TEST_VAULT") != "1" {
		t.Skip("set MCPCTL_TEST_VAULT=1 to use this machine's keyring")
	}
	const srv = "https://vault-test.invalid"
	if err := vaultPut(srv, "probe", "line one\nline two"); err != nil {
		t.Fatal(err)
	}
	defer vaultDelete(srv, "probe")
	if got, err := vaultGet(srv, "probe"); err != nil || got != "line one\nline two" {
		t.Fatalf("got %q %v", got, err)
	}
	vaultDelete(srv, "probe")
	if _, err := vaultGet(srv, "probe"); err != errNotFound {
		t.Errorf("after delete: %v", err)
	}
}
