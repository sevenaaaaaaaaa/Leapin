//go:build windows

package sysproxy

import (
	"fmt"
	"strings"
	"syscall"
	"unsafe"
)

const (
	hkeyCurrentUser   = uintptr(0x80000001)
	keyQueryValue     = 0x0001
	keySetValue       = 0x0002
	regSZ             = 1
	regDWord          = 4
	internetOptChange = 39 // INTERNET_OPTION_SETTINGS_CHANGED
	internetOptRefr   = 37 // INTERNET_OPTION_REFRESH
	inetKeyPath       = `Software\Microsoft\Windows\CurrentVersion\Internet Settings`
	runKeyPath        = `Software\Microsoft\Windows\CurrentVersion\Run`
)

var (
	advapi32            = syscall.NewLazyDLL("advapi32.dll")
	procRegOpenKeyExW   = advapi32.NewProc("RegOpenKeyExW")
	procRegCloseKey     = advapi32.NewProc("RegCloseKey")
	procRegQueryValueEx = advapi32.NewProc("RegQueryValueExW")
	procRegSetValueEx   = advapi32.NewProc("RegSetValueExW")
	procRegDeleteValueW = advapi32.NewProc("RegDeleteValueW")

	wininet                = syscall.NewLazyDLL("wininet.dll")
	procInternetSetOptionW = wininet.NewProc("InternetSetOptionW")
)

type Status struct {
	Enabled bool   `json:"enabled"`
	Server  string `json:"server"`
	Bypass  string `json:"bypass"`
}

func GetStatus() Status {
	hKey, err := openKey(inetKeyPath, keyQueryValue)
	if err != nil {
		return Status{}
	}
	defer closeKey(hKey)

	en, _ := queryDWORD(hKey, "ProxyEnable")
	srv, _ := queryString(hKey, "ProxyServer")
	byp, _ := queryString(hKey, "ProxyOverride")
	return Status{
		Enabled: en != 0,
		Server:  srv,
		Bypass:  byp,
	}
}

func Enable(host string, port uint16, bypass string) error {
	if host == "" {
		host = "127.0.0.1"
	}
	if bypass == "" {
		bypass = "localhost;127.*;10.*;172.16.*;192.168.*;<local>"
	}
	hKey, err := openKey(inetKeyPath, keySetValue)
	if err != nil {
		return fmt.Errorf("open Internet Settings key: %w", err)
	}
	defer closeKey(hKey)

	server := fmt.Sprintf("%s:%d", host, port)
	if err := setDWORD(hKey, "ProxyEnable", 1); err != nil {
		return err
	}
	if err := setString(hKey, "ProxyServer", server); err != nil {
		return err
	}
	if err := setString(hKey, "ProxyOverride", bypass); err != nil {
		return err
	}
	notifyWinINet()
	return nil
}

func Disable() error {
	hKey, err := openKey(inetKeyPath, keySetValue)
	if err != nil {
		return fmt.Errorf("open Internet Settings key: %w", err)
	}
	defer closeKey(hKey)

	if err := setDWORD(hKey, "ProxyEnable", 0); err != nil {
		return err
	}
	notifyWinINet()
	return nil
}

func SetAutoStart(enabled bool, exePath string) error {
	hKey, err := openKey(runKeyPath, keySetValue)
	if err != nil {
		return err
	}
	defer closeKey(hKey)
	if !enabled {
		_ = deleteValue(hKey, "Leapin")
		return nil
	}
	val := fmt.Sprintf(`"%s" --minimized`, strings.Trim(exePath, `"`))
	return setString(hKey, "Leapin", val)
}

func notifyWinINet() {
	_, _, _ = procInternetSetOptionW.Call(0, internetOptChange, 0, 0)
	_, _, _ = procInternetSetOptionW.Call(0, internetOptRefr, 0, 0)
}

func openKey(subkey string, access uint32) (uintptr, error) {
	pSub, err := syscall.UTF16PtrFromString(subkey)
	if err != nil {
		return 0, err
	}
	var hKey uintptr
	r, _, _ := procRegOpenKeyExW.Call(
		hkeyCurrentUser,
		uintptr(unsafe.Pointer(pSub)),
		0,
		uintptr(access),
		uintptr(unsafe.Pointer(&hKey)),
	)
	if r != 0 {
		return 0, syscall.Errno(r)
	}
	return hKey, nil
}

func closeKey(hKey uintptr) {
	_, _, _ = procRegCloseKey.Call(hKey)
}

func setDWORD(hKey uintptr, name string, val uint32) error {
	pName, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return err
	}
	r, _, _ := procRegSetValueEx.Call(
		hKey,
		uintptr(unsafe.Pointer(pName)),
		0,
		regDWord,
		uintptr(unsafe.Pointer(&val)),
		4,
	)
	if r != 0 {
		return syscall.Errno(r)
	}
	return nil
}

func setString(hKey uintptr, name, val string) error {
	pName, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return err
	}
	u16, err := syscall.UTF16FromString(val)
	if err != nil {
		return err
	}
	r, _, _ := procRegSetValueEx.Call(
		hKey,
		uintptr(unsafe.Pointer(pName)),
		0,
		regSZ,
		uintptr(unsafe.Pointer(&u16[0])),
		uintptr(len(u16)*2),
	)
	if r != 0 {
		return syscall.Errno(r)
	}
	return nil
}

func deleteValue(hKey uintptr, name string) error {
	pName, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return err
	}
	r, _, _ := procRegDeleteValueW.Call(hKey, uintptr(unsafe.Pointer(pName)))
	if r != 0 {
		return syscall.Errno(r)
	}
	return nil
}

func queryDWORD(hKey uintptr, name string) (uint32, error) {
	pName, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return 0, err
	}
	var typ uint32
	var val uint32
	size := uint32(4)
	r, _, _ := procRegQueryValueEx.Call(
		hKey,
		uintptr(unsafe.Pointer(pName)),
		0,
		uintptr(unsafe.Pointer(&typ)),
		uintptr(unsafe.Pointer(&val)),
		uintptr(unsafe.Pointer(&size)),
	)
	if r != 0 {
		return 0, syscall.Errno(r)
	}
	return val, nil
}

func queryString(hKey uintptr, name string) (string, error) {
	pName, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return "", err
	}
	var typ uint32
	var size uint32
	r, _, _ := procRegQueryValueEx.Call(
		hKey,
		uintptr(unsafe.Pointer(pName)),
		0,
		uintptr(unsafe.Pointer(&typ)),
		0,
		uintptr(unsafe.Pointer(&size)),
	)
	if r != 0 || size == 0 {
		return "", syscall.Errno(r)
	}
	buf := make([]uint16, size/2+1)
	r, _, _ = procRegQueryValueEx.Call(
		hKey,
		uintptr(unsafe.Pointer(pName)),
		0,
		uintptr(unsafe.Pointer(&typ)),
		uintptr(unsafe.Pointer(&buf[0])),
		uintptr(unsafe.Pointer(&size)),
	)
	if r != 0 {
		return "", syscall.Errno(r)
	}
	return syscall.UTF16ToString(buf), nil
}
