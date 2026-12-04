# Browser Verification Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every code-vm sandbox gives Claude Code and OpenCode a preinstalled, pinned headless-browser MCP server (Playwright MCP), so agents can verify UI work.

**Architecture:** Provisioning installs Chromium's system libraries and fonts.
After boot completes, a background unit fetches three things:
- a private pinned Node (via mise);
- `@playwright/mcp`;
- its matching Chromium.

The fetch runs as an unprivileged, firewall-confined user. Root then takes
ownership and swaps the result into a versioned directory, which the symlink
`/opt/playwright-mcp` points at. A root-owned launcher,
`/usr/local/bin/sandbox-browser-mcp`, starts the browser with fixed flags
(headless, isolated, no Chromium sandbox, through Squid). Claude Code is
registered in the agent's `~/.claude.json` by a helper that runs **as the
agent**, invoked from `lock-settings.sh` on every boot and every
`config apply`. OpenCode is registered through a root-owned system config.

**Tech Stack:** Bash guest scripts, systemd, Go (embed and delivery), Lima, Node/npm, `@playwright/mcp`, jq, Renovate.

**Spec:** `docs/superpowers/specs/2026-12-04-browser-verification-design.md`

## Global Constraints

- The deny list in `internal/guest/files/config/.claude/settings.json` stays unchanged (`npx *`, `npm install *`, `npm exec *` and `pip install *` remain denied). No allow rule for the MCP tools: `defaultMode` is `bypassPermissions`, so none is needed.
- Do not create `/etc/claude-code/managed-mcp.json` or `managedMcpServers`. Both are rejected in the spec.
- Install prefix `/opt/playwright-mcp` (a symlink to `/opt/playwright-mcp-<version>-node<version>`). Node at `/opt/playwright-mcp/node/bin/node`, browsers at `/opt/playwright-mcp/browsers`, launcher `/usr/local/bin/sandbox-browser-mcp`. All are root-owned and **readable and executable but not writable** by the agent (directories 0755, files 0644/0755).
- No system `nodejs`/`npm` packages. Node is private to the install prefix and never on the agent's PATH.
- **No downloaded code ever runs as root.** That covers mise's Node, npm, Playwright's CLI and the package itself. The fetch runs as the system user `sandbox-browser` (no login shell, no home beyond its staging area). The firewall confines that user to Squid, like every uid other than root, `_apt` and `proxy` (`init-firewall.sh`). Root only validates, runs `chown`/`chmod`, and renames.
- **Root never reads or writes `~/.claude.json`.** The registration helper runs as the agent, with `setpriv`, a clean environment and a system-only PATH, the same pattern as `run_as_agent` in `update-agent-clis.sh`.
- The install never delays `code-vm start`. It runs in `sandbox-browser-install.service`, started with `systemctl start --no-block` after `sandbox-boot.sh` has written its completion marker, with `TimeoutStartSec=900`.
- MCP server name `browser`, in both agents.
- Launcher flags are fixed, **each quoted**, with no pass-through `"$@"`: `--browser chromium --headless --isolated --no-sandbox --proxy-server 'http://localhost:3128' --proxy-bypass 'localhost,*.localhost,127.0.0.0/8,[::1]'`. Unquoted, `*` and `[::1]` would be glob-expanded against the agent's working directory. The Chromium sandbox is off because Ubuntu 26.04's AppArmor blocks it for unprivileged users, and the VM is the sandbox.
- A failed browser install or registration logs a warning and never fails provisioning, boot or `config apply`.
- npm runs only with `--ignore-scripts`. The browser is fetched explicitly with Playwright's own CLI.
- Commits: Conventional Commits, no `Co-authored-by` trailer. Branch `feat/browser-verification` already exists.
- Shell scripts pass `mise run lint` (shellcheck) and `mise run fmt-check` (shfmt).

## Review Focus

1. **`~/.claude.json` is large, empty, not a single JSON object, or already correct.** Expected: the file is never truncated or emptied; keys other than `mcpServers.browser` keep their values; an already-correct file isn't rewritten at all. Tests: Task 3. (Lost concurrent writes from a live Claude session, when the entry *does* need restoring, are an accepted, documented limit. See the spec.)
2. **Chromium launched as the unprivileged agent on Ubuntu 26.04** (AppArmor restricts unprivileged user namespaces). Expected: it starts, because the launcher passes `--no-sandbox`. Test: the Task 4 smoke test runs as the agent.
3. **npm registry, nodejs.org or the Playwright CDN unreachable, a bad pin, or two install runs at once.** Expected: `code-vm start` is not delayed; the install fails with a warning; an existing install keeps working; concurrent runs serialize. Tests: Task 2.
4. **Agent session started before the first install finishes.** Expected: the browser tool fails with a message naming `journalctl -u sandbox-browser-install`, not `node: not found`. Test: Task 1 (launcher content) and Task 2 (launcher output with the install moved aside).
5. **Dev server on IPv6 loopback (`[::1]`) or a `*.localhost` name**, as bound by Vite and others. Expected: it is reachable directly, not routed to Squid. Test: Task 4.

