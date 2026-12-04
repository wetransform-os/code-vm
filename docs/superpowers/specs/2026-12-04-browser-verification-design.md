# Browser Verification — Design

**Date:** 2026-12-04
**Status:** Approved pending review

## Context

Agents in a code-vm sandbox cannot look at the web pages they build. Feedback
from a project session: a headless Chromium was present (a project had cached
`~/.cache/ms-playwright/chromium_headless_shell-1248`), but it would not start
because the guest lacks its system libraries (`ldd` reported nine missing:
`libatk1.0-0t64 libatk-bridge2.0-0t64 libatspi2.0-0t64 libxcomposite1
libxdamage1 libxfixes3 libxrandr2 libgbm1 libasound2t64`). The agent cannot
install them, because it has no sudo. Driving the browser to click, hover or
switch themes also needs a Playwright driver, and the locked guest
`settings.json` denies `npx *`, `npm install *`, `npm exec *` and
`pip install *`. Profiles cannot change that file.

## Intent

Every code-vm sandbox lets its agent verify UI work in a real browser: open a
page (typically the project's own dev server on localhost), interact with it,
and look at the result. This is a base capability of code-vm, not something a
team profile has to add.

## Goals

- Claude Code and OpenCode in the guest both have a browser tool available
  with no setup: navigate, click, hover, type, resize, take screenshots, and
  read an accessibility snapshot of the page.
- Pages render the way they would on a desktop, which needs the fonts in place.
- The browser obeys the egress firewall in the same way as everything else
  the agent runs. Localhost (the agent's dev servers, forwarded ports) is
  reachable directly. External hosts go through Squid and its allowlist.
- The agent cannot alter the installed browser tooling (install, browsers,
  launcher). The agent can edit or remove the registration during a session,
  but every boot restores it. That is acceptable because the egress firewall,
  not the registration, is what confines the browser.
- MCP servers that users, projects and plugins bring keep working.
- Versions are pinned and move only with a code-vm release.

## Non-goals

- Loosening the permission deny list (`npx`, `npm install`, `pip install`
  stay denied).
- Headed or interactive browsing, a VNC session, or a way for the human to
  watch the browser.
- Browsers other than Chromium.
- End-to-end test frameworks for projects. Projects that ship their own
  Playwright tests keep managing their own versions.
- Settings fragments for profiles (still deferred, see the 2026-08-19 profiles
  design).

## Anti-goals

- Any path by which the agent gains new write access to root-owned tooling or
  locked config.
- Running downloaded code (Node, npm, Playwright, the MCP package) as root.
  Root egress is unfiltered, so this would also be an unlogged channel.
- Taking over Claude Code's MCP registry (`/etc/claude-code/managed-mcp.json`).
  Once that file exists it is exclusive: servers in `~/.claude.json`, in
  project `.mcp.json` files and from plugins stop working, and
  `--mcp-config` is blocked. Simon rejected that trade-off on 2026-12-04.
- A browser that bypasses the proxy and so turns into an unlogged egress
  channel.
- Boots that fail or hang when the npm registry or the Playwright CDN is
  unreachable.

## Approaches considered

- **A. Preinstalled Playwright MCP server (chosen).** A pinned
  `@playwright/mcp` with its matching Chromium is installed root-owned and
  registered for both agents. The agent gets browser tools directly, without
  writing scripts, and the permission policy is unchanged. The costs are
  Node in the base image and per-agent MCP registration that must be locked.
- **B. Preinstalled Playwright library on the system PATH.** The agent writes
  and runs throwaway scripts through the already-allowed `python`/`node`.
  This is more flexible, but every check becomes a scripting task, and it
  conflicts with mise's per-project interpreters.
- **C. Libraries only, plus allowing `npx playwright` or a scratch venv.**
  This is the smallest code change, but it opens the deny list, and the
  driver version drifts away from whatever browser happens to be cached,
  which is the fragility behind the original feedback.

Simon picked A, because the intent is for agents to verify UI work routinely,
and a tool call fits that better than a scripting job.

## Design

### Packages (`provision-system.sh`)

Extend the base package list with the Chromium runtime libraries and fonts.
The nine libraries above are the minimum. The builder should cross-check them
against what `playwright install-deps chromium` installs on Ubuntu 26.04 and
add the fonts it lists (at least `fonts-liberation` and
`fonts-noto-color-emoji`). As with the existing base packages, these install
as root before the firewall comes up, missing packages only.

*Builder's call:* whether the font list follows Playwright's exactly or is
trimmed.

### Node runtime

A private, pinned Node LTS lives inside the install prefix
(`/opt/playwright-mcp/node`). It is installed with the guest's `mise`, isolated
from any mise config, and comes with its own bundled npm.

*Revised 2026-12-05 after plan review (Claude's call):* the earlier proposal
was Ubuntu's `nodejs` + `npm`. That pulls in hundreds of `node-*` packages on
every fresh VM, and it leaves a system `node`/`npm` on the agent's PATH. With a
private Node, nothing is added to the agent's PATH and the Node version is
pinned along with the MCP server.

### Install (root-owned, pinned)

- Prefix: `/opt/playwright-mcp`, a symlink to the active versioned directory
  (named after the MCP version, the Node version and a lockfile hash prefix).
  It is built with `npm ci` from a shipped `package.json` and
  `package-lock.json`, so transitive dependencies are pinned too. The
  previous version is kept until the next upgrade, so running sessions keep
  working. The launcher resolves the symlink once at start. Root-owned, not
  writable by the agent.
- Browsers: `PLAYWRIGHT_BROWSERS_PATH=<resolved prefix>/browsers`, populated
  with the full Chromium build that the pinned Playwright MCP launches
  (`--browser chromium` uses the full build, not the headless shell).
  The agent's own `~/.cache/ms-playwright` stays untouched and unused by this
  tool.
- A launcher `/usr/local/bin/sandbox-browser-mcp` (root-owned) execs the
  server with fixed arguments: headless, Chromium,
  `--proxy-server=http://localhost:3128`, a proxy bypass for
  `localhost,*.localhost,127.0.0.0/8,[::1]`, an isolated (non-persistent)
  profile, and `--no-sandbox`. Ubuntu 26.04's AppArmor blocks Chromium's own
  sandbox for unprivileged users, and the VM is the sandbox. Both agents
  are registered against this launcher, so a version bump changes only the
  install, not the registrations.
- Version pins: the MCP package through the shipped `package.json` and
  lockfile (Renovate's npm manager), and Node through a pinned line in the
  installer (Renovate regex manager).
- When: the system libraries and fonts install during provisioning with the
  other apt packages. Node, the MCP package and the browser install
  **in the background after boot**. A oneshot unit,
  `sandbox-browser-install.service`, is started by `sandbox-boot.sh` once the
  boot-complete marker exists. It has a time limit and takes a lock so that
  runs never overlap. **No downloaded code runs as root:** Node, npm,
  Playwright's CLI and the package are fetched by a dedicated system user,
  `sandbox-browser`. The firewall confines that user to Squid like any
  non-root uid. Root only validates the result, copies it into a root-owned
  directory, and swaps it in. The install is idempotent:
  a version marker under the prefix skips it when the pins are already
  present. A failed install logs a warning and keeps the previous install.
- *Decided 2026-12-05 (Simon):* background over blocking. A blocking install
  under a time limit would use up `limactl start`'s 10-minute wait on a slow
  network after a version bump. The cost is that on a VM's very first boot,
  the browser tool appears a minute or two after `code-vm start` returns.
  Playwright's browser download hosts join the base allowlist (npm and
  nodejs.org already are, see `init-firewall.sh`).
- Swaps are atomic. Each version lives in its own directory, and
  `/opt/playwright-mcp` is a symlink to the active one, replaced by rename.

### Registration

- **Claude Code:** at every boot, before the agent can start, re-assert a
  user-scope MCP server entry in the agent's `~/.claude.json` that points at
  `/usr/local/bin/sandbox-browser-mcp`. `lock-settings.sh` invokes a
  root-owned helper that runs **as the agent** (clean environment, system
  PATH, time limit). It is the agent's own file, so running as the agent
  rules out symlink, hard-link and race attacks on root by construction. The
  file stays agent-owned and writable because Claude Code rewrites it
  constantly. The helper:
  - leaves the file untouched when the entry is already correct;
  - otherwise merges only this one entry and leaves every other key untouched;
  - creates the file with just the entry if it is missing;
  - leaves anything that isn't exactly one JSON object (or isn't a regular
    file, or is over 64 MiB) alone, with a warning.

  `code-vm config apply` re-asserts it too. Known limit, accepted: Claude Code does not expose a lock
  on this file, so a `config apply` while a Claude session runs can lose a
  write that session made between the snapshot and the rename, or that
  session can later drop the entry again from its in-memory copy. The next
  boot or `config apply` restores the entry. The README already advises
  restarting sessions after an apply. Not chosen: `managed-mcp.json` (exclusive, see
  Anti-goals), and `managedMcpServers` in managed settings (remote `https://`
  servers only, so it can't launch a local stdio server).
- **OpenCode:** register in the system config `/etc/opencode/opencode.json`,
  root-owned. According to the builder check, it has the highest precedence,
  project configs can't override it, and the user's own config stays usable.
  Confirm this against the installed OpenCode version. If it doesn't hold,
  fall back to the same boot-time re-assertion as for Claude Code, in the
  agent's OpenCode config.

### Permissions

No changes to the deny list. If Claude Code prompts for the new MCP tools
under `bypassPermissions`, add `mcp__<server>__*` to the allow list of the
canonical `settings.json`.

### Verification

- Integration suite (`mise run test:vm`): the libraries resolve (`ldd` on the
  installed headless shell shows nothing missing), the launcher starts and
  answers an MCP `tools/list`, and a screenshot of a page served on localhost
  inside the guest succeeds. An external page that is not allowlisted fails
  and shows up in `code-vm proxy-log denied`.
- `code-vm doctor`: optionally report whether browser tooling is installed and
  at which version (builder's call).

### Docs

README: a short section saying agents can verify UI in a headless browser,
that external pages are subject to the allowlist, and how to bump the pinned
version.

## Left to the builder

The exact font list, the Renovate wiring for the pins, the doctor check, and
the MCP server name. (Install placement is decided above.)
