package cli

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"reflect"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestParseForward(t *testing.T) {
	for _, tc := range []struct {
		spec string
		want portForward
	}{
		{"8080", portForward{Host: 8080, Guest: 8080}},
		{"3000:8080", portForward{Host: 3000, Guest: 8080}},
		{"1:65535", portForward{Host: 1, Guest: 65535}},
	} {
		got, err := parseForward(tc.spec)
		if err != nil {
			t.Errorf("parseForward(%q): %v", tc.spec, err)
			continue
		}
		if got != tc.want {
			t.Errorf("parseForward(%q) = %+v, want %+v", tc.spec, got, tc.want)
		}
	}
}

// A bind address in the spec is refused rather than passed through: the host
// side is always loopback, so the guest server is never reachable from the
// network the host sits on.
func TestParseForwardRejectsInvalidSpecs(t *testing.T) {
	for _, spec := range []string{
		"", "0", "65536", "-1", "http", "80:", ":80", "1:2:3",
		"0.0.0.0:8080:8080", "localhost:8080", " 8080",
	} {
		if got, err := parseForward(spec); err == nil {
			t.Errorf("parseForward(%q) = %+v, want an error", spec, got)
		}
	}
}

// Lima's ssh config multiplexes over a persistent master; a forward opened
// through it would outlive code-vm, so the tunnel must not use it.
func TestForwardSSHArgsBindHostLoopbackOnly(t *testing.T) {
	got := forwardSSHArgs("/lima/code-sandbox/ssh.config", "lima-code-sandbox", []portForward{
		{Host: 8080, Guest: 8080},
		{Host: 3000, Guest: 5173},
	}, false)
	want := []string{
		"-F", "/lima/code-sandbox/ssh.config",
		"-N",
		"-o", "ControlMaster=no",
		"-o", "ControlPath=none",
		"-o", "ExitOnForwardFailure=yes",
		"-L", "127.0.0.1:8080:127.0.0.1:8080",
		"-L", "127.0.0.1:3000:127.0.0.1:5173",
		"lima-code-sandbox",
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("forwardSSHArgs =\n  %q\nwant\n  %q", got, want)
	}
}

// The reverse tunnel listens on the guest's loopback only, and its host end is
// fixed to the host's loopback: the host must never become a proxy that lets
// the guest reach other addresses around the egress allowlist.
func TestReverseForwardSSHArgsBindGuestLoopbackToHostLoopback(t *testing.T) {
	got := forwardSSHArgs("/lima/code-sandbox/ssh.config", "lima-code-sandbox", []portForward{
		{Host: 8080, Guest: 8080},
		{Host: 3000, Guest: 5173},
	}, true)
	want := []string{
		"-F", "/lima/code-sandbox/ssh.config",
		"-N",
		"-o", "ControlMaster=no",
		"-o", "ControlPath=none",
		"-o", "ExitOnForwardFailure=yes",
		"-R", "127.0.0.1:8080:127.0.0.1:8080",
		"-R", "127.0.0.1:5173:127.0.0.1:3000",
		"lima-code-sandbox",
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("forwardSSHArgs(reverse) =\n  %q\nwant\n  %q", got, want)
	}
}

// The listening side may not repeat: that is the host for a forward and the
// guest for a reverse forward. The other side may repeat freely.
func TestParseForwardsDuplicateSideDependsOnDirection(t *testing.T) {
	if _, err := parseForwards([]string{"8080:9000", "8081:9000"}, true); err == nil || !strings.Contains(err.Error(), "guest port 9000") {
		t.Errorf("reverse with a repeated guest port: err = %v, want a guest port 9000 error", err)
	}
	if _, err := parseForwards([]string{"8080:9000", "8080:9001"}, true); err != nil {
		t.Errorf("reverse with a repeated host port: %v, want no error", err)
	}
	if _, err := parseForwards([]string{"8080:9000", "8080:9001"}, false); err == nil || !strings.Contains(err.Error(), "host port 8080") {
		t.Errorf("forward with a repeated host port: err = %v, want a host port 8080 error", err)
	}
	if _, err := parseForwards([]string{"8080:9000", "8081:9000"}, false); err != nil {
		t.Errorf("forward with a repeated guest port: %v, want no error", err)
	}
}

// installFakeSSH replaces the ssh launcher and records its argv.
func installFakeSSH(t *testing.T) *[][]string {
	t.Helper()
	var calls [][]string
	old := runSSH
	runSSH = func(_ context.Context, args []string) error {
		calls = append(calls, args)
		return nil
	}
	t.Cleanup(func() { runSSH = old })
	return &calls
}