---

### Task 1: Launcher and OpenCode config delivered to the guest

**Files:**
- Create: `internal/guest/files/scripts/sandbox-browser-mcp` (no extension, like `sandbox-exec`)
- Create: `internal/guest/files/opencode/opencode.json`
- Modify: `internal/guest/embed.go` (`guestPath`, new constant)
- Modify: `mise.toml` (lint only: add `internal/guest/files/scripts/sandbox-browser-mcp` next to `sandbox-exec`. `fmt-check` walks the directory already, so leave it alone)
- Test: `internal/guest/embed_test.go`

**Interfaces:**
- Produces:
  - guest path `/usr/local/bin/sandbox-browser-mcp` (0755);
  - guest path `/etc/opencode/opencode.json` (0644);
  - the constant `guest.BrowserMCPLauncher = "/usr/local/bin/sandbox-browser-mcp"` in `embed.go`. `guestPath` uses the constant rather than a second literal. The shell scripts and JSON can't import it, so each of those mentions the path once, with a comment naming `embed.go` as the source of truth.

- [ ] **Step 1: Verify the external facts this task and Task 2 depend on**

Check these before writing anything, and record what you find in the commit message body:
(a) The current `@playwright/mcp` CLI accepts `--browser chromium --headless --isolated --no-sandbox --proxy-server --proxy-bypass` (read its README or `--help`).
(b) Its entry point is the path inside `node_modules` that the launcher will exec. Use the package's `bin` field.
(c) **Which browser build `--browser chromium --headless` launches:** the full Chromium (`chromium-*/chrome-linux*/chrome`) or the headless shell (`chromium_headless_shell-*`). This decides Task 2's install flag: `install chromium` with or without `--only-shell` / `--no-shell`. Check the package source or its Dockerfile.
(d) Whether the pinned Playwright appends `<-loopback>` to the bypass list. This decides whether the bypass list above is needed in full.
(e) OpenCode reads a system config at `/etc/opencode/opencode.json` with higher precedence than the user config, and its local MCP schema is `{"mcp":{"<name>":{"type":"local","command":[...],"enabled":true}}}`.
(f) How to check that a version of a scoped package exists on the npm registry. Use the packument (`https://registry.npmjs.org/@playwright%2fmcp`, with `jq -e --arg v "$V" '.versions[$v]'`) unless a per-version URL is confirmed to work for scoped packages. Don't assume it does.

If (e) is false, stop and report back. The spec's fallback (boot-time re-assertion in the agent's OpenCode config) then moves into Task 3, and the plan needs adjusting.

- [ ] **Step 2: Write the failing tests** in `embed_test.go`

```go
func TestBrowserMCPLauncherIsDelivered(t *testing.T)
// DataFiles contains Path == BrowserMCPLauncher with Permissions "0755";
// Content contains "PLAYWRIGHT_BROWSERS_PATH=/opt/playwright-mcp/browsers",
// "/opt/playwright-mcp/node/bin/node", "--isolated", "--headless",
// "--no-sandbox", "--browser chromium",
// "--proxy-server 'http://localhost:3128'",
// "--proxy-bypass 'localhost,*.localhost,127.0.0.0/8,[::1]'" (quoted), and
// "journalctl -u sandbox-browser-install" (the not-yet-installed message);
// it does NOT contain `"$@"`.

func TestOpenCodeSystemConfigRegistersBrowser(t *testing.T)
// DataFiles contains "/etc/opencode/opencode.json" with "0644"; its Content
// unmarshals as JSON and .mcp.browser.command[0] == BrowserMCPLauncher,
// .mcp.browser.type == "local", .mcp.browser.enabled == true.

// In TestConfigFilesSelectsOnlyTheCanonicalConfigTree, add an assertion that
// neither new path appears in ConfigFiles().
```

- [ ] **Step 3: Run them and confirm they fail**

Run: `go test ./internal/guest/ -run 'BrowserMCP|OpenCode|ConfigFiles' -v`
Expected: FAIL. The files are missing and `BrowserMCPLauncher` is undefined.

- [ ] **Step 4: Implement**

- In `guestPath`, map `files/scripts/sandbox-browser-mcp` → `BrowserMCPLauncher` 0755 (same branch as `sandbox-exec`). Map the new prefix `files/opencode/` → `/etc/opencode/` 0644.
- The launcher is `#!/bin/sh`:
  - If `/opt/playwright-mcp/node/bin/node` or the entry file isn't present, print `code-vm: the browser tool is not installed yet (it installs in the background after boot); see: journalctl -u sandbox-browser-install` to stderr and exit 1.
  - Otherwise, export `PLAYWRIGHT_BROWSERS_PATH` and run `exec /opt/playwright-mcp/node/bin/node /opt/playwright-mcp/<entry from Step 1b> <fixed, quoted flags from Global Constraints>`.
  - Add a header comment explaining why the flags are fixed (the proxy is mandatory) and quoted, why `--no-sandbox` is there, and that the agent can't edit this file.

