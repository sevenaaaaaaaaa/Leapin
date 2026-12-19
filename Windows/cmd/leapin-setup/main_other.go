//go:build !windows

package main

import (
	"fmt"
	"os"
)

func main() {
	fmt.Fprintf(os.Stderr, "leapin-setup is a Windows installer binary (payload bytes: %d)\n", len(embeddedPayload))
	os.Exit(1)
}
