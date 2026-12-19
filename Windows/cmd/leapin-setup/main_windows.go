//go:build windows

package main

import (
	"archive/zip"
	"bytes"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"leapin.dev/windows/internal/core"
	"leapin.dev/windows/internal/sysproxy"
)

const (
	mbOK              = 0x00000000
	mbYesNo           = 0x00000004
	mbIconInformation = 0x00000040
	mbIconQuestion    = 0x00000020
	mbIconError       = 0x00000010
	idYes             = 6

	hkeyCurrentUser = uintptr(0x80000001)
	keyAllAccess    = 0xF003F
	keyQueryValue   = 0x0001
	keySetValue     = 0x0002
	regSZ           = 1
	regExpandSZ     = 2
	regDWord        = 4

	hwndBroadcast   = 0xFFFF
	wmSettingChange = 0x001A
	smtoAbortIfHung = 0x0002

	uninstallKeyPath = `Software\Microsoft\Windows\CurrentVersion\Uninstall\Leapin`
)

var (
	user32                  = syscall.NewLazyDLL("user32.dll")
	procMessageBoxW         = user32.NewProc("MessageBoxW")
	procSendMessageTimeoutW = user32.NewProc("SendMessageTimeoutW")

	advapi32            = syscall.NewLazyDLL("advapi32.dll")
	procRegCreateKeyExW = advapi32.NewProc("RegCreateKeyExW")
	procRegOpenKeyExW   = advapi32.NewProc("RegOpenKeyExW")
	procRegCloseKey     = advapi32.NewProc("RegCloseKey")
	procRegSetValueExW  = advapi32.NewProc("RegSetValueExW")
	procRegQueryValueEx = advapi32.NewProc("RegQueryValueExW")
	procRegDeleteTreeW  = advapi32.NewProc("RegDeleteTreeW")
)

func main() {
	uninstall := flag.Bool("uninstall", false, "uninstall Leapin")
	silent := flag.Bool("S", false, "silent mode (no dialogs)")
	silentLong := flag.Bool("silent", false, "silent mode (no dialogs)")
	dirFlag := flag.String("dir", "", "custom install directory")
	flag.Parse()

	// Also accept /S and /uninstall style Windows switches.
	for _, a := range os.Args[1:] {
		switch strings.ToLower(a) {
		case "/s", "/silent", "/q", "/quiet":
			*silent = true
		case "/uninstall", "/u":
			*uninstall = true
		}
	}
	isSilent := *silent || *silentLong

	installDir := strings.TrimSpace(*dirFlag)
	if installDir == "" {
		localAppData := os.Getenv("LOCALAPPDATA")
		if localAppData == "" {
			home, _ := os.UserHomeDir()
			localAppData = filepath.Join(home, "AppData", "Local")
		}
		installDir = filepath.Join(localAppData, "Programs", "Leapin")
	}

	if *uninstall {
		if err := runUninstall(installDir, isSilent); err != nil {
			if !isSilent {
				msgBox("Leapin 卸载失败", err.Error(), mbOK|mbIconError)
			}
			os.Exit(1)
		}
		return
	}

	if err := runInstall(installDir, isSilent); err != nil {
		if !isSilent {
			msgBox("Leapin 安装失败", err.Error(), mbOK|mbIconError)
		}
		os.Exit(1)
	}
}

