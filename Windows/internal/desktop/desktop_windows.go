//go:build windows

package desktop

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"syscall"
	"unsafe"

	"leapin.dev/windows/internal/core"
)

// Callbacks connects system tray actions back to the Leapin engine.
type Callbacks struct {
	OpenUI          func()
	ToggleSysProxy  func()
	IsSysProxyOn    func() bool
	Reload          func()
	Quit            func()
	MixedPort       func() int
}

const (
	wmDestroy     = 0x0002
	wmCommand     = 0x0111
	wmUser        = 0x0400
	wmTrayIcon    = wmUser + 1
	wmLButtonUp   = 0x0202
	wmLButtonDbl  = 0x0203
	wmRButtonUp   = 0x0205
	nimAdd        = 0x00000000
	nimDelete     = 0x00000002
	nifMessage    = 0x00000001
	nifIcon       = 0x00000002
	nifTip        = 0x00000004
	mfString      = 0x00000000
	mfSeparator   = 0x00000800
	mfChecked     = 0x00000008
	tpmRightBtn   = 0x0002
	tpmReturnCmd  = 0x0100
	idiApp        = 32512

	cmdOpen   = 1001
	cmdProxy  = 1002
	cmdReload = 1003
	cmdQuit   = 1004
)

var (
	user32   = syscall.NewLazyDLL("user32.dll")
	shell32  = syscall.NewLazyDLL("shell32.dll")
	kernel32 = syscall.NewLazyDLL("kernel32.dll")

	procRegisterClassExW   = user32.NewProc("RegisterClassExW")
	procCreateWindowExW    = user32.NewProc("CreateWindowExW")
	procDefWindowProcW     = user32.NewProc("DefWindowProcW")
	procGetMessageW        = user32.NewProc("GetMessageW")
	procTranslateMessage   = user32.NewProc("TranslateMessage")
	procDispatchMessageW   = user32.NewProc("DispatchMessageW")
	procPostQuitMessage    = user32.NewProc("PostQuitMessage")
	procDestroyWindow      = user32.NewProc("DestroyWindow")
	procLoadIconW          = user32.NewProc("LoadIconW")
	procCreatePopupMenu    = user32.NewProc("CreatePopupMenu")
	procAppendMenuW        = user32.NewProc("AppendMenuW")
	procDestroyMenu        = user32.NewProc("DestroyMenu")
	procGetCursorPos       = user32.NewProc("GetCursorPos")
	procSetForegroundWin   = user32.NewProc("SetForegroundWindow")
	procTrackPopupMenu     = user32.NewProc("TrackPopupMenu")
	procShellNotifyIconW   = shell32.NewProc("Shell_NotifyIconW")
	procGetModuleHandleW   = kernel32.NewProc("GetModuleHandleW")
	procCreateMutexW       = kernel32.NewProc("CreateMutexW")
)

type wndClassExW struct {
	cbSize        uint32
	style         uint32
	lpfnWndProc   uintptr
	cbClsExtra    int32
	cbWndExtra    int32
	hInstance     uintptr
	hIcon         uintptr
	hCursor       uintptr
	hbrBackground uintptr
	lpszMenuName  *uint16
	lpszClassName *uint16
	hIconSm       uintptr
}

type point struct{ x, y int32 }

type msg struct {
	hwnd    uintptr
	message uint32
	wParam  uintptr
	lParam  uintptr
	time    uint32
	pt      point
}

type notifyIconDataW struct {
	cbSize           uint32
	hWnd             uintptr
	uID              uint32
	uFlags           uint32
	uCallbackMessage uint32
	hIcon            uintptr
	szTip            [128]uint16
	dwState          uint32
	dwStateMask      uint32
	szInfo           [256]uint16
	uVersion         uint32
	szInfoTitle      [64]uint16
	dwInfoFlags      uint32
}

var (
	activeCallbacks Callbacks
	trayHwnd        uintptr
)

// AcquireSingleInstance creates a named Windows mutex. Returns false if another Leapin instance is running.
func AcquireSingleInstance() bool {
	name, _ := syscall.UTF16PtrFromString(`Local\LeapinWindowsDesktopSingleton`)
	h, _, err := procCreateMutexW.Call(0, 0, uintptr(unsafe.Pointer(name)))
	if h == 0 {
		return true
	}
	// ERROR_ALREADY_EXISTS = 183
	if errno, ok := err.(syscall.Errno); ok && errno == 183 {
		return false
	}
	return true
}

// LaunchAppWindow opens the embedded Leapin UI inside a chromeless Edge/Chrome App window,
// falling back to the user's default browser if neither Chromium browser is installed.
func LaunchAppWindow(url string, dataRoot string) error {
	profileDir := filepath.Join(dataRoot, "webview-profile")
	_ = os.MkdirAll(profileDir, 0o700)

	candidates := []string{
		filepath.Join(os.Getenv("ProgramFiles(x86)"), "Microsoft", "Edge", "Application", "msedge.exe"),
		filepath.Join(os.Getenv("ProgramFiles"), "Microsoft", "Edge", "Application", "msedge.exe"),
		filepath.Join(os.Getenv("LocalAppData"), "Microsoft", "Edge", "Application", "msedge.exe"),
		filepath.Join(os.Getenv("ProgramFiles"), "Google", "Chrome", "Application", "chrome.exe"),
		filepath.Join(os.Getenv("ProgramFiles(x86)"), "Google", "Chrome", "Application", "chrome.exe"),
	}
	for _, bin := range candidates {
		if bin == "" {
			continue
		}
		if _, err := os.Stat(bin); err == nil {
			cmd := exec.Command(bin,
				"--app="+url,
				"--window-size=1260,820",
				"--user-data-dir="+profileDir,
				"--no-first-run",
				"--disable-features=TranslateUI",
			)
			if err := cmd.Start(); err == nil {
				core.Log.Info("desktop", "opened app window via %s", filepath.Base(bin))
				return nil
			}
		}
	}
	// Fallback: default browser
	cmd := exec.Command("rundll32", "url.dll,FileProtocolHandler", url)
	return cmd.Start()
}

