package cli

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"strconv"
	"strings"
	"syscall"

	"github.com/spf13/cobra"
)

// portForward maps a host loopback port to a guest loopback port.
type portForward struct {
	Host, Guest int
}

// parseForward accepts PORT or HOST_PORT:GUEST_PORT. A bind address is not
// part of the syntax: the host side is always 127.0.0.1, so a forward never
// exposes the guest to the network the host sits on.
func parseForward(spec string) (portForward, error) {
	parts := strings.Split(spec, ":")
	if len(parts) > 2 {
		return portForward{}, fmt.Errorf("invalid forward %q; want PORT or HOST_PORT:GUEST_PORT", spec)
	}
	ports := make([]int, len(parts))
	for i, p := range parts {
		n, err := strconv.Atoi(p)
		if err != nil || n < 1 || n > 65535 || strconv.Itoa(n) != p {
			return portForward{}, fmt.Errorf("invalid forward %q; ports must be numbers from 1 to 65535", spec)
		}
		ports[i] = n
	}
	if len(ports) == 1 {
		return portForward{Host: ports[0], Guest: ports[0]}, nil
	}
	return portForward{Host: ports[0], Guest: ports[1]}, nil
}

// forwardSSHArgs builds the ssh argv for the tunnel. The guest end is
// 127.0.0.1 too: sshd connects from inside the guest, which reaches servers
// bound to loopback as well as wildcard binds and Docker-published ports.
// Lima's ssh config multiplexes connections over a persistent master process
// (ControlMaster auto, ControlPersist yes). A forward requested through that
// master is owned by the master and stays open after the client exits, so
// the tunnel opens its own connection; then the listener lives in this ssh
// process and closes with it. ExitOnForwardFailure turns a host port already
// in use into an error instead of a tunnel that silently forwards nothing.
//
// With reverse set the direction flips: ssh -R listens on the guest's
// loopback, so only processes inside the VM reach it, and connects to the
// host's loopback. The host end is fixed to 127.0.0.1 so the tunnel can never
// make the host a proxy to other addresses around the guest's egress
// allowlist; the guest firewall is left untouched, since guest loopback
// traffic is already allowed.
func forwardSSHArgs(sshConfig, host string, fwds []portForward, reverse bool) []string {
	args := []string{
		"-F", sshConfig, "-N",
		"-o", "ControlMaster=no",
		"-o", "ControlPath=none",
		"-o", "ExitOnForwardFailure=yes",
	}
	for _, f := range fwds {
		if reverse {
			args = append(args, "-R", fmt.Sprintf("127.0.0.1:%d:127.0.0.1:%d", f.Guest, f.Host))
		} else {
			args = append(args, "-L", fmt.Sprintf("127.0.0.1:%d:127.0.0.1:%d", f.Host, f.Guest))
		}
	}
	return append(args, host)
}