func runInstall(installDir string, silent bool) error {
	if len(embeddedPayload) == 0 {
		return fmt.Errorf("安装包内未嵌入程序负载，请使用 scripts/build-windows.sh 重新构建")
	}

	if !silent {
		prompt := fmt.Sprintf(
			"即将安装 Leapin %s (Windows)\n\n安装位置：\n%s\n\n安装程序将完成：\n• 释放 Leapin.exe 与 leapin-cli.exe（如已安装将自动覆盖升级）\n• 创建桌面与开始菜单快捷方式\n• 注册到 Windows「应用与功能」以支持标准卸载\n• 将命令行目录加入当前用户 PATH\n\n是否继续安装？",
			core.Version, installDir,
		)
		if msgBox("Leapin 安装向导", prompt, mbYesNo|mbIconQuestion) != idYes {
			return nil
		}
	}

	// Stop any running Leapin instance before overwriting binaries.
	stopRunningLeapin()

	if err := os.MkdirAll(installDir, 0o755); err != nil {
		return fmt.Errorf("创建安装目录失败：%w", err)
	}

	totalBytes, err := extractPayload(embeddedPayload, installDir)
	if err != nil {
		return fmt.Errorf("解压程序文件失败：%w", err)
	}

	// Copy installer binary as Uninstall.exe inside installDir.
	uninstallerPath := filepath.Join(installDir, "Uninstall.exe")
	if selfPath, err := os.Executable(); err == nil {
		if !strings.EqualFold(filepath.Clean(selfPath), filepath.Clean(uninstallerPath)) {
			_ = copyFile(selfPath, uninstallerPath)
		}
	}

	mainExe := filepath.Join(installDir, "Leapin.exe")
	_ = createShortcuts(mainExe, uninstallerPath, installDir)
	_ = writeUninstallRegistry(installDir, mainExe, uninstallerPath, totalBytes/1024)
	_ = ensureUserPath(installDir, true)

	if silent {
		return nil
	}

	doneMsg := fmt.Sprintf(
		"Leapin %s 已成功安装！\n\n位置：%s\n\n是否立即启动 Leapin？",
		core.Version, installDir,
	)
	if msgBox("安装完成", doneMsg, mbYesNo|mbIconInformation) == idYes {
		cmd := exec.Command(mainExe)
		cmd.Dir = installDir
		_ = cmd.Start()
	}
	return nil
}

func runUninstall(installDir string, silent bool) error {
	if self, err := os.Executable(); err == nil {
		if strings.EqualFold(filepath.Base(self), "Uninstall.exe") {
			installDir = filepath.Dir(self)
		}
	}

	if !silent {
		prompt := fmt.Sprintf(
			"确定要卸载 Leapin 吗？\n\n将移除程序文件、快捷方式及环境变量 PATH 条目。\n您的个人配置目录（%%APPDATA%%\\Leapin）默认保留。\n\n安装位置：%s",
			installDir,
		)
		if msgBox("卸载 Leapin", prompt, mbYesNo|mbIconQuestion) != idYes {
			return nil
		}
	}

	_ = sysproxy.Disable()
	_ = sysproxy.SetAutoStart(false, "")
	stopRunningLeapin()

	removeShortcuts()
	deleteUninstallRegistry()
	_ = ensureUserPath(installDir, false)

	// Remove files we can delete immediately, and schedule self-cleanup for Uninstall.exe.
	_ = os.Remove(filepath.Join(installDir, "Leapin.exe"))
	_ = os.Remove(filepath.Join(installDir, "leapin-cli.exe"))
	_ = os.Remove(filepath.Join(installDir, "README-Windows.txt"))
	scheduleDirCleanup(installDir)

	if !silent {
		msgBox("卸载完成", "Leapin 已从您的电脑卸载，系统代理已恢复关闭状态。", mbOK|mbIconInformation)
	}
	return nil
}

func extractPayload(data []byte, destDir string) (int64, error) {
	zr, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if err != nil {
		return 0, err
	}
	var total int64
	for _, f := range zr.File {
		name := filepath.Base(f.Name)
		if f.FileInfo().IsDir() || name == "" || name == "." || name == ".." {
			continue
		}
		target := filepath.Join(destDir, name)
		rc, err := f.Open()
		if err != nil {
			return total, err
		}
		out, err := os.OpenFile(target, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o755)
		if err != nil {
			rc.Close()
			return total, err
		}
		n, copyErr := io.Copy(out, rc)
		closeErr := out.Close()
		rc.Close()
		if copyErr != nil {
			return total, copyErr
		}
		if closeErr != nil {
			return total, closeErr
		}
		total += n
	}
	return total, nil
}

func copyFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o755)
	if err != nil {
		return err
	}
	_, err = io.Copy(out, in)
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	return err
}

func stopRunningLeapin() {
	cmd := exec.Command("taskkill", "/F", "/IM", "Leapin.exe")
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	_ = cmd.Run()
	time.Sleep(350 * time.Millisecond)
}

func createShortcuts(mainExe, uninstaller, workDir string) error {
	desktopDir := filepath.Join(os.Getenv("USERPROFILE"), "Desktop")
	startDir := filepath.Join(os.Getenv("APPDATA"), "Microsoft", "Windows", "Start Menu", "Programs", "Leapin")
	_ = os.MkdirAll(startDir, 0o755)

	ps := fmt.Sprintf(`
$ws = New-Object -ComObject WScript.Shell
$s1 = $ws.CreateShortcut('%s')
$s1.TargetPath = '%s'
$s1.WorkingDirectory = '%s'
$s1.Description = 'Leapin — One leap. No detour.'
$s1.Save()

$s2 = $ws.CreateShortcut('%s')
$s2.TargetPath = '%s'
$s2.WorkingDirectory = '%s'
$s2.Description = 'Leapin — One leap. No detour.'
$s2.Save()

$s3 = $ws.CreateShortcut('%s')
$s3.TargetPath = '%s'
$s3.Arguments = '--uninstall'
$s3.WorkingDirectory = '%s'
$s3.Description = '卸载 Leapin'
$s3.Save()
`,
		escapePS(filepath.Join(desktopDir, "Leapin.lnk")), escapePS(mainExe), escapePS(workDir),
		escapePS(filepath.Join(startDir, "Leapin.lnk")), escapePS(mainExe), escapePS(workDir),
		escapePS(filepath.Join(startDir, "卸载 Leapin.lnk")), escapePS(uninstaller), escapePS(workDir),
	)
	cmd := exec.Command("powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	return cmd.Run()
}

func removeShortcuts() {
	desktopLnk := filepath.Join(os.Getenv("USERPROFILE"), "Desktop", "Leapin.lnk")
	startDir := filepath.Join(os.Getenv("APPDATA"), "Microsoft", "Windows", "Start Menu", "Programs", "Leapin")
	_ = os.Remove(desktopLnk)
	_ = os.RemoveAll(startDir)
}

func scheduleDirCleanup(dir string) {
	script := fmt.Sprintf(`ping 127.0.0.1 -n 3 > nul & rmdir /S /Q "%s"`, dir)
	cmd := exec.Command("cmd", "/C", script)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	_ = cmd.Start()
}

func escapePS(s string) string {
	return strings.ReplaceAll(s, "'", "''")
}

func msgBox(title, body string, flags uintptr) int {
	t, _ := syscall.UTF16PtrFromString(title)
	b, _ := syscall.UTF16PtrFromString(body)
	r, _, _ := procMessageBoxW.Call(0, uintptr(unsafe.Pointer(b)), uintptr(unsafe.Pointer(t)), flags)
	return int(r)
}

func writeUninstallRegistry(installDir, mainExe, uninstaller string, sizeKB int64) error {
	pSub, _ := syscall.UTF16PtrFromString(uninstallKeyPath)
	var hKey uintptr
	r, _, _ := procRegCreateKeyExW.Call(
		hkeyCurrentUser,
		uintptr(unsafe.Pointer(pSub)),
		0, 0, 0,
		keyAllAccess,
		0,
		uintptr(unsafe.Pointer(&hKey)),
		0,
	)
	if r != 0 {
		return syscall.Errno(r)
	}
	defer procRegCloseKey.Call(hKey)

	_ = regSetStr(hKey, "DisplayName", "Leapin", regSZ)
	_ = regSetStr(hKey, "DisplayVersion", core.Version, regSZ)
	_ = regSetStr(hKey, "Publisher", "Leapin", regSZ)
	_ = regSetStr(hKey, "InstallLocation", installDir, regSZ)
	_ = regSetStr(hKey, "DisplayIcon", mainExe, regSZ)
	_ = regSetStr(hKey, "UninstallString", fmt.Sprintf(`"%s" --uninstall`, uninstaller), regSZ)
	_ = regSetStr(hKey, "QuietUninstallString", fmt.Sprintf(`"%s" --uninstall --silent`, uninstaller), regSZ)
	_ = regSetDWORD(hKey, "NoModify", 1)
	_ = regSetDWORD(hKey, "NoRepair", 1)
	if sizeKB > 0 {
		_ = regSetDWORD(hKey, "EstimatedSize", uint32(sizeKB))
	}
	return nil
}

func deleteUninstallRegistry() {
	pSub, _ := syscall.UTF16PtrFromString(uninstallKeyPath)
	_, _, _ = procRegDeleteTreeW.Call(hkeyCurrentUser, uintptr(unsafe.Pointer(pSub)))
}

func ensureUserPath(dir string, add bool) error {
	pSub, _ := syscall.UTF16PtrFromString("Environment")
	var hKey uintptr
	r, _, _ := procRegOpenKeyExW.Call(
		hkeyCurrentUser,
		uintptr(unsafe.Pointer(pSub)),
		0,
		keyQueryValue|keySetValue,
		uintptr(unsafe.Pointer(&hKey)),
	)
	if r != 0 {
		return syscall.Errno(r)
	}
	defer procRegCloseKey.Call(hKey)

	cur, _ := regQueryStr(hKey, "Path")
	cleanDir := filepath.Clean(dir)
	var parts []string
	exists := false
	for _, p := range strings.Split(cur, ";") {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		if strings.EqualFold(filepath.Clean(p), cleanDir) {
			exists = true
			if add {
				parts = append(parts, p)
			}
			continue
		}
		parts = append(parts, p)
	}
	if add && !exists {
		parts = append(parts, cleanDir)
	}
	next := strings.Join(parts, ";")
	if next == cur {
		return nil
	}
	if err := regSetStr(hKey, "Path", next, regExpandSZ); err != nil {
		return err
	}
	envPtr, _ := syscall.UTF16PtrFromString("Environment")
	var res uintptr
	_, _, _ = procSendMessageTimeoutW.Call(
		hwndBroadcast, wmSettingChange, 0,
		uintptr(unsafe.Pointer(envPtr)),
		smtoAbortIfHung, 2000,
		uintptr(unsafe.Pointer(&res)),
	)
	return nil
}

func regSetStr(hKey uintptr, name, val string, regType uintptr) error {
	pName, _ := syscall.UTF16PtrFromString(name)
	u16, _ := syscall.UTF16FromString(val)
	r, _, _ := procRegSetValueExW.Call(
		hKey,
		uintptr(unsafe.Pointer(pName)),
		0,
		regType,
		uintptr(unsafe.Pointer(&u16[0])),
		uintptr(len(u16)*2),
	)
	if r != 0 {
		return syscall.Errno(r)
	}
	return nil
}

func regSetDWORD(hKey uintptr, name string, val uint32) error {
	pName, _ := syscall.UTF16PtrFromString(name)
	r, _, _ := procRegSetValueExW.Call(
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

func regQueryStr(hKey uintptr, name string) (string, error) {
	pName, _ := syscall.UTF16PtrFromString(name)
	var typ, size uint32
	r, _, _ := procRegQueryValueEx.Call(
		hKey, uintptr(unsafe.Pointer(pName)), 0,
		uintptr(unsafe.Pointer(&typ)), 0, uintptr(unsafe.Pointer(&size)),
	)
	if r != 0 || size == 0 {
		return "", syscall.Errno(r)
	}
	buf := make([]uint16, size/2+1)
	r, _, _ = procRegQueryValueEx.Call(
		hKey, uintptr(unsafe.Pointer(pName)), 0,
		uintptr(unsafe.Pointer(&typ)), uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&size)),
	)
	if r != 0 {
		return "", syscall.Errno(r)
	}
	return syscall.UTF16ToString(buf), nil
}
