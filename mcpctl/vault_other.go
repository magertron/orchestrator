//go:build !linux && !darwin && !windows

package main

// No vault on this OS: refuse, never fall back to a plain file.
func osVaultPut(account, value string) error    { return errNoVault }
func osVaultGet(account string) (string, error) { return "", errNoVault }
func osVaultDelete(account string) error        { return errNoVault }
