package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"leapin.dev/windows/internal/control"
	"leapin.dev/windows/internal/core"
	"leapin.dev/windows/internal/policy"
	"leapin.dev/windows/internal/runtime"
	"leapin.dev/windows/internal/sysproxy"
	"leapin.dev/windows/internal/webui"
)

func main() {
	if len(os.Args) < 2 {
		printUsage()
		os.Exit(0)
	}
	cmd := strings.ToLower(os.Args[1])
	args := os.Args[2:]

	switch cmd {
	case "version", "-v", "--version":
		fmt.Printf("leapin %s (windows-core)\n", core.Version)
	case "help", "-h", "--help":
		printUsage()
	case "run":
		cmdRun(args)
	case "rules":
		cmdRules(args)
	case "adblock":
		cmdAdBlock(args)
	case "dns":
		cmdDNS(args)
	case "import":
		cmdImport(args)
	case "export":
		cmdExport(args)
	case "proxy":
		cmdProxy(args)
	case "device":
		cmdDevice()
	default:
		fmt.Fprintf(os.Stderr, "unknown command: %s\n", cmd)
		printUsage()
		os.Exit(2)
	}
}

func printUsage() {
	fmt.Printf(`Leapin %s — One leap. No detour.

Usage:
  leapin run [--lan] [--sysproxy]     Start local proxy + DNS + control server in foreground
  leapin rules <host> [port]          Explain routing decision for a host
  leapin adblock <domain>             Test whether a domain is blocked by AdBlock
  leapin dns <host>                   Trace DNS resolution using current profile
  leapin import <file>                Import Clash YAML / Surge INI / JSON / URI subscription
  leapin export [clash|surge|json]    Export current profile
  leapin proxy on|off|status          Toggle or inspect Windows system proxy
  leapin device                       Print device ID and Ed25519 fingerprint
  leapin version                      Show version
`, core.Version)
}

func mustEngine() *runtime.Engine {
	eng, err := runtime.NewEngine("")
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		os.Exit(1)
	}
	return eng
}

func cmdRun(args []string) {
	allowLAN := false
	enableSys := false
	for _, a := range args {
		switch a {
		case "--lan":
			allowLAN = true
		case "--sysproxy":
			enableSys = true
		}
	}

	eng := mustEngine()
	if err := eng.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "failed to start engine: %v\n", err)
		os.Exit(1)
	}
	defer eng.Stop()

	prof := eng.Profile()
	ctrlPort := prof.General.ControlPort
	if ctrlPort == 0 {
		ctrlPort = 7900
	}
	ctrl, err := control.NewServer(eng, ctrlPort, allowLAN || prof.General.AllowControlLAN, webui.FS())
	if err != nil {
		fmt.Fprintf(os.Stderr, "failed to create control server: %v\n", err)
		os.Exit(1)
	}
	if err := ctrl.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "failed to start control server: %v\n", err)
		os.Exit(1)
	}
	defer ctrl.Stop()

	if enableSys {
		if err := eng.SetSystemProxy(true); err != nil {
			fmt.Fprintf(os.Stderr, "warning: could not enable system proxy: %v\n", err)
		}
	}

	fmt.Printf("Leapin %s running\n", core.Version)
	fmt.Printf("  Mixed proxy : 127.0.0.1:%d\n", eng.MixedPort())
	fmt.Printf("  Control API : http://127.0.0.1:%d/v1/status\n", ctrl.Port())
	fmt.Printf("  Web UI      : %s\n", ctrl.UIURL())
	fmt.Printf("  Token file  : %s\n", ctrl.TokenPath())

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM)
	<-sig
	fmt.Println("\nShutting down Leapin...")
}

