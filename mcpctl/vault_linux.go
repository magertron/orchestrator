//go:build linux

package main

import (
	"bytes"
	"errors"
	"fmt"
	"os/exec"
	"strings"
)

// libsecret through secret-tool. The secret goes on stdin; argv holds only the item's name.
func osVaultPut(account, value string) error {
	if _, err := exec.LookPath("secret-tool"); err != nil {
		return errNoVault
	}
	cmd := exec.Command("secret-tool", "store", "--label=mcpctl "+account, "service", vaultService, "account", account)
	cmd.Stdin = strings.NewReader(value)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("secret-tool store: %v %s", err, strings.TrimSpace(stderr.String()))
	}
	return nil
}

func osVaultGet(account string) (string, error) {
	if _, err := exec.LookPath("secret-tool"); err != nil {
		return "", errNoVault
	}
	var out, stderr bytes.Buffer
	cmd := exec.Command("secret-tool", "lookup", "service", vaultService, "account", account)
	cmd.Stdout, cmd.Stderr = &out, &stderr
	if err := cmd.Run(); err != nil {
		var ee *exec.ExitError
		if errors.As(err, &ee) && strings.TrimSpace(stderr.String()) == "" {
			return "", errNotFound // exit 1, nothing said: no such item
		}
		return "", fmt.Errorf("secret-tool lookup: %v %s", err, strings.TrimSpace(stderr.String()))
	}
	if out.Len() == 0 {
		return "", errNotFound
	}
	return out.String(), nil
}

func osVaultDelete(account string) error {
	if _, err := exec.LookPath("secret-tool"); err != nil {
		return errNoVault
	}
	return exec.Command("secret-tool", "clear", "service", vaultService, "account", account).Run()
}