// RunTray runs the Win32 message loop for the system tray icon until Quit is triggered.
func RunTray(cb Callbacks) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	activeCallbacks = cb
	hInst, _, _ := procGetModuleHandleW.Call(0)
	clsName, _ := syscall.UTF16PtrFromString("LeapinTrayWindowClass")
	winName, _ := syscall.UTF16PtrFromString("Leapin")

	wc := wndClassExW{
		cbSize:        uint32(unsafe.Sizeof(wndClassExW{})),
		lpfnWndProc:   syscall.NewCallback(wndProc),
		hInstance:     hInst,
		lpszClassName: clsName,
	}
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))

	hwnd, _, err := procCreateWindowExW.Call(
		0,
		uintptr(unsafe.Pointer(clsName)),
		uintptr(unsafe.Pointer(winName)),
		0, 0, 0, 0, 0,
		0, 0, hInst, 0,
	)
	if hwnd == 0 {
		return fmt.Errorf("create tray window: %v", err)
	}
	trayHwnd = hwnd

	hIcon, _, _ := procLoadIconW.Call(0, idiApp)
	var nid notifyIconDataW
	nid.cbSize = uint32(unsafe.Sizeof(nid))
	nid.hWnd = hwnd
	nid.uID = 1
	nid.uFlags = nifMessage | nifIcon | nifTip
	nid.uCallbackMessage = wmTrayIcon
	nid.hIcon = hIcon
	tip, _ := syscall.UTF16FromString("Leapin — One leap. No detour.")
	copy(nid.szTip[:], tip)

	procShellNotifyIconW.Call(nimAdd, uintptr(unsafe.Pointer(&nid)))
	defer procShellNotifyIconW.Call(nimDelete, uintptr(unsafe.Pointer(&nid)))

	var m msg
	for {
		ret, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(ret) <= 0 {
			break
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
	return nil
}

func QuitTray() {
	if trayHwnd != 0 {
		procDestroyWindow.Call(trayHwnd)
	}
}

func wndProc(hwnd uintptr, uMsg uint32, wParam, lParam uintptr) uintptr {
	switch uMsg {
	case wmTrayIcon:
		switch lParam {
		case wmLButtonDbl, wmLButtonUp:
			if activeCallbacks.OpenUI != nil {
				go activeCallbacks.OpenUI()
			}
		case wmRButtonUp:
			showTrayMenu(hwnd)
		}
		return 0
	case wmDestroy:
		procPostQuitMessage.Call(0)
		return 0
	}
	ret, _, _ := procDefWindowProcW.Call(hwnd, uintptr(uMsg), wParam, lParam)
	return ret
}

func showTrayMenu(hwnd uintptr) {
	menu, _, _ := procCreatePopupMenu.Call()
	if menu == 0 {
		return
	}
	defer procDestroyMenu.Call(menu)

	appendItem := func(flags uintptr, id uintptr, label string) {
		p, _ := syscall.UTF16PtrFromString(label)
		procAppendMenuW.Call(menu, flags, id, uintptr(unsafe.Pointer(p)))
	}

	appendItem(mfString, cmdOpen, "打开 Leapin 主窗口")
	proxyFlags := uintptr(mfString)
	proxyLabel := fmt.Sprintf("开启系统代理 (127.0.0.1:%d)", activeCallbacks.MixedPort())
	if activeCallbacks.IsSysProxyOn != nil && activeCallbacks.IsSysProxyOn() {
		proxyFlags |= mfChecked
		proxyLabel = fmt.Sprintf("系统代理已开启 (127.0.0.1:%d)", activeCallbacks.MixedPort())
	}
	appendItem(proxyFlags, cmdProxy, proxyLabel)
	appendItem(mfString, cmdReload, "重载规则与配置")
	appendItem(mfSeparator, 0, "")
	appendItem(mfString, cmdQuit, "退出 Leapin")

	var pt point
	procGetCursorPos.Call(uintptr(unsafe.Pointer(&pt)))
	procSetForegroundWin.Call(hwnd)
	cmd, _, _ := procTrackPopupMenu.Call(menu, tpmRightBtn|tpmReturnCmd, uintptr(pt.x), uintptr(pt.y), 0, hwnd, 0)
	switch cmd {
	case cmdOpen:
		if activeCallbacks.OpenUI != nil {
			go activeCallbacks.OpenUI()
		}
	case cmdProxy:
		if activeCallbacks.ToggleSysProxy != nil {
			go activeCallbacks.ToggleSysProxy()
		}
	case cmdReload:
		if activeCallbacks.Reload != nil {
			go activeCallbacks.Reload()
		}
	case cmdQuit:
		if activeCallbacks.Quit != nil {
			activeCallbacks.Quit()
		}
		procDestroyWindow.Call(hwnd)
	}
}
