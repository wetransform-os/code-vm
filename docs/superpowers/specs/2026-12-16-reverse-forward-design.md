# Reverse port forwards: host ports on demand inside the VM

Short design (small change).

## Intent

The host sometimes runs something worth testing against: a local service, or
a port-forward (`kubectl port-forward`, `ssh -L`) to a remote API. The agent
in the VM should be able to call it, for example to check how an API
behaves, for as long as the user wants and no longer. Today it can't: the
guest firewall rejects all agent traffic to the host gateway, in every mode,
`open` included (`init-firewall.sh`). That stays as it is.

## Goals

- The user opens chosen host ports to the VM from the host, on demand.
- Inside the VM the port appears on `localhost:PORT` (or a different port,
  if one is mapped), for any process in the VM. The agent's environment
  already has `no_proxy=localhost,127.0.0.1`, so HTTP clients skip Squid.
- The access ends when the command ends (Ctrl-C or SIGTERM).
- Host services bound only to `127.0.0.1` work, which is how most
  port-forwards are bound.

## Non-goals

- Reaching the port from Docker containers in the VM. A container's
  localhost is its own. This is a possible follow-up.
- Persisting forwards in config or across VM restarts.
- Fixing TLS name mismatches when the host port forwards to a remote HTTPS
  API: the agent calls `localhost`, so it needs `--resolve`, `-k` or the
  equivalent. Document this and leave it there.

## Anti-goals

- The host becoming a general proxy that bypasses the egress allowlist. The
  host end of the tunnel is always `127.0.0.1`. There is no syntax for any
  other host or address.
- Any change to the firewall rules or their boot-time verification.
- The tunnel outliving the command, as it would if it rode on Lima's
  ControlMaster.

## Approaches

- **A. Reverse SSH tunnel, mirroring `code-vm forward` (chosen).**
  `ssh -R` over its own connection, in the foreground until Ctrl-C. It
  doesn't touch the firewall, because guest loopback traffic is already
  accepted. It reuses a pattern that's already tested.
- **B. Firewall exception per port** (agent → gateway:PORT accepted before
  the gateway reject). Dropped: it changes the rule set that
  `init-firewall.sh` checks at boot, the exception lasts until removed or a
  reboot rather than until a process stops, and it can't map a different
  port.
- **C. Lima `portForwards` with `reverse: true`.** Dropped: it lives in the
  VM config and needs a VM restart, so it isn't on demand.

## Design

- **CLI:** `code-vm forward --reverse PORT|HOST_PORT:GUEST_PORT...`
  (my call: a flag on the existing command, not a new verb). The mapping
  order stays HOST_PORT:GUEST_PORT in both directions, so the syntax means
  the same thing either way. `parseForwards` is reused. Duplicate checks
  apply to the guest port when the flag is set, because that's the side
  that listens.
- **ssh argv:** the same as `forwardSSHArgs` (own connection,
  `ControlMaster=no`, `ControlPath=none`, `ExitOnForwardFailure=yes`), with
  `-R 127.0.0.1:GUEST:127.0.0.1:HOST` for each port.
  `ExitOnForwardFailure` turns a guest port that's already in use into an
  error.
- **Output:** one line per port, e.g.
  `host localhost:8080 -> guest localhost:8080`, then the Ctrl-C hint.
  There's no check that anything is listening on the host. If nothing is,
  connections in the guest fail when they're made, which is ssh's normal
  behaviour.
- **Precondition:** the VM must be running, the same as for `forward`.
- **Docs:** a README section next to `forward`, covering when to use it,
  that every process in the VM (the agent included) can reach the port while
  the command runs, and the TLS/Host-name caveat.
- **Tests:** unit tests for the argv and for the duplicate-guest-port check.
  A VM integration test in `test-vm-sandbox.sh`: start a host listener on
  loopback, run `forward --reverse`, have the agent reach it on guest
  localhost, check that the guest listener is bound only to `127.0.0.1`,
  then stop the forward and check that the guest port is closed.

## Left to the builder

- Whether the guest's sshd needs any setting to allow `-R`. Its defaults
  allow it, and nothing in the repo restricts it today. Confirm this in the
  integration test.
- The exact help text and the wording of the README.
