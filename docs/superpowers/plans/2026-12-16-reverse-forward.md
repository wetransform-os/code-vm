# Reverse Port Forwards Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `code-vm forward --reverse PORT|HOST_PORT:GUEST_PORT...` makes host loopback ports reachable on the guest's `localhost` until Ctrl-C.

**Architecture:** A `--reverse` flag on the existing `forward` command. It reuses the spec parser and the ssh launcher (`runSSH`) and switches the ssh argv from `-L` to `-R`. It makes no guest-side or firewall changes.

**Tech Stack:** Go + cobra (`internal/cli`), bash VM integration suite (`test-vm-sandbox.sh`).

**Spec:** `docs/superpowers/specs/2026-12-16-reverse-forward-design.md`

## Global Constraints

- The host end of every reverse tunnel is `127.0.0.1`, and so is the guest bind: `-R 127.0.0.1:GUEST:127.0.0.1:HOST`. No spec syntax names any other address or host.
- The spec order is always `HOST_PORT:GUEST_PORT`, in both directions.
- The tunnel uses its own connection: `ControlMaster=no`, `ControlPath=none`, `ExitOnForwardFailure=yes`, exactly as `forward` does today.
- No change to `init-firewall.sh`, `set-firewall-mode.sh` or any guest file.
- Commits: Conventional Commits, no `Co-authored-by` trailer. CHANGELOG.md is generated from commits; don't edit it by hand.

## Review Focus

