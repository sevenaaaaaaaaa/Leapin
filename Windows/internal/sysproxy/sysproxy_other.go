//go:build !windows

package sysproxy

import (
	"fmt"
	"sync"
)

type Status struct {
	Enabled bool   `json:"enabled"`
	Server  string `json:"server"`
	Bypass  string `json:"bypass"`
}

var (
	mu    sync.RWMutex
	state Status
)

func GetStatus() Status {
	mu.RLock()
	defer mu.RUnlock()
	return state
}

func Enable(host string, port uint16, bypass string) error {
	if host == "" {
		host = "127.0.0.1"
	}
	mu.Lock()
	state = Status{Enabled: true, Server: fmt.Sprintf("%s:%d", host, port), Bypass: bypass}
	mu.Unlock()
	return nil
}

func Disable() error {
	mu.Lock()
	state.Enabled = false
	mu.Unlock()
	return nil
}

func SetAutoStart(enabled bool, exePath string) error {
	return nil
}