func cmdRules(args []string) {
	if len(args) < 1 {
		fmt.Fprintln(os.Stderr, "usage: leapin rules <host> [port]")
		os.Exit(2)
	}
	port := uint16(443)
	if len(args) >= 2 {
		if p, err := strconv.Atoi(args[1]); err == nil && p > 0 && p <= 65535 {
			port = uint16(p)
		}
	}
	eng := mustEngine()
	dec := eng.Explain(args[0], port)
	fmt.Printf("Host    : %s:%d\n", args[0], port)
	fmt.Printf("Policy  : %s\n", dec.Policy)
	fmt.Printf("Outbound: %s (%s)\n", dec.Outbound.Name, dec.Outbound.Type)
	fmt.Printf("Rule    : %s\n", dec.MatchedRule)
	fmt.Printf("Chain   : %s\n", dec.ChainSummary)
	if dec.IsBlocked {
		fmt.Printf("Blocked : yes (%s)\n", dec.BlockedBy)
	}
}

func cmdAdBlock(args []string) {
	if len(args) < 1 {
		fmt.Fprintln(os.Stderr, "usage: leapin adblock <domain>")
		os.Exit(2)
	}
	eng := mustEngine()
	v := eng.CheckAdBlock(args[0])
	if v.Blocked {
		fmt.Printf("BLOCKED: %s (matched %s)\n", args[0], v.Rule)
	} else {
		fmt.Printf("ALLOWED: %s\n", args[0])
	}
}

func cmdDNS(args []string) {
	if len(args) < 1 {
		fmt.Fprintln(os.Stderr, "usage: leapin dns <host>")
		os.Exit(2)
	}
	eng := mustEngine()
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	tr := eng.DNSTrace(ctx, args[0])
	raw, _ := json.MarshalIndent(tr, "", "  ")
	fmt.Println(string(raw))
}

func cmdImport(args []string) {
	if len(args) < 1 {
		fmt.Fprintln(os.Stderr, "usage: leapin import <file>")
		os.Exit(2)
	}
	data, err := os.ReadFile(args[0])
	if err != nil {
		fmt.Fprintf(os.Stderr, "read file failed: %v\n", err)
		os.Exit(1)
	}
	eng := mustEngine()
	rep, err := eng.ImportContent(args[0], string(data), true)
	if err != nil {
		fmt.Fprintf(os.Stderr, "import failed: %v\n", err)
		os.Exit(1)
	}
	raw, _ := json.MarshalIndent(rep, "", "  ")
	fmt.Println(string(raw))
}

func cmdExport(args []string) {
	fmtName := "clash"
	if len(args) >= 1 {
		fmtName = strings.ToLower(args[0])
	}
	eng := mustEngine()
	prof := eng.Profile()
	switch fmtName {
	case "surge":
		fmt.Print(policy.ExportSurge(prof))
	case "json":
		raw, _ := json.MarshalIndent(prof, "", "  ")
		fmt.Println(string(raw))
	default:
		fmt.Print(policy.ExportClash(prof))
	}
}

func cmdProxy(args []string) {
	if len(args) < 1 {
		fmt.Fprintln(os.Stderr, "usage: leapin proxy on|off|status")
		os.Exit(2)
	}
	eng := mustEngine()
	switch strings.ToLower(args[0]) {
	case "on":
		prof := eng.Profile()
		if err := sysproxy.Enable("127.0.0.1", prof.General.MixedPort, prof.General.BypassDomains); err != nil {
			fmt.Fprintf(os.Stderr, "failed: %v\n", err)
			os.Exit(1)
		}
		fmt.Printf("System proxy enabled -> 127.0.0.1:%d\n", prof.General.MixedPort)
	case "off":
		if err := sysproxy.Disable(); err != nil {
			fmt.Fprintf(os.Stderr, "failed: %v\n", err)
			os.Exit(1)
		}
		fmt.Println("System proxy disabled")
	case "status":
		st := sysproxy.GetStatus()
		raw, _ := json.MarshalIndent(st, "", "  ")
		fmt.Println(string(raw))
	default:
		fmt.Fprintln(os.Stderr, "usage: leapin proxy on|off|status")
		os.Exit(2)
	}
}

func cmdDevice() {
	eng := mustEngine()
	id := eng.Identity()
	fmt.Printf("Device ID  : %s\n", id.DeviceID)
	fmt.Printf("Name       : %s\n", id.Name)
	fmt.Printf("Fingerprint: %s\n", id.Fingerprint)
	fmt.Printf("Public Key : %s\n", id.PublicKey)
}