func TestForwardTunnelsThroughTheConfiguredInstance(t *testing.T) {
	root := NewRootCmd()
	withScratchConfig(t)
	r := installFakeClient(t, "Running")
	ssh := installFakeSSH(t)

	var out bytes.Buffer
	root.SetOut(&out)
	root.SetErr(&out)
	root.SetArgs([]string{"forward", "8080", "3000:5173"})
	if err := root.Execute(); err != nil {
		t.Fatalf("forward: %v\n%s", err, out.String())
	}

	if !ranAny(r.calls, "list code-sandbox-clitest --format {{.SSHConfigFile}}") {
		t.Errorf("expected the ssh config to be looked up for the configured instance, calls=%v", r.calls)
	}
	if len(*ssh) != 1 {
		t.Fatalf("ssh ran %d times, want 1", len(*ssh))
	}
	args := strings.Join((*ssh)[0], " ")
	for _, want := range []string{
		"-L 127.0.0.1:8080:127.0.0.1:8080",
		"-L 127.0.0.1:3000:127.0.0.1:5173",
		"lima-code-sandbox-clitest",
	} {
		if !strings.Contains(args, want) {
			t.Errorf("ssh args %q lack %q", args, want)
		}
	}
	for _, want := range []string{"http://localhost:8080", "http://localhost:3000"} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("output lacks %q:\n%s", want, out.String())
		}
	}
}

func TestReverseForwardTunnelsThroughTheConfiguredInstance(t *testing.T) {
	root := NewRootCmd()
	withScratchConfig(t)
	r := installFakeClient(t, "Running")
	ssh := installFakeSSH(t)

	var out bytes.Buffer
	root.SetOut(&out)
	root.SetErr(&out)
	root.SetArgs([]string{"forward", "--reverse", "8080", "3000:5173"})
	if err := root.Execute(); err != nil {
		t.Fatalf("forward --reverse: %v\n%s", err, out.String())
	}

	if !ranAny(r.calls, "list code-sandbox-clitest --format {{.SSHConfigFile}}") {
		t.Errorf("expected the ssh config to be looked up for the configured instance, calls=%v", r.calls)
	}
	if len(*ssh) != 1 {
		t.Fatalf("ssh ran %d times, want 1", len(*ssh))
	}
	args := strings.Join((*ssh)[0], " ")
	for _, want := range []string{
		"-R 127.0.0.1:8080:127.0.0.1:8080",
		"-R 127.0.0.1:5173:127.0.0.1:3000",
		"lima-code-sandbox-clitest",
	} {
		if !strings.Contains(args, want) {
			t.Errorf("ssh args %q lack %q", args, want)
		}
	}
	if strings.Contains(args, "-L ") {
		t.Errorf("ssh args %q carry a local forward", args)
	}
	for _, want := range []string{
		"guest 127.0.0.1:8080 -> host 127.0.0.1:8080",
		"guest 127.0.0.1:5173 -> host 127.0.0.1:3000",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("output lacks %q:\n%s", want, out.String())
		}
	}
	if strings.Contains(out.String(), "http://") {
		t.Errorf("reverse output offers a host URL:\n%s", out.String())
	}
}

// A forward is for reaching a server that is already running in the guest, so
// a stopped VM is an error rather than a reason to boot it.
func TestForwardRefusesWhenNotRunning(t *testing.T) {
	for _, tc := range []struct{ status, flag string }{
		{"", ""}, {"Stopped", ""}, {"Stopped", "--reverse"},
	} {
		status := tc.status
		t.Run("status="+status+tc.flag, func(t *testing.T) {
			root := NewRootCmd()
			withScratchConfig(t)
			r := installFakeClient(t, status)
			ssh := installFakeSSH(t)

			root.SetOut(&bytes.Buffer{})
			root.SetErr(&bytes.Buffer{})
			args := []string{"forward", "8080"}
			if tc.flag != "" {
				args = append(args, tc.flag)
			}
			root.SetArgs(args)
			err := root.Execute()
			if err == nil || !strings.Contains(err.Error(), "not running") {
				t.Errorf("err = %v, want a not-running refusal", err)
			}
			if r.started() {
				t.Error("forward must not boot the VM")
			}
			if len(*ssh) != 0 {
				t.Errorf("ssh ran despite the VM not running: %v", *ssh)
			}
		})
	}
}

