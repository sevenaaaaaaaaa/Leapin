package main

import (
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	"leapin.dev/windows/internal/control"
	"leapin.dev/windows/internal/core"
	"leapin.dev/windows/internal/desktop"
	"leapin.dev/windows/internal/runtime"
	"leapin.dev/windows/internal/webui"
)

func main() {
	minimized := flag.Bool("minimized", false, "start minimized in system tray without opening the window")
	noBrowser := flag.Bool("headless", false, "do not launch the UI window on startup")
	lanControl := flag.Bool("lan-control", false, "bind control plane on 0.0.0.0 for LAN mobile apps")
	flag.Parse()

	if !desktop.AcquireSingleInstance() {
		return
	}

	eng, err := runtime.NewEngine("")
	if err != nil {
		fmt.Fprintf(os.Stderr, "leapin: failed to initialize engine: %v\n", err)
		os.Exit(1)
	}
	if err := eng.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "leapin: failed to start proxy engine: %v\n", err)
		os.Exit(1)
	}
	defer eng.Stop()

	prof := eng.Profile()
	ctrlPort := prof.General.ControlPort
	if ctrlPort == 0 {
		ctrlPort = 7900
	}
	allowLAN := *lanControl || prof.General.AllowControlLAN

	ctrl, err := control.NewServer(eng, ctrlPort, allowLAN, webui.FS())
	if err != nil {
		fmt.Fprintf(os.Stderr, "leapin: failed to create control server: %v\n", err)
		os.Exit(1)
	}
	if err := ctrl.Start(); err != nil {
		// Fallback to ephemeral port if 7900 is busy
		core.Log.Warn("control", "port %d busy (%v), falling back to ephemeral port", ctrlPort, err)
		ctrl, err = control.NewServer(eng, 0, allowLAN, webui.FS())
		if err != nil || ctrl.Start() != nil {
			fmt.Fprintf(os.Stderr, "leapin: failed to start control server: %v\n", err)
			os.Exit(1)
		}
	}
	defer ctrl.Stop()

	if prof.General.AutoSystemProxy {
		_ = eng.SetSystemProxy(true)
	}

	openUI := func() {
		_ = desktop.LaunchAppWindow(ctrl.UIURL(), eng.Root())
	}

	if !*minimized && !*noBrowser {
		openUI()
	}

	// Ensure clean shutdown on OS signals as well as tray Quit
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		eng.Stop()
		ctrl.Stop()
		desktop.QuitTray()
	}()

	_ = desktop.RunTray(desktop.Callbacks{
		OpenUI: openUI,
		ToggleSysProxy: func() {
			_ = eng.SetSystemProxy(!eng.SystemProxyActive())
		},
		IsSysProxyOn: eng.SystemProxyActive,
		Reload: func() {
			_, _ = eng.Reload()
		},
		MixedPort: eng.MixedPort,
		Quit: func() {
			eng.Stop()
			ctrl.Stop()
		},
	})
}
