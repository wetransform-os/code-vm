package cli

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// A SIGKILL cannot be relayed, so on Linux the kernel must end ssh when
// code-vm dies; otherwise the tunnel, and for --reverse the guest's access to
// a host service, outlives the command with nothing left to show for it.
func TestRunSSHStopsWhenCodeVMIsKilled(t *testing.T) {
	if os.Getenv("CODE_VM_TEST_AS_PARENT") == "1" {
		_ = runSSH(context.Background(), nil)
		os.Exit(0)
	}
	dir := t.TempDir()
	pidFile := filepath.Join(dir, "ssh.pid")
	script := "#!/bin/sh\necho $$ > \"$CODE_VM_TEST_MARK.tmp\"\nmv \"$CODE_VM_TEST_MARK.tmp\" \"$CODE_VM_TEST_MARK\"\nexec sleep 30\n"
	if err := os.WriteFile(filepath.Join(dir, "ssh"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	parent := exec.Command(os.Args[0], "-test.run=^TestRunSSHStopsWhenCodeVMIsKilled$")
	parent.Env = append(os.Environ(),
		"CODE_VM_TEST_AS_PARENT=1",
		"CODE_VM_TEST_MARK="+pidFile,
		"PATH="+dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	if err := parent.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = parent.Process.Kill(); _ = parent.Wait() })

	var sshPID int
	deadline := time.Now().Add(10 * time.Second)
	for sshPID == 0 {
		if b, err := os.ReadFile(pidFile); err == nil {
			sshPID, _ = strconv.Atoi(strings.TrimSpace(string(b)))
		}
		if time.Now().After(deadline) {
			t.Fatal("fake ssh never started")
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Cleanup(func() { _ = syscall.Kill(sshPID, syscall.SIGKILL) })

	if err := parent.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = parent.Wait()

	deadline = time.Now().Add(5 * time.Second)
	for alive(sshPID) {
		if time.Now().After(deadline) {
			t.Fatalf("ssh (pid %d) still runs after code-vm was killed", sshPID)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// alive reports whether pid exists and is not a zombie awaiting its reaper.
func alive(pid int) bool {
	b, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return false
	}
	// The state follows the parenthesised command name.
	s := string(b)
	i := strings.LastIndexByte(s, ')')
	return i < 0 || i+2 >= len(s) || s[i+2] != 'Z'
}
