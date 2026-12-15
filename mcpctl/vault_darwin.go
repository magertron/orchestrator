//go:build darwin

package main

import (
	"bytes"
	"fmt"
	"os/exec"
	"strings"
)

// The login Keychain through `security`. Writes go through `security -i`, which reads its command
// from stdin, so the secret never appears in argv (ps would show it). Values are base64url, so
// they need no quoting beyond the double quotes.
func osVaultPut(account, value string) error {
	cmd := exec.Command("/usr/bin/security", "-i")
	cmd.Stdin = strings.NewReader(fmt.Sprintf("add-generic-password -U -s %q -a %q -w %q\n", vaultService, account, value))
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("security add-generic-password: %v %s", err, strings.TrimSpace(out.String()))
	}
	if strings.Contains(out.String(), "error") {
		return fmt.Errorf("security add-generic-password: %s", strings.TrimSpace(out.String()))
	}
	return nil
}

func osVaultGet(account string) (string, error) {
	var out, stderr bytes.Buffer
	cmd := exec.Command("/usr/bin/security", "find-generic-password", "-s", vaultService, "-a", account, "-w")
	cmd.Stdout, cmd.Stderr = &out, &stderr
	if err := cmd.Run(); err != nil {
		if strings.Contains(stderr.String(), "could not be found") {
			return "", errNotFound
		}
		return "", fmt.Errorf("security find-generic-password: %v %s", err, strings.TrimSpace(stderr.String()))
	}
	return out.String(), nil
}

func osVaultDelete(account string) error {
	var stderr bytes.Buffer
	cmd := exec.Command("/usr/bin/security", "delete-generic-password", "-s", vaultService, "-a", account)
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		if strings.Contains(stderr.String(), "could not be found") {
			return errNotFound
		}
		return fmt.Errorf("security delete-generic-password: %v", err)
	}
	return nil
}
