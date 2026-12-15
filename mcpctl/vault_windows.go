//go:build windows

package main

import (
	"fmt"
	"syscall"
	"unsafe"
)

// Credential Manager through advapi32 (no third-party module). Generic credentials, persisted for
// this Windows user only (CRED_PERSIST_LOCAL_MACHINE: this machine, this user's vault).
var (
	advapi32       = syscall.NewLazyDLL("advapi32.dll")
	procCredWriteW = advapi32.NewProc("CredWriteW")
	procCredReadW  = advapi32.NewProc("CredReadW")
	procCredDelete = advapi32.NewProc("CredDeleteW")
	procCredFree   = advapi32.NewProc("CredFree")
)

const (
	credTypeGeneric         = 1
	credPersistLocalMachine = 2
	errorNotFound           = 1168
	maxCredentialBlobSize   = 5 * 512
)

type credential struct {
	Flags              uint32
	Type               uint32
	TargetName         *uint16
	Comment            *uint16
	LastWritten        syscall.Filetime
	CredentialBlobSize uint32
	CredentialBlob     *byte
	Persist            uint32
	AttributeCount     uint32
	Attributes         uintptr
	TargetAlias        *uint16
	UserName           *uint16
}

func credTarget(account string) (*uint16, error) {
	return syscall.UTF16PtrFromString(vaultService + ":" + account)
}

func osVaultPut(account, value string) error {
	if len(value) > maxCredentialBlobSize {
		return fmt.Errorf("value too large for Credential Manager")
	}
	target, err := credTarget(account)
	if err != nil {
		return err
	}
	user, _ := syscall.UTF16PtrFromString(vaultService)
	blob := []byte(value)
	c := credential{Type: credTypeGeneric, TargetName: target, CredentialBlobSize: uint32(len(blob)),
		Persist: credPersistLocalMachine, UserName: user}
	if len(blob) > 0 {
		c.CredentialBlob = &blob[0]
	}
	r, _, e := procCredWriteW.Call(uintptr(unsafe.Pointer(&c)), 0)
	if r == 0 {
		return fmt.Errorf("CredWrite: %v", e)
	}
	return nil
}

func osVaultGet(account string) (string, error) {
	target, err := credTarget(account)
	if err != nil {
		return "", err
	}
	var p *credential
	r, _, e := procCredReadW.Call(uintptr(unsafe.Pointer(target)), credTypeGeneric, 0, uintptr(unsafe.Pointer(&p)))
	if r == 0 {
		if errno, ok := e.(syscall.Errno); ok && errno == errorNotFound {
			return "", errNotFound
		}
		return "", fmt.Errorf("CredRead: %v", e)
	}
	defer procCredFree.Call(uintptr(unsafe.Pointer(p)))
	if p.CredentialBlobSize == 0 || p.CredentialBlob == nil {
		return "", errNotFound
	}
	return string(unsafe.Slice(p.CredentialBlob, p.CredentialBlobSize)), nil
}

func osVaultDelete(account string) error {
	target, err := credTarget(account)
	if err != nil {
		return err
	}
	r, _, e := procCredDelete.Call(uintptr(unsafe.Pointer(target)), credTypeGeneric, 0)
	if r == 0 {
		if errno, ok := e.(syscall.Errno); ok && errno == errorNotFound {
			return errNotFound
		}
		return fmt.Errorf("CredDelete: %v", e)
	}
	return nil
}