1. **The guest port is already taken in the guest** (e.g. `--reverse 3128`, Squid's port): the command must exit non-zero instead of leaving a tunnel that forwards nothing. VM test in Task 2.
2. **Two specs map to the same guest port** (`--reverse 8080:9000 8081:9000`): rejected before ssh runs. Repeating the *host* port (`8080:9000 8080:9001`) is allowed in reverse mode. Unit test in Task 1.
3. **A bind address in a reverse spec** (`--reverse 0.0.0.0:8080:8080`): rejected, so nothing ever listens on a guest interface other than loopback. Unit test in Task 1, VM test in Task 2.
4. **Stopping the command** (Ctrl-C / SIGINT): the guest listener closes. VM test in Task 2.
5. **Nothing is listening on the host port**: the tunnel still starts, and a guest connection fails at connect time. This is ssh's own behaviour and isn't tested; the README states it (Task 2).

---

### Task 1: `--reverse` flag on `forward`

**Files:**
- Modify: `internal/cli/forward.go`
- Test: `internal/cli/forward_test.go`

**Interfaces:**
- Produces: `forwardSSHArgs(sshConfig, host string, fwds []portForward, reverse bool) []string` and `parseForwards(specs []string, reverse bool) ([]portForward, error)`. Update every existing caller and test to pass `false`.

- [ ] **Step 1: Write the failing tests** in `internal/cli/forward_test.go`

```go
func TestReverseForwardSSHArgsBindGuestLoopbackToHostLoopback(t *testing.T) {
	got := forwardSSHArgs("/lima/code-sandbox/ssh.config", "lima-code-sandbox", []portForward{
		{Host: 8080, Guest: 8080},
		{Host: 3000, Guest: 5173},
	}, true)
	want := []string{
		"-F", "/lima/code-sandbox/ssh.config", "-N",
		"-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ExitOnForwardFailure=yes",
		"-R", "127.0.0.1:8080:127.0.0.1:8080",
		"-R", "127.0.0.1:5173:127.0.0.1:3000",
		"lima-code-sandbox",
	}
	// assert reflect.DeepEqual(got, want)
}

func TestParseForwardsDuplicateSideDependsOnDirection(t *testing.T) {
	// reverse: guest port repeated -> error mentioning "guest port 9000"
	_, err := parseForwards([]string{"8080:9000", "8081:9000"}, true)
	// want err != nil && strings.Contains(err.Error(), "guest port 9000")
	// reverse: host port repeated -> ok
	_, err = parseForwards([]string{"8080:9000", "8080:9001"}, true)
	// want err == nil
	// forward (unchanged): host port repeated -> error mentioning "host port 8080"
	_, err = parseForwards([]string{"8080:9000", "8080:9001"}, false)
}

func TestReverseForwardTunnelsThroughTheConfiguredInstance(t *testing.T) {
	// as TestForwardTunnelsThroughTheConfiguredInstance, with args
	// {"forward", "--reverse", "8080", "3000:5173"}; assert ssh args contain
	// "-R 127.0.0.1:8080:127.0.0.1:8080", "-R 127.0.0.1:5173:127.0.0.1:3000",
	// and none contain "-L"; output contains
	// "guest localhost:5173 -> host 127.0.0.1:3000" and lacks "http://".
}

func TestReverseForwardRejectsBindAddress(t *testing.T) {
	// args {"forward", "--reverse", "0.0.0.0:8080:8080"} -> error; fake ssh never ran.
}
```

Extend `TestForwardRefusesWhenNotRunning` with a `--reverse` case: same refusal, no boot, no ssh.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `go test ./internal/cli/ -run 'Forward' -v`
Expected: compile failure (too many arguments to `forwardSSHArgs` / `parseForwards`, unknown flag `--reverse`).

- [ ] **Step 3: Implement in `internal/cli/forward.go`**

- `forwardSSHArgs(..., reverse bool)`: when `reverse` is set, emit `-R 127.0.0.1:<Guest>:127.0.0.1:<Host>` instead of `-L`. Extend the doc comment: the guest-side listener is on loopback, so only processes in the VM reach it, and the host end is fixed to loopback so the host can't act as a proxy around the egress allowlist.
- `parseForwards(specs, reverse)`: deduplicate on `Guest` when reverse (error `guest port %d is forwarded more than once`), on `Host` otherwise (existing message).
- `newForwardCmd`: add `--reverse` (bool, help: `make host ports reachable on the guest's localhost instead`). Use `PORT|HOST_PORT:GUEST_PORT...` unchanged. Add a paragraph to `Long` explaining `--reverse`: host loopback ports appear on the guest's `localhost` for every process in the VM, the agent included, until Ctrl-C. Output per port when reverse: `guest localhost:%d -> host 127.0.0.1:%d` (Guest, Host). Keep the `Press Ctrl-C to stop forwarding.` line. In the not-running error, drop "and the server inside it" when reverse (the server is on the host).

- [ ] **Step 4: Run the tests to verify they pass**

Run: `go test ./internal/cli/ && mise run lint && mise run fmt-check`
Expected: PASS, no lint findings.

- [ ] **Step 5: Commit**

```bash
git add internal/cli/forward.go internal/cli/forward_test.go
git commit -m "feat(cli): add forward --reverse to reach host ports from the guest"
```

### Task 2: VM integration test and README

**Files:**
- Modify: `test-vm-sandbox.sh` (the "Host exposure" section, right after the `forward rejects a bind address` assertion)
- Modify: `README.md` (command table row for `forward`; new subsection after "Reaching guest servers from the host")

**Interfaces:**
- Consumes: `code-vm forward --reverse` from Task 1; the existing helpers `agent`, `pass`, `fail`, `assert_fails`, `CODE_VM_ARGS`.

- [ ] **Step 1: Add the VM assertions**

Port choice: host 18090 → guest 18091, to show the mapping. Sequence:
1. On the host: `python3 -m http.server 18090 --bind 127.0.0.1 --directory "$(mktemp -d)" >/dev/null 2>&1 &`, keep its PID.
2. `"${CODE_VM_ARGS[@]}" forward --reverse 18090:18091 >/dev/null 2>&1 &`, keep its PID, `sleep 3`.
3. `pass/fail "forward --reverse makes a host port reachable from the agent"` on `agent curl -fsS -o /dev/null --max-time 10 http://localhost:18091/`. Rely on the agent's `no_proxy`; no `--noproxy`, so the test also proves the default environment works.
4. `pass/fail "forward --reverse binds only the guest loopback"`: `agent ss -tlnH 'sport = :18091'` prints only local addresses matching `^127\.0\.0\.1:18091$` (column 4), and at least one line.
5. `kill -INT` the forward, `wait`, then `pass/fail "stopping forward --reverse closes the guest port"`: the same `ss` query prints nothing.
6. Kill the host http.server.
7. `assert_fails "forward --reverse fails when the guest port is taken" "${CODE_VM_ARGS[@]}" forward --reverse 18090:3128` (Squid holds 3128 in the guest; `ExitOnForwardFailure` must make it exit non-zero). Wrap in `timeout 20` so a regression hangs for 20 s, not forever.
8. `assert_fails "forward --reverse rejects a bind address" "${CODE_VM_ARGS[@]}" forward --reverse 0.0.0.0:18090:18091`

If step 3 fails because the guest sshd refuses remote forwards, that's the spec's open question. Stop and report it instead of changing sshd config.

- [ ] **Step 2: Run the suite**

Run: `mise run build && mise run test:vm` (~15–20 min, needs KVM; uses its own `code-sandbox-test` instance)
Expected: the five new assertions report pass, with no new failures.

- [ ] **Step 3: Update `README.md`**

- Command table: add a row `code-vm forward --reverse <port>...` | `Reach host ports on the guest's localhost until Ctrl-C`.
- New subsection `### Reaching host services from the guest` after the guest-servers one. It covers: the use case (a local service or a `kubectl port-forward`/`ssh -L` to a remote API, for the agent to test against), examples (`code-vm forward --reverse 8080`, `code-vm forward --reverse 3000:5173` = host :3000 → guest :5173), that the host end is always `127.0.0.1` and other host addresses can't be targeted, that the guest end binds the guest's loopback and every process in the VM including the agent can use it while the command runs, that the firewall is unchanged and the host stays unreachable otherwise, that nothing listening on the host means connection refused in the guest, the TLS caveat (an HTTPS API forwarded this way is called as `localhost`, so certificates won't match: use `curl --resolve api.example.com:8443:127.0.0.1`, or the equivalent), and that containers in the VM can't reach it (their `localhost` is their own).

- [ ] **Step 4: Commit**

```bash
git add test-vm-sandbox.sh && git commit -m "test(vm): cover forward --reverse end to end"
git add README.md && git commit -m "docs: document reaching host services with forward --reverse"
```