- [ ] **Step 5: Run the tests, lint and format check**

Run: `go test ./internal/guest/ -v && mise run lint && mise run fmt-check`
Expected: PASS.

- [ ] **Step 6: Commit**

`feat(guest): deliver browser MCP launcher and OpenCode registration`

---

### Task 2: Libraries at provisioning, confined background install of Node, Playwright MCP and Chromium

**Files:**
- Create: `internal/guest/files/scripts/install-browser-mcp.sh` (root side: lock, version check, drop to the fetch user, validate, swap)
- Create: `internal/guest/files/scripts/fetch-browser-mcp.sh` (runs as `sandbox-browser`: Node, npm, Playwright CLI)
- Create: `internal/guest/files/systemd/sandbox-browser-install.service`
- Modify: `internal/guest/files/scripts/provision-system.sh` (libraries and fonts added to `NEEDED`; create the system user `sandbox-browser`)
- Modify: `internal/guest/files/scripts/sandbox-boot.sh` (start the unit with `--no-block` after writing `$DONE_MARKER`)
- Modify: `internal/guest/files/scripts/init-firewall.sh` (add Playwright's browser download hosts to `DEFAULT_DOMAINS`)
- Modify: `.github/renovate.json5` (add a custom regex manager)
- Test: `test-vm-sandbox.sh` (new section `── Browser verification ──`, placed after `── Agent CLIs ──`)

**Interfaces:**
- Consumes: the launcher from Task 1.
- Produces:
  - `/opt/playwright-mcp` → `/opt/playwright-mcp-<mcp version>-node<node version>`, plus `/opt/playwright-mcp/.version` (contains `<mcp version> node<node version>`), `/opt/playwright-mcp/node/bin/node`, and the browser build from Task 1 Step 1c under `/opt/playwright-mcp/browsers/`.
  - Unit `sandbox-browser-install.service` and system user `sandbox-browser`.
  - Installer `install-browser-mcp.sh`. It exits non-zero on failure and honours the environment variable `BROWSER_MCP_VERSION` as an override of its MCP pin. The override exists for the failure test only, and the installer only ever runs as root.
  - `fetch-browser-mcp.sh STAGE MCP_VERSION NODE_VERSION [REUSE_NODE_DIR]`, run as `sandbox-browser`.

- [ ] **Step 1: Write the failing VM assertions** (new section in `test-vm-sandbox.sh`)

```bash
# Wait for the background install (first boot downloads ~150 MB). The unit
# must actually have run: Result=success is also systemd's default for a
# unit that never started, or was skipped by its condition.
for _ in $(seq 180); do
    [ "$(adm systemctl show -p ExecMainExitTimestampMonotonic --value sandbox-browser-install.service)" -gt 0 ] 2> /dev/null && break
    sleep 5
done
assert_ok "the browser install unit ran and succeeded" bash -c \
  "[ \"\$(limactl shell $INSTANCE systemctl show -p ConditionResult,Result --value sandbox-browser-install.service | tr '\n' ' ')\" = 'yes success ' ]"
# Review Focus 3: start did not wait. The readiness marker predates the
# install's completion; a blocking `systemctl start` would make them coincide,
# or deadlock (the unit is After=sandbox-boot.service).
assert_ok "start does not wait for the browser install" bash -c \
  "marker=\$(limactl shell $INSTANCE stat -c %Y /run/sandbox-boot-complete) && \
   done_at=\$(limactl shell $INSTANCE systemctl show -p ExecMainExitTimestamp --value sandbox-browser-install.service | xargs -I{} date -d {} +%s) && \
   [ \$((done_at - marker)) -ge 5 ]"
# Found by name, not by layout. Which names apply follows from Task 1 Step 1c.
BROWSER_BIN=$(adm find -L /opt/playwright-mcp/browsers -type f \( -name chrome -o -name headless_shell -o -name chrome-headless-shell \) 2> /dev/null | head -1)
assert_ok "the browser is installed" test -n "$BROWSER_BIN"
assert_ok "the browser lacks no shared library" bash -c \
  "[ -n '$BROWSER_BIN' ] && out=\$(limactl shell $INSTANCE sudo ldd '$BROWSER_BIN') && ! grep -q 'not found' <<< \"\$out\""
assert_ok "the agent can run the private Node" agent /opt/playwright-mcp/node/bin/node --version
assert_ok "the agent can execute the browser" agent test -x "$BROWSER_BIN"
assert_fails "Node is not on the agent's PATH" agent sh -c 'command -v npm || command -v node'
assert_fails "the agent cannot write the browser install" agent test -w /opt/playwright-mcp/
assert_fails "the agent cannot write the launcher" agent test -w /usr/local/bin/sandbox-browser-mcp
assert_ok "the install is root-owned throughout" bash -c \
  "[ -z \"\$(limactl shell $INSTANCE sudo find -L /opt/playwright-mcp ! -user root -print -quit)\" ]"
# Downloaded code never runs as root: the fetch user is confined to Squid.
assert_fails "the fetch user has no direct egress" \
    adm setpriv --reuid sandbox-browser --regid sandbox-browser --clear-groups curl -fsS --noproxy '*' --max-time 10 -o /dev/null https://registry.npmjs.org/
assert_ok "the installed version matches the pins" bash -c \
  "[ \"\$(limactl shell $INSTANCE sudo cat /opt/playwright-mcp/.version)\" = \"\$(sed -n 's/^PLAYWRIGHT_MCP_VERSION=//p' internal/guest/files/scripts/install-browser-mcp.sh) node\$(sed -n 's/^NODE_VERSION=//p' internal/guest/files/scripts/install-browser-mcp.sh)\" ]"
# Review Focus 3: a failing install leaves the working one in place, and a
# bad MCP pin fails before anything is downloaded.
assert_fails "an install of a nonexistent version fails" \
    adm env BROWSER_MCP_VERSION=0.0.0-does-not-exist /usr/local/lib/sandbox/install-browser-mcp.sh
assert_ok "a failed install keeps the previous install" bash -c \
  "limactl shell $INSTANCE sudo cat /opt/playwright-mcp/.version | grep -qv '^0.0.0-does-not-exist' && limactl shell $INSTANCE sudo test -x '$BROWSER_BIN'"
assert_fails "a failed install leaves no staging directory" adm sh -c 'ls -d /var/lib/sandbox-browser/stage.* /opt/playwright-mcp-*.new.* 2>/dev/null | grep -q .'
assert_ok "only the active version directory remains" bash -c \
  "[ \"\$(limactl shell $INSTANCE sh -c 'ls -d /opt/playwright-mcp-*' | wc -l)\" = 1 ]"
# Review Focus 3: concurrent runs serialize (the second waits on the lock and
# then finds the pins already installed).
assert_ok "two concurrent installer runs both succeed" \
    adm sh -c '/usr/local/lib/sandbox/install-browser-mcp.sh & /usr/local/lib/sandbox/install-browser-mcp.sh; wait $!'
# Review Focus 4: before the install exists, the launcher says why.
adm mv /opt/playwright-mcp /opt/playwright-mcp.suite-aside
assert_ok "the launcher explains a missing install" bash -c \
  "${CODE_VM_STR} -- /usr/local/bin/sandbox-browser-mcp < /dev/null 2>&1 | grep -q 'journalctl -u sandbox-browser-install'"
adm mv /opt/playwright-mcp.suite-aside /opt/playwright-mcp
```

- [ ] **Step 2: Run the suite and confirm the new assertions fail**

Run: `mise run build && CODE_VM_KEEP=1 mise run test:vm` (about 15–20 min). The kept VM lets you iterate later with `adm`.
Expected: the `── Browser verification ──` assertions FAIL. Everything else passes as before.

- [ ] **Step 3: Implement**

- **Libraries** (`provision-system.sh`, before the firewall, with the other apt packages):
  - Take the Chromium entry for the newest Ubuntu in Playwright's own dependency table (`playwright-core/lib/server/registry/nativeDeps.js` in the pinned version). Map any `t64` renames for 26.04, and add them all to `NEEDED`.
  - Don't take just the nine from the feedback. Some are loaded at runtime (NSS modules, for example) and never show up in `ldd`.
  - Fonts (builder's call, made): `fonts-liberation fonts-noto-color-emoji fonts-freefont-ttf`, with no CJK or xvfb.
  - Record the source table and version in a comment above the list.
  - **Never add `nodejs` or `npm`.**
- **Fetch user** (`provision-system.sh`): `useradd --system --home-dir /var/lib/sandbox-browser --create-home --shell /usr/sbin/nologin sandbox-browser` if missing. Re-assert on every boot that it is not in `sudo` (same stance as the agent). Its home is 0700, owned by the user.
- **Allowlist** (`init-firewall.sh`): add the browser download hosts that the pinned Playwright's registry uses (check them in `playwright-core/lib/server/registry/index.js`, for example `cdn.playwright.dev` and `playwright.download.prss.microsoft.com`) to `DEFAULT_DOMAINS`, with a comment. npm and nodejs.org are already there.
- **Unit** `sandbox-browser-install.service`:
  - `Type=oneshot`, `After=sandbox-boot.service`, `ConditionPathExists=/run/sandbox-boot-complete`.
  - `ExecStart=/usr/local/lib/sandbox/install-browser-mcp.sh`, `TimeoutStartSec=900`, journal output.
  - No `[Install]` section.
- **Start** (`sandbox-boot.sh`), after the `chmod 0444 "$DONE_MARKER"` line: `systemctl start --no-block sandbox-browser-install.service || echo "[boot] WARNING: could not start the browser install"`. Comment: `--no-block` is load-bearing. The unit is `After=sandbox-boot.service`, so a blocking start from inside that service would deadlock.
- **`install-browser-mcp.sh`** (root; `set -euo pipefail`, `umask 022`; `PATH=/usr/local/bin:/usr/bin:/bin`):
  - **Lock:** `exec 9> /run/lock/sandbox-browser-install.lock; flock 9`. Everything below runs under it.
  - Two pins, each preceded by a Renovate comment:
    - `# renovate: datasource=npm depName=@playwright/mcp`, then `PLAYWRIGHT_MCP_VERSION=<latest release at implementation time>`
    - `# renovate: datasource=node-version depName=node`, then `NODE_VERSION=<current LTS that satisfies the package's engines.node>`
  - Then `VERSION=${BROWSER_MCP_VERSION:-$PLAYWRIGHT_MCP_VERSION}` and `TARGET=/opt/playwright-mcp-$VERSION-node$NODE_VERSION`.
  - If `/opt/playwright-mcp/.version` already equals `$VERSION node$NODE_VERSION`, exit 0.
  - Remove stale staging left by a crash: `/var/lib/sandbox-browser/stage.*` and `/opt/playwright-mcp-*.new.*`.
  - **Fetch, as the confined user:** `FETCH=$(mktemp -d /var/lib/sandbox-browser/stage.XXXXXXXX)`, `chown sandbox-browser: "$FETCH"`. Then run `setpriv --reuid sandbox-browser --regid sandbox-browser --clear-groups env -i HOME=/var/lib/sandbox-browser PATH=/usr/local/bin:/usr/bin:/bin http_proxy=http://localhost:3128 https_proxy=http://localhost:3128 no_proxy=localhost,127.0.0.1 /usr/local/lib/sandbox/fetch-browser-mcp.sh "$FETCH" "$VERSION" "$NODE_VERSION" [<active node dir to reuse>]`. Pass the reuse argument only when the active `.version` ends in ` node$NODE_VERSION`. A `trap` removes `$FETCH` on any exit.
  - **Take ownership, then swap:**
    1. `STAGE=$(mktemp -d "$TARGET.new.XXXXXXXX")`, then `cp -a --no-preserve=ownership "$FETCH/out/." "$STAGE/"`. Copying (not renaming) means the fetch user holds no handle on the tree root now owns.
    2. Check the expected files exist (`node/bin/node`, the entry from Task 1 Step 1b, and one browser executable). Write `$STAGE/.version`.
    3. `chown -R root:root "$STAGE"`, `chmod 0755 "$STAGE"`, `chmod -R u+rwX,go+rX,go-w "$STAGE"`.
    4. `rm -rf "$TARGET"` (it can't be active: the `.version` check exited, and the lock excludes other runs). Then `mv -T "$STAGE" "$TARGET"`.
    5. `ln -sfn "$(basename "$TARGET")" /opt/playwright-mcp.link.tmp`, then `mv -T /opt/playwright-mcp.link.tmp /opt/playwright-mcp`.
    6. Remove every other `/opt/playwright-mcp-*` directory.
- **`fetch-browser-mcp.sh STAGE MCP_VERSION NODE_VERSION [REUSE_NODE_DIR]`** (runs as `sandbox-browser`; `set -euo pipefail`). It writes everything under `$STAGE/out`:
  - **Fail fast on a bad pin, before any download:** `curl -fsS --max-time 30 https://registry.npmjs.org/@playwright%2fmcp | jq -e --arg v "$MCP_VERSION" '.versions[$v]' > /dev/null` (or the method confirmed in Task 1 Step 1f). On failure, exit 1.
  - **Node:**
    - If `REUSE_NODE_DIR` is given, run `cp -a "$REUSE_NODE_DIR/." "$STAGE/out/node-dist/"`.
    - Otherwise, `cd "$STAGE"` and run `env MISE_DATA_DIR="$STAGE/mise" MISE_CACHE_DIR="$STAGE/mise-cache" MISE_CONFIG_DIR="$STAGE/mise-config" MISE_GLOBAL_CONFIG_FILE=/dev/null mise install "node@$NODE_VERSION"`, then `cp -a "$STAGE/mise/installs/node/$NODE_VERSION/." "$STAGE/out/node-dist/"`.
    - Either way, finish with `ln -s node-dist "$STAGE/out/node"`.
  - `export PATH="$STAGE/out/node/bin:$PATH"`, so npm's `#!/usr/bin/env node` shebang finds the private Node.
  - **Package:** `npm install --prefix "$STAGE/out" --ignore-scripts --no-audit --no-fund --fetch-timeout=60000 --fetch-retries=1 --cache "$STAGE/npm-cache" "@playwright/mcp@$MCP_VERSION"`.
  - **Browser:** `PLAYWRIGHT_BROWSERS_PATH="$STAGE/out/browsers" node "$STAGE/out/node_modules/playwright/cli.js" install <flag from Task 1 Step 1c> chromium`. Verify the CLI path (it may be `playwright-core/cli.js`).
- **Renovate.** In `renovate.json5`, add a `customManagers` regex entry matching `internal/guest/files/scripts/install-browser-mcp\.sh`, with `matchStrings` capturing `datasource`, `depName` and `currentValue` from the comment and the following line.

- [ ] **Step 4: Iterate on the kept VM, then run the full suite**

Run: `mise run build && code-vm --config <kept config> stop && code-vm --config <kept config> start`, check the section's commands by hand, then run `mise run test:vm`.
Expected: all assertions PASS. `mise run lint` and `mise run fmt-check` are clean.

- [ ] **Step 5: Commit**

`feat(guest): install pinned Playwright MCP and Chromium in the background, fetched unprivileged`

---

### Task 3: Register the browser for Claude Code in `~/.claude.json`, as the agent

**Files:**
- Create: `internal/guest/files/scripts/register-browser-mcp.sh` (runs as the agent)
- Modify: `internal/guest/files/scripts/lock-settings.sh` (invoke it, after the postcondition)
- Test: `test-vm-sandbox.sh` (extend `── Browser verification ──`)

**Interfaces:**
- Consumes: the `BrowserMCPLauncher` path (Task 1), and `AGENT_UID`/`AGENT_GID`/`AGENT_USER` from `/etc/sandbox/provision.env` (already sourced by `lock-settings.sh`).
- Produces: in `~/.claude.json`, `.mcpServers.browser == {"type":"stdio","command":"/usr/local/bin/sandbox-browser-mcp","args":[],"env":{}}`. The file stays agent-owned with mode 0600.

- [ ] **Step 1: Write the failing VM assertions**

```bash
browser_cmd() { "${CODE_VM_ARGS[@]}" -- jq -r .mcpServers.browser.command "/home/$AGENT_USER/.claude.json"; }
assert_ok "Claude Code has the browser MCP server registered" \
    bash -c "[ \"\$($CODE_VM_STR -- jq -r .mcpServers.browser.command /home/$AGENT_USER/.claude.json)\" = /usr/local/bin/sandbox-browser-mcp ]"
assert_ok ".claude.json stays agent-owned 0600" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo stat -c '%u %a' /home/$AGENT_USER/.claude.json)\" = '$(id -u) 600' ]"
# Review Focus 1: an already-correct file is not rewritten (same inode, same mtime).
BEFORE=$(adm stat -c '%i %Y' "/home/$AGENT_USER/.claude.json")
sleep 1
assert_ok "config apply with the entry in place" "${CODE_VM_ARGS[@]}" config apply
assert_ok "an already-correct .claude.json is not rewritten" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo stat -c '%i %Y' /home/$AGENT_USER/.claude.json)\" = '$BEFORE' ]"
# Removal by the agent is undone by config apply; other keys survive.
agent sh -c 'jq "del(.mcpServers.browser) | .suiteMarker = 42 | .mcpServers.mine = {\"type\":\"stdio\",\"command\":\"true\"}" ~/.claude.json > ~/.cj && mv ~/.cj ~/.claude.json'
assert_ok "config apply restores a removed browser registration" "${CODE_VM_ARGS[@]}" config apply
assert_ok "the registration is back" bash -c "[ \"\$($CODE_VM_STR -- jq -r .mcpServers.browser.command /home/$AGENT_USER/.claude.json)\" = /usr/local/bin/sandbox-browser-mcp ]"
assert_ok "other keys and the user's own MCP servers survive" \
    bash -c "[ \"\$($CODE_VM_STR -- jq -r '.suiteMarker, .mcpServers.mine.command' /home/$AGENT_USER/.claude.json | tr '\n' ' ')\" = '42 true ' ]"
# Review Focus 1: a large file is merged, not truncated. The padding is built
# inside jq: a 20 MB command-line argument exceeds Linux's per-argument limit.
agent sh -c 'jq ".suitePad = (\"x\" * 20000000) | del(.mcpServers.browser)" ~/.claude.json > ~/.cj && mv ~/.cj ~/.claude.json'
assert_ok "the 20 MB padding is in place before the apply" bash -c "[ \"\$($CODE_VM_STR -- jq -r '.suitePad | length' /home/$AGENT_USER/.claude.json)\" = 20000000 ]"
assert_ok "config apply handles a 20 MB .claude.json" "${CODE_VM_ARGS[@]}" config apply
assert_ok "large file keeps its content and gains the entry" bash -c \
  "[ \"\$($CODE_VM_STR -- jq -r '(.suitePad | length), .mcpServers.browser.command' /home/$AGENT_USER/.claude.json | tr '\n' ' ')\" = '20000000 /usr/local/bin/sandbox-browser-mcp ' ]"
agent sh -c 'cp ~/.claude.json ~/.cj.bak'
# Review Focus 1: inputs that are not exactly one JSON object are left alone,
# and apply still succeeds. An empty file is the dangerous one: jq succeeds
# on it and prints nothing.
for bad in 'not json{' '' '[]' '{"a":1} {"b":2}'; do
    agent sh -c "printf '%s' '$bad' > ~/.claude.json"
    assert_ok "config apply succeeds with .claude.json = '$bad'" "${CODE_VM_ARGS[@]}" config apply
    assert_ok ".claude.json = '$bad' is left untouched" \
        bash -c "[ \"\$($CODE_VM_STR -- cat /home/$AGENT_USER/.claude.json)\" = '$bad' ]"
done
# A FIFO must not hang the boot or the apply.
agent sh -c 'rm -f ~/.claude.json && mkfifo ~/.claude.json'
assert_ok "config apply completes with a FIFO at .claude.json" with_deadline 120 "${CODE_VM_ARGS[@]}" config apply
agent sh -c 'rm -f ~/.claude.json && mv ~/.cj.bak ~/.claude.json && jq "del(.suitePad, .suiteMarker, .mcpServers.mine)" ~/.claude.json > ~/.cj && mv ~/.cj ~/.claude.json'
# A missing file is created with just the registration.
agent sh -c 'mv ~/.claude.json ~/.cj.bak'
assert_ok "config apply creates a missing .claude.json with the registration" bash -c \
  "${CODE_VM_STR} config apply >/dev/null && [ \"\$($CODE_VM_STR -- jq -r .mcpServers.browser.command /home/$AGENT_USER/.claude.json)\" = /usr/local/bin/sandbox-browser-mcp ]"
agent sh -c 'mv ~/.cj.bak ~/.claude.json'
```

(The `browser_cmd` helper is optional sugar. Drop it if it stays unused.)

- [ ] **Step 2: Run them and confirm they fail** (on the kept VM, run the section's commands, or run the full suite)

Expected: FAIL. There is no `mcpServers.browser` yet.

- [ ] **Step 3: Implement**

**`lock-settings.sh`:** after the postcondition block and before the final success `echo`, run the helper as the agent. Use the same isolation as `run_as_agent` in `update-agent-clis.sh`: `setpriv --reuid "$AGENT_UID" --regid "$AGENT_GID" --init-groups env -i HOME="/home/$AGENT_USER" PATH=/usr/local/bin:/usr/bin:/bin`. Use `bash`, not `-l`. Wrap it in `timeout 60` and run `/usr/local/lib/sandbox/register-browser-mcp.sh || echo "[lock-settings] WARNING: could not register the browser MCP server in ~/.claude.json"`. Root does nothing else with the file. Comment:
- why it runs as the agent: the file is the agent's, so running as the agent removes every symlink, hard link and race concern;
- why the registration isn't locked: the spec's anti-goal on `managed-mcp.json`;
- the accepted lost-update limit.

**`register-browser-mcp.sh`** (`#!/bin/bash`, `set -euo pipefail`, `umask 077`). The entry JSON is a constant in this file. Path: `F="$HOME/.claude.json"`. Steps:
1. If `F` is missing, write `{"mcpServers":{"browser":ENTRY}}` to a temp file in `$HOME` (`mktemp "$HOME/.claude.json.XXXXXX"`), then `mv -T` it over `F`. Exit.
2. If `F` is not a regular file (`[ -f "$F" ] && [ ! -L "$F" ]` fails), warn and exit 0. This covers the FIFO case: the read below never happens.
3. If it is bigger than 64 MiB (`stat -c %s`), warn and exit 0.
4. Validate once and decide in a single jq pass over a snapshot: `cp -- "$F" "$TMP.in"`, then `jq -s --argjson e "$ENTRY" 'if length == 1 and (.[0] | type == "object") then (if .[0].mcpServers.browser == $e then "same" else "merge" end) else "invalid" end' "$TMP.in"`.
   - `invalid` or a jq failure: warn and exit 0.
   - `same`: exit 0 **without writing** (Review Focus 1).
   - `merge`: `jq --argjson e "$ENTRY" '.mcpServers = ((.mcpServers | if type == "object" then . else {} end) + {browser: $e})' "$TMP.in" > "$TMP"`. Check `[ -s "$TMP" ]`, then `mv -T "$TMP" "$F"`. The temp file was created 0600 by `umask 077`.
5. A `trap` removes `$TMP` and `$TMP.in` on exit.

- [ ] **Step 4: Run the full suite**

Run: `mise run build && mise run test:vm`
Expected: all PASS, including the existing `── Settings lock ──` assertions. `mise run lint` and `mise run fmt-check` are clean.

- [ ] **Step 5: Commit**

`feat(guest): register the browser MCP server for Claude Code on every boot`

---

### Task 4: End-to-end smoke test, OpenCode check, README

**Files:**
- Create: `testdata/browser-mcp-smoke.py` (runs in the guest as the agent, stdlib only, `python3 -I`)
- Create: `testdata/browser-page/index.html` (title `code-vm browser smoke`, one `<button>Press me</button>`)
- Modify: `test-vm-sandbox.sh` (extend `── Browser verification ──`)
- Modify: `README.md` (new section "Verifying UI in a browser")

**Interfaces:**
- Consumes: the launcher (Task 1) and the install (Task 2).
- Produces: `browser-mcp-smoke.py URL [--expect-text TEXT] [--expect-error]`. It speaks newline-delimited JSON-RPC over the launcher's stdio. It exits 0 when every expectation holds and prints the reason for failure otherwise.

- [ ] **Step 1: Write the smoke script and the failing VM assertions**

What the smoke script does, in order:
1. `initialize` (protocolVersion `2025-06-18`), then `notifications/initialized`.
2. `tools/list` must include `browser_navigate`, `browser_take_screenshot` and `browser_snapshot`.
3. `browser_navigate {url}`. With `--expect-error`, the result must report an error (`isError` or error text) and the script exits 0. Otherwise:
4. The `browser_snapshot` text must contain `--expect-text`.
5. `browser_take_screenshot` must return a content item with `type == "image"` and non-empty `data`.

Each call has a 60 s timeout. The script terminates the launcher on exit.

```bash
agent sh -c 'cd testdata/browser-page && exec python3 -m http.server 8765 --bind :: >/dev/null 2>&1' &
HTTP_PID=$!
# Poll rather than sleep: session setup plus Python startup can take a while
# on a loaded host.
for _ in $(seq 30); do
    agent curl -fsS -o /dev/null --max-time 2 --noproxy '*' http://localhost:8765/ 2> /dev/null && break
    sleep 1
done
assert_ok "the agent's browser renders a localhost page and screenshots it" \
    agent python3 -I testdata/browser-mcp-smoke.py http://localhost:8765/ --expect-text "Press me"
assert_ok "the browser reaches a dev server on IPv6 loopback" \
    agent python3 -I testdata/browser-mcp-smoke.py "http://[::1]:8765/" --expect-text "Press me"
assert_ok "the browser reaches a *.localhost name directly" \
    agent python3 -I testdata/browser-mcp-smoke.py http://app.localhost:8765/ --expect-text "Press me"
assert_ok "the browser cannot reach a host off the allowlist" \
    agent python3 -I testdata/browser-mcp-smoke.py https://example.net/ --expect-error
assert_ok "the blocked browser request shows up in the proxy log" \
    bash -c "${CODE_VM_STR} proxy-log denied | grep -q example.net"
kill "$HTTP_PID" 2>/dev/null; agent pkill -f 'http.server 8765' || true
assert_ok "OpenCode sees the browser MCP server" \
    bash -c "${CODE_VM_STR} -- opencode mcp list 2>&1 | grep -q browser"
```

Check that `example.net` is in no allowlist the suite sets up at this point, and pick another domain if it is. Confirm that `opencode mcp list` exists in the installed OpenCode. If it doesn't, assert on the effective config with the OpenCode command that prints it, and note which command you used.

- [ ] **Step 2: Run them and confirm they fail** (temporarily point the launcher at a bogus flag, or run before Task 2's install on a fresh VM, to prove the assertions can fail)

Expected: FAIL. Then revert the sabotage.

- [ ] **Step 3: Write the README section** (short)

Cover:
- Agents in every sandbox have a `browser` MCP tool (headless Chromium via Playwright MCP).
- On a VM's first boot it installs in the background, a minute or two after `code-vm start` returns. Until then, the tool says so and points at `journalctl -u sandbox-browser-install`.
- The download runs as an unprivileged user through the proxy.
- Localhost dev servers (including `*.localhost` and `[::1]`) are reachable directly. External pages follow the allowlist (`code-vm allow`).
- The versions are pinned in `install-browser-mcp.sh`, Renovate bumps them, and a bump installs in the background on a VM's next restart.
- The registration lives in `~/.claude.json` and is restored on each boot and `config apply`, so users' own MCP servers keep working. When the entry is already present, the file isn't touched.
- Running Claude sessions should be restarted after a `config apply` that restored the entry.

- [ ] **Step 4: Run the full suite**

Run: `mise run build && mise run test:vm && mise run test:unit && mise run lint && mise run fmt-check`
Expected: all PASS.

- [ ] **Step 5: Commit**

`test(vm): smoke-test the browser MCP end to end` (README in the same commit, or a separate `docs:` commit).

---

## Not in this plan (spec items deliberately dropped or deferred)

- A `code-vm doctor` browser check. This was the builder's call: YAGNI, since the VM suite, the install unit's journal and the launcher's own message cover it.
- A permissions allow rule for `mcp__browser__*`. It isn't needed under `bypassPermissions`. If the Task 4 smoke run through Claude Code shows a prompt, add it then.