// runSSH is a package variable so tests can substitute a fake. It runs ssh in
// the foreground until it exits. An interrupt, terminate, quit or hangup signal ends the
// tunnel and counts as a normal stop. Ctrl-C reaches ssh through the
// terminal's process group, but a signal sent to code-vm alone (a script
// stopping a background forward) does not, so it is relayed explicitly.
var runSSH = func(ctx context.Context, args []string) error {
	// Notify rather than ignore: an ignored signal is inherited across exec,
	// which would leave ssh deaf to Ctrl-C. SIGINT is subscribed even when it
	// was inherited ignored, as it is for a script's background job, so the
	// script can still stop the forward. SIGHUP is not: an ignored hangup
	// means nohup, and ssh must inherit it to keep the tunnel the user asked
	// to keep.
	sigs := make(chan os.Signal, 2)
	relayed := []os.Signal{os.Interrupt, syscall.SIGTERM, syscall.SIGQUIT}
	if !signal.Ignored(syscall.SIGHUP) {
		relayed = append(relayed, syscall.SIGHUP)
	}
	signal.Notify(sigs, relayed...)
	defer signal.Stop(sigs)

	cmd := exec.CommandContext(ctx, "ssh", args...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	tieToParent(cmd)
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start ssh: %w", err)
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	var err error
	select {
	case sig := <-sigs:
		_ = cmd.Process.Signal(sig)
		<-done
		return nil
	case err = <-done:
	}
	// A Ctrl-C that ssh exited on can land just after Wait returns.
	select {
	case <-sigs:
		return nil
	default:
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return fmt.Errorf("ssh tunnel exited with status %d", ee.ExitCode())
	}
	return err
}

// parseForwards parses every spec and rejects a repeated listening port: the
// host port for a forward, the guest port for a reverse forward.
func parseForwards(specs []string, reverse bool) ([]portForward, error) {
	fwds := make([]portForward, 0, len(specs))
	seen := map[int]bool{}
	for _, spec := range specs {
		f, err := parseForward(spec)
		if err != nil {
			return nil, err
		}
		side, port := "host", f.Host
		if reverse {
			side, port = "guest", f.Guest
		}
		if seen[port] {
			return nil, fmt.Errorf("%s port %d is forwarded more than once", side, port)
		}
		seen[port] = true
		fwds = append(fwds, f)
	}
	return fwds, nil
}

func newForwardCmd() *cobra.Command {
	var reverse bool
	cmd := &cobra.Command{
		Use:   "forward PORT|HOST_PORT:GUEST_PORT...",
		Short: "Forward guest ports to localhost on the host until Ctrl-C",
		Long: "Forward guest ports to the host's loopback interface, so a server\n" +
			"running in the VM opens in a host browser. PORT forwards the same\n" +
			"port number; HOST_PORT:GUEST_PORT maps a different one. The forward\n" +
			"lasts until Ctrl-C and is never reachable from other machines.\n\n" +
			"With --reverse the direction flips: host ports on 127.0.0.1 appear\n" +
			"on the guest's 127.0.0.1 (IPv4 only, so call it by that address,\n" +
			"not localhost), for every process in the VM including the agent,\n" +
			"until Ctrl-C. Use it to let the agent call a service running on the\n" +
			"host, or a port-forward the host holds to a remote API. The spec\n" +
			"order stays HOST_PORT:GUEST_PORT.",
		Args: cobra.MinimumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			fwds, err := parseForwards(args, reverse)
			if err != nil {
				return err
			}
			c, _, err := loadConfig()
			if err != nil {
				return err
			}
			cl := clientFor(c)
			status, err := cl.Status(cmd.Context())
			if err != nil {
				return err
			}
			if status != "Running" && reverse {
				return fmt.Errorf("instance %s is not running; start it with `code-vm start` first", c.Instance)
			}
			if status != "Running" {
				return fmt.Errorf("instance %s is not running; start it with `code-vm start` and the server inside it first", c.Instance)
			}
			sshConfig, err := cl.SSHConfigFile(cmd.Context())
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			for _, f := range fwds {
				if reverse {
					// 127.0.0.1, not localhost: the guest listener is IPv4 only,
					// and a client that tries ::1 first for localhost could reach
					// a guest service on [::1] at the same port instead.
					fmt.Fprintf(out, "guest 127.0.0.1:%d -> host 127.0.0.1:%d\n", f.Guest, f.Host)
				} else {
					fmt.Fprintf(out, "http://localhost:%d -> guest port %d\n", f.Host, f.Guest)
				}
			}
			fmt.Fprintln(out, "Press Ctrl-C to stop forwarding.")
			return runSSH(cmd.Context(), forwardSSHArgs(sshConfig, cl.SSHHost(), fwds, reverse))
		},
	}
	cmd.Flags().BoolVar(&reverse, "reverse", false, "make host ports reachable on the guest's 127.0.0.1 instead")
	return cmd
}
