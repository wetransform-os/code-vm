package cli

import (
	"os/exec"
	"syscall"
)

// tieToParent has the kernel send ssh SIGTERM when code-vm dies, which covers
// what relaying cannot: a SIGKILL, or a crash. Without it the tunnel, and for
// --reverse the guest's access to a host service, would outlive the command.
// The signal fires when the forking OS thread exits; the Go runtime keeps its
// threads for the life of the process unless a goroutine exits while locked
// to one, which runSSH never does.
func tieToParent(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGTERM}
}
