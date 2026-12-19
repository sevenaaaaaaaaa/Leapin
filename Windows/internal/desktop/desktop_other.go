//go:build !windows

package desktop

import (
	"os"
	"os/signal"
	"syscall"
)

type Callbacks struct {
	OpenUI         func()
	ToggleSysProxy func()
	IsSysProxyOn   func() bool
	Reload         func()
	Quit           func()
	MixedPort      func() int
}

func AcquireSingleInstance() bool { return true }

func LaunchAppWindow(url string, dataRoot string) error {
	return nil
}

func RunTray(cb Callbacks) error {
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM)
	<-sig
	if cb.Quit != nil {
		cb.Quit()
	}
	return nil
}

func QuitTray() {}