func TestForwardRejectsBadArgsBeforeTouchingTheVM(t *testing.T) {
	for _, args := range [][]string{
		{"forward"},
		{"forward", "web"},
		{"forward", "8080", "8080"},
		{"forward", "8080", "8080:9090"},
		{"forward", "--reverse", "0.0.0.0:8080:8080"},
		{"forward", "--reverse", "localhost:8080:8080"},
		{"forward", "--reverse", "9000", "8080:9000"},
	} {
		t.Run(strings.Join(args, " "), func(t *testing.T) {
			root := NewRootCmd()
			withScratchConfig(t)
			r := installFakeClient(t, "Running")
			ssh := installFakeSSH(t)

			root.SetOut(&bytes.Buffer{})
			root.SetErr(&bytes.Buffer{})
			root.SetArgs(args)
			if err := root.Execute(); err == nil {
				t.Error("expected an error")
			}
			if len(r.calls) != 0 || len(*ssh) != 0 {
				t.Errorf("expected no VM or ssh interaction, limactl=%v ssh=%v", r.calls, *ssh)
			}
		})
	}
}

// A signal sent to code-vm alone, as a script stopping a background forward
// does, never reaches ssh through a terminal process group. It must be relayed,
// or code-vm waits forever on a tunnel that keeps the host port open.
func TestRunSSHRelaysTerminationAndStopsCleanly(t *testing.T) {
	// SIGHUP too: a hangup sent to code-vm alone would otherwise end it and
	// orphan ssh, leaving the tunnel (for --reverse, host access) open.
	for _, sig := range []syscall.Signal{syscall.SIGTERM, syscall.SIGHUP, syscall.SIGQUIT} {
		t.Run(sig.String(), func(t *testing.T) {
			if sig == syscall.SIGHUP && signal.Ignored(syscall.SIGHUP) {
				t.Skip("the test runs under nohup; runSSH rightly leaves an ignored hangup alone")
			}
			testRunSSHRelays(t, sig)
		})
	}
}

func testRunSSHRelays(t *testing.T, sig syscall.Signal) {
	dir := t.TempDir()
	mark := filepath.Join(dir, "started")
	script := "#!/bin/sh\ntouch \"$CODE_VM_TEST_MARK\"\nexec sleep 30\n"
	if err := os.WriteFile(filepath.Join(dir, "ssh"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("CODE_VM_TEST_MARK", mark)

	done := make(chan error, 1)
	go func() { done <- runSSH(context.Background(), nil) }()

	// The mark exists only once ssh started, which is after runSSH subscribed
	// to the signal — so the signal below cannot kill the test binary.
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := os.Stat(mark); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("fake ssh never started")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err := syscall.Kill(os.Getpid(), sig); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Errorf("runSSH = %v, want nil for a signalled stop", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("runSSH did not return: the signal was not relayed to ssh")
	}
}

// Under nohup, code-vm starts with SIGHUP ignored, and ssh must inherit that:
// subscribing to SIGHUP would switch it back on, and a closing terminal would
// then end a tunnel the user asked to keep. It runs in a child process because
// signal.Reset does not undo signal.Ignore: ignoring SIGHUP here would leak
// into every later test in this binary.
func TestRunSSHKeepsAnInheritedIgnoredHangup(t *testing.T) {
	if os.Getenv("CODE_VM_TEST_NOHUP") == "1" {
		signal.Ignore(syscall.SIGHUP)
		if err := runSSH(context.Background(), nil); err != nil {
			fmt.Fprintf(os.Stderr, "runSSH = %v, want ssh to ignore the hangup and exit 0\n", err)
			os.Exit(1)
		}
		os.Exit(0)
	}

	dir := t.TempDir()
	survived := filepath.Join(dir, "survived")
	script := "#!/bin/sh\nkill -HUP $$\ntouch \"$CODE_VM_TEST_MARK\"\n"
	if err := os.WriteFile(filepath.Join(dir, "ssh"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	child := exec.Command(os.Args[0], "-test.run=^TestRunSSHKeepsAnInheritedIgnoredHangup$")
	child.Env = append(os.Environ(),
		"CODE_VM_TEST_NOHUP=1",
		"CODE_VM_TEST_MARK="+survived,
		"PATH="+dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	if out, err := child.CombinedOutput(); err != nil {
		t.Errorf("child: %v\n%s", err, out)
	}
	if _, err := os.Stat(survived); err != nil {
		t.Error("ssh did not survive a hangup that code-vm was started ignoring")
	}
}
