//go:build !linux

package cli

import "os/exec"

// tieToParent is a no-op outside Linux: macOS has no parent-death signal, so
// a SIGKILLed code-vm there leaves ssh running until it is stopped by hand.
func tieToParent(*exec.Cmd) {}
