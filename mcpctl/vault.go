package main

// The OS credential vault (2026-12-14, coding harnesses).
//
// A person's refresh token and the laptop's harness private key never touch a plain file:
//   Linux    libsecret, through `secret-tool` (GNOME Keyring, KWallet's Secret Service)
//   macOS    the login Keychain, through `security -i` (the secret goes on stdin, never in argv)
//   Windows  Credential Manager, through advapi32 CredWriteW / CredReadW / CredDeleteW
// Values are stored base64url-encoded, so a PEM's newlines survive every vault.
// One item per (server, name): service "mcpctl", account "<server>|<name>".

import (
	"encoding/base64"
	"errors"
	"strings"
)

const vaultService = "mcpctl"

// errNoVault: this machine has no usable vault. mcpctl then refuses rather than fall back to a file.
var errNoVault = errors.New("no OS credential vault here (Linux: install libsecret-tools and sign in to a desktop " +
	"session with a keyring; macOS: the login Keychain; Windows: Credential Manager)")

// errNotFound: the vault answered, and there is no such item.
var errNotFound = errors.New("not in the vault")

func vaultAccount(server, name string) string {
	return strings.TrimRight(server, "/") + "|" + name
}

// The vault in use: the OS one. Tests swap in a map.
var (
	vaultPutFn    = osVaultPut
	vaultGetFn    = osVaultGet
	vaultDeleteFn = osVaultDelete
)

func vaultPut(server, name, value string) error {
	return vaultPutFn(vaultAccount(server, name), base64.RawURLEncoding.EncodeToString([]byte(value)))
}

func vaultGet(server, name string) (string, error) {
	raw, err := vaultGetFn(vaultAccount(server, name))
	if err != nil {
		return "", err
	}
	b, err := base64.RawURLEncoding.DecodeString(strings.TrimSpace(raw))
	if err != nil {
		return "", errors.New("the vault item is not one mcpctl wrote")
	}
	return string(b), nil
}

func vaultDelete(server, name string) error {
	err := vaultDeleteFn(vaultAccount(server, name))
	if errors.Is(err, errNotFound) {
		return nil
	}
	return err
}
