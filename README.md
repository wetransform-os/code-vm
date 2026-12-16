# code-vm

Run Claude Code in a hardened VM with real Docker.

`code-vm` is the VM-based sibling of the container sandbox. The container
version emulates a container runtime with rootless Podman, which breaks
Docker/Podman compatibility, bridge DNS, and anything needing privileges.
A VM has its own kernel, so it runs a real Docker daemon instead.

## What you get

- **Real Docker.** Rootless `dockerd`, the real Docker CLI and API. `docker
  compose` service discovery, buildx, and testcontainers behave as they do on
  a developer machine.
- **Egress allowlist.** Squid domain allowlist plus iptables default-deny,
  enforced inside the guest where the agent has no sudo.
- **Non-root agent.** The agent runs as `devuser`, whose UID and GID mirror
  yours so workspace files stay host-owned. `limaadmin` holds sudo and is used
  only by `code-vm` for privileged setup.
- **Locked permissions.** `~/.claude/settings.json` is root-owned and
  read-only in the guest; `settings.local.json` is pre-claimed. The file is
  embedded in the `code-vm` binary: to change it, edit
  `internal/guest/files/config/.claude/settings.json`, rebuild, and run
  `code-vm config apply` (or restart the VM). The live path refuses a VM
  whose boot scripts predate the binary; restart once to update them.
- **No host credentials.** Only the directories you configure are shared. Host
  `$HOME`, `~/.ssh` and `~/.aws` are not visible in the guest.

## Prerequisites

- [Lima](https://lima-vm.io) 2.2.0 or newer
- [mise](https://mise.jdx.dev) for the build toolchain
- Virtualization:
  * Linux: x86_64 with KVM (`/dev/kvm` readable and writable by your user) and `virtiofsd`
  * macOS: HVF on macOS 13.5 or newer
  * Windows: Unsupported


Run `code-vm doctor` to check the prerequisites.


## Install from a release

[Releases](https://github.com/wetransform-os/code-vm/releases) ship binaries
for Linux x86_64 and macOS on Apple Silicon. Other platforms build from source
(see Quick start).

With mise (the repository is public, so no token is needed):

```bash
mise use -g github:wetransform-os/code-vm
```

Or by hand: download the archive for your platform and `checksums.txt` from the
release, then

```bash
sha256sum --ignore-missing -c checksums.txt        # macOS: shasum -a 256 --ignore-missing -c checksums.txt
tar -xzf code-vm_<version>_<os>_<arch>.tar.gz code-vm   # e.g. code-vm_1.0.0_linux_amd64.tar.gz
sudo install -m 0755 code-vm /usr/local/bin/code-vm
code-vm --version
```

The macOS binaries are not signed. If you downloaded the archive with a
browser, Gatekeeper quarantines the binary and refuses to run it: clear the flag
with `xattr -d com.apple.quarantine code-vm`, or allow it under System Settings →
Privacy & Security. Downloads with curl or mise are not affected.


## Quick start

```bash
mise run build       # or install from a release, see above
sudo install -m 0755 dist/code-vm /usr/local/bin/code-vm

# Configure which directories are shared
mkdir -p ~/.config/code-vm
cat > ~/.config/code-vm/config.yaml <<'YAML'
projectsRoot: ~/projects
cpus: 4
memory: 12GiB
disk: 100GiB
YAML

code-vm doctor
code-vm start        # first boot provisions the VM; expect several minutes

cd ~/projects/my-repo
code-vm -- claude login          # once; persists on the guest disk
code-vm -- claude -p "fix the failing test" --max-turns 20
code-vm                          # interactive shell
```

## Commands

| Command | Purpose |
|---|---|
| `code-vm` | Interactive shell in the guest, at the current directory |
| `code-vm -- <cmd>` | Run a command as the agent, at the current directory |
| `code-vm start` / `stop` | Bring the VM up (idempotent) or shut it down |
| `code-vm status` | Instance state, shared paths, firewall verification |
| `code-vm mount <dir>` | Share another host directory (restarts the VM) |
| `code-vm recreate` | Delete and rebuild the guest from scratch |
| `code-vm proxy-log [all\|denied\|allowed\|follow]` | Read the Squid access log |
| `code-vm allow [domain...]` | Add domains to the allowlist and apply them live |
| `code-vm forward <port>...` | Reach guest ports on the host's localhost until Ctrl-C |
| `code-vm forward --reverse <port>...` | Reach host ports on the guest's 127.0.0.1 until Ctrl-C |
| `code-vm ssh-target` | Print the SSH target (host, port, user, key) for Orca or an ssh_config alias |
| `code-vm config apply` | Push this binary's locked Claude settings into the running VM |
| `code-vm admin [-- cmd]` | Shell into the guest as `limaadmin` (sudo available) |
| `code-vm secrets` | List secrets/vars the active profiles declare, mapped or not |
| `code-vm doctor` | Check host prerequisites |

Guest passthrough needs the `--`. Anything else is an unknown command,
refused on the host before the VM is touched: `code-vm claude -p ...` is a
typo, `code-vm -- claude -p ...` is the command you meant. That also means
invoking a subcommand your installed binary is too old to have fails with
`unknown command`, instead of being forwarded to the guest to fail there.

## Configuration

`~/.config/code-vm/config.yaml`:

```yaml
instance: code-sandbox        # the Lima instance this config drives
projectsRoot: ~/projects      # the one directory always shared
extraMounts:                  # added by `code-vm mount`
  - ~/work/other-repo
vmType:                       # hypervisor; empty picks the host's — see below
cpus: 4
memory: 12GiB
disk: 100GiB
swap: 4GiB                    # guest swapfile; 0B disables it — see below
sshPort: 0                    # fixed host port for the guest's sshd; 0 lets Lima pick — see "Using the sandbox from Orca"
extraDomains:                 # added to the Squid allowlist
  - registry.mycompany.com
containerProxy: false         # see below
```

Nothing is read from the project directory. `code-vm` deliberately trusts no
file inside a workspace: the workspace is mounted writable and is exactly what
the agent edits, so anything there is agent-authored input. The host config is
the whole knob surface.

### `swap`

The guest image ships without swap and mounts `/tmp` as a tmpfs sized at half
of RAM. Under a memory burst (Gradle daemons plus Testcontainers, with agent
scratch piling up in `/tmp`) the guest went straight to the OOM killer, which
kills `dockerd` first and leaves the VM unresponsive. `code-vm` therefore
provisions a swapfile of this size on the guest disk and moves `/tmp` onto the
root filesystem, so a burst degrades into slowness instead. The size must be
at least `1MiB` and smaller than `disk`; `0B` disables the swapfile. `/tmp` is
always disk-backed.

### `vmType`

The Lima hypervisor driver. Leave it unset — the default — and `code-vm` picks
the accelerated one for the host:

| Host | `vmType` | Accelerated by | virtiofs from |
|---|---|---|---|
| Linux | `qemu` | KVM | the `virtiofsd` package |
| macOS 13.5+ | `vz` | Hypervisor.framework (HVF) | Virtualization.framework |

### Large workspaces and the host's file descriptors

virtiofsd on the host holds one file descriptor for every inode the guest has
cached from a shared directory, and the guest keeps inodes cached for as long
as it has memory to spare. A few weeks of tree walks over `node_modules` in a
handful of worktrees exhausted the host's limit (1,048,576 fds), after which
every open on the share failed with "No such file or directory" for files that
plainly exist, until the VM was restarted. `code-vm` therefore raises the
guest's `vm.vfs_cache_pressure` so reclaim takes inodes ahead of page cache,
and runs `sandbox-inode-cache.timer` every five minutes, which drops the
dentry and inode caches when more than 250,000 inodes are cached. Only the
cache goes; open files, dirty data and page cache stay. A VM provisioned
before this existed picks the timer up on its next boot (`code-vm stop`, then
`code-vm start`, after upgrading); to free a wedged share without rebooting:

```bash
limactl shell code-sandbox -- sudo sh -c 'sync; echo 2 > /proc/sys/vm/drop_caches'
```

### No workspace credentials

Nothing agent- or workspace-authored is ever a credential source. The
previous `.sandbox-secrets.yaml` mechanism was removed rather than fixed: it
resolved each secret by running its `source:` command **on the host** — from
a file inside the workspace, which the agent can write. That is host command
execution reachable from inside the sandbox, which defeats the boundary the
whole design exists to draw. Its stated protection did not hold either:
rendered files were group-readable by the agent, and the generated deny
rules only matched commands where the path appeared as a separate argument,
which `python -c` (an allowed command) sidesteps. That class of mechanism
stays removed, and the integration suite pins it.

Credentials enter the sandbox in one of two ways:

- Written directly into the guest home, once — it persists across restarts,
  because the guest disk is the sandbox's durable state:

  ```bash
  code-vm                                     # shell into the guest
  $ install -d -m 0700 ~/.gradle
  $ cat > ~/.gradle/gradle.properties          # paste, or pipe it in
  ```

  Assume the agent can read anything you put there, and use credentials
  created for the sandbox rather than your personal ones, so revoking them
  is cheap.

- Through a profile's `templates/` tree (see [Credentials](#credentials) under
  Profiles) — the host-trusted mechanism for sharing a credentialed config's
  shape while keeping the credential itself in the user's own
  `secrets.yaml`.

### Extending the allowlist

```bash
code-vm allow                        # offer everything Squid recently denied
code-vm allow registry.example.com   # add specific domains
code-vm allow --yes ghcr.example     # no confirmation prompt
```

`code-vm allow` writes accepted domains to `extraDomains` in the host config and
pushes them to Squid immediately — no VM restart, `squid -k reconfigure` takes a
few milliseconds and does not drop connections. With no arguments it reads the
denied entries from the proxy log, which is the quickest way to find what a
build actually needs.

The host config is the **only** source for the allowlist, deliberately. It lives
outside every mount, so the agent cannot reach it; `code-vm` refuses to start if
a mount would expose it. There is no per-project domain file: the agent can
write anything inside the workspace, so a domain file there would let it widen
its own egress — the exfiltration channel the firewall exists to prevent.
Domains a project needs belong in its README, or in each developer's config.

Removing a domain from the config revokes it on the next invocation; the guest
fragment is rewritten to match, rather than keeping stale entries alive for the
VM's lifetime.

### Reaching guest servers from the host

Nothing in the guest is reachable from the host by default: Lima's automatic
port forwarding is switched off, so a dev server, or the Squid and Docker
ports, never appear on the host on their own. To open a server in your own
browser, forward its port explicitly:

```bash
code-vm forward 8080             # guest :8080 -> http://localhost:8080
code-vm forward 3000:5173 8080   # host :3000 -> guest :5173, plus :8080
```

The forward runs in the foreground over its own SSH connection to the VM and
closes on Ctrl-C; nothing is persisted. The host side always binds `127.0.0.1`, so the
port is never exposed to the network the host is on. The guest side connects
to the guest's loopback, which reaches servers bound to `127.0.0.1` or
`0.0.0.0` as well as Docker-published ports (`docker run -p 8080:80`). The VM
must already be running; `forward` does not boot it.

What you open is served by the agent: treat a forwarded page like any other
agent-authored content, and stop the forward when you are done.

### Reaching host services from the guest

The guest firewall rejects agent connections to the host gateway, the VM's
route to the host's own services, in every firewall mode. (It does not cover
a host service listening on the host's LAN or public address, which the agent
can reach like any other machine in `open` mode, or through Squid in `audit`
mode.) When the agent needs a service on the host, such as a
local API or a `kubectl port-forward`/`ssh -L` to a remote one it should test
against, open that port explicitly, for as long as you need it:

```bash
code-vm forward --reverse 8080        # host :8080 -> guest 127.0.0.1:8080
code-vm forward --reverse 3000:5173   # host :3000 -> guest 127.0.0.1:5173
```

The spec order is `HOST_PORT:GUEST_PORT` in both directions. Like `forward`,
the tunnel runs in the foreground over its own SSH connection and closes on
Ctrl-C; nothing is persisted and the firewall is not changed. The host end is
always `127.0.0.1`: other host addresses, and other machines the host can
reach, cannot be targeted. The tunnel reaches only the port you name, so
forward only services you would let the agent use directly, and never a proxy:
that would hand the agent a way around the egress allowlist. The guest end
binds the guest's `127.0.0.1`, where every process in the VM, the agent
included, can use it while the command runs.

Things to know:

- If nothing listens on the host port, the tunnel still starts. Connections
  in the guest open and then close at once (curl reports "Empty reply from
  server"), and ssh prints `connect_to 127.0.0.1 port N: failed` in the
  terminal running the forward.
- A guest port that is already in use makes the command fail immediately.
- The guest end is IPv4 only, so call it as `127.0.0.1`, not `localhost`. A
  client that tries `::1` first for `localhost` misses the tunnel, and if a
  guest service listens on `[::1]` at the same port (a dev server bound to
  `localhost` often does), it reaches that service instead, without any
  error. The command does not detect that case.
- An HTTPS API forwarded this way is called as `127.0.0.1`, so its
  certificate will not match. Keep the real name, pin it to the tunnel and
  keep it off the proxy: the guest sends every name except `localhost` and
  `127.0.0.1` through Squid, which would block it or reach the real remote
  API instead, e.g.
  `curl --noproxy api.example.com --resolve api.example.com:8443:127.0.0.1 https://api.example.com:8443/`.
  Other proxy-aware clients need the name added to `no_proxy`.
- Docker containers in the VM cannot reach it: their `localhost` is their own.
- On macOS, the tunnel can outlive code-vm: if code-vm is killed with
  `kill -9` or crashes, the ssh process it started keeps the guest port open
  to the host service. Find it with `pgrep -lf 'ssh.*-R 127.0.0.1:'` and stop
  it with `kill`. On Linux, ssh stops together with code-vm.

### Using the sandbox from Orca

The [Orca](https://github.com/stablyai/orca) IDE can run its workspaces on an
SSH host, which lets its agents run inside the sandbox as `devuser`. code-vm
generates a keypair for this on the host, outside every mount, and installs
the public half in the guest at every boot.

Lima picks a new forwarded SSH port on each boot, so pin one in
`config.yaml` and restart the VM:

```yaml
sshPort: 60022
```

Then print the values Orca needs:

```bash
code-vm ssh-target
```

In Orca, open Settings, SSH, Add target, enter the host, port, user and
identity file from the output, press Test, then Save. Add the project on that
host at the repository's path in the guest, which is identical to its host
path, and create workspaces on it. Workspaces on "Local" keep using the
host's own Claude. The command also prints an OpenSSH config snippet for use
with plain `ssh`. It never boots the VM; without a pinned port it can only
show the port while the VM runs.

Things to know:

- The guest's SSH host key survives restarts, and `code-vm start` and
  `code-vm ssh-target` keep the `UserKnownHostsFile` from the snippet in step
  with it: after `code-vm recreate` (a new key) either command rewrites the
  pin and says so. A client that still has the old key cached elsewhere, such
  as Orca's own store, must be told to re-trust the target. Doing that
  promptly matters: a client that keeps failing host key verification
  disconnects before authenticating, and every host-side SSH client shares
  one guest-side address, so sshd's per-source penalties would otherwise
  refuse all of them, Lima's own boot probe included, for as long as the
  retries continue. code-vm exempts that address from the penalties for this
  reason; the guest's sshd keeps them for every other source.
- Orca's remote worktrees default to `~/orca/workspaces` in the guest's home,
  which host tools cannot see. Point Orca's remote workspace directory inside
  the repository if that matters.
- Agent session history is not available in remote workspaces.
- Deleting a workspace in Orca cannot take the VM down: code-vm boots the VM
  in its own systemd scope, so it no longer dies with the terminal or process
  that started it. `code-vm doctor` warns when the host cannot do this.
- That scope lives in your systemd user manager, which stops with your last
  session unless lingering is on. Run `loginctl enable-linger` once if the VM
  should outlive a desktop logout or your last SSH connection; `code-vm
  doctor` warns when it is off.

### `containerProxy`

Off by default. When on, `docker run` and `docker build` containers get
`http_proxy` pointed at the guest's Squid. That is useful when image builds need
to fetch packages, but it also injects the proxy into `docker compose` service
containers — where a bare service name like `db` matches no `noProxy` entry and
would be routed to Squid, breaking service-to-service traffic. Enable it per
project only when you need it.

### Firewall modes

```bash
code-vm firewall              # show the current mode
code-vm firewall audit        # allow all domains, keep the proxy and the log
code-vm firewall open --yes   # unfiltered, unlogged agent egress
code-vm firewall allowlist    # back to the default
```

The mode is runtime-only and lives in tmpfs, so **restarting the VM always
reverts to `allowlist`**. There is deliberately no config key: a loosened
firewall must not become the durable default.

Reach for `audit` first — it solves "the domain I need isn't allowlisted" while
keeping the access log. `open` exists for tooling that ignores `http_proxy`, and
gives up the audit trail as well as the filtering.

Two things to keep in mind before loosening it. This VM is shared by every
workspace you have mounted, under a single agent user, so a loosened firewall
applies to all of them at once — including credentials injected for other
projects. And the shipped permission profile allows `python *`, which means the
firewall is the primary defense against exfiltration; with it open, the
realistic risk is not you but prompt injection from content the agent reads
turning into an exfiltration channel.

In every mode the agent still cannot reach host services, and DNS tunneling to
external resolvers stays blocked.

## Profiles

Profiles are shareable customization bundles for the VM: ship a `CLAUDE.md`,
install tools, set the agent's shell, run setup as the agent user. They live
in `~/.config/code-vm/profiles/<name>/` and are activated in `config.yaml`
(next to them, `~/.config/code-vm/sources/` holds the git checkouts of
[sources](#sources)):

```yaml
profiles:
  - fish-shell
```

Get one from git, or author it locally:

```
code-vm profile add https://github.com/your-org/fish-shell-profile fish-shell
code-vm profile list
code-vm profile update
code-vm profile apply     # push changes into the running VM; boots apply automatically
code-vm profile remove fish-shell
```

A profile cloned from a local repository must name it by an absolute path
or a `file://` URL outside every shared directory (projects root and extra
mounts); `profile add` refuses anything else, and `profile update` refuses
to pull from such an origin.

A bundle is a directory:

```
fish-shell/
  profile.yaml      # manifest
  files/            # copied into the agent's home (agent-owned, writable)
    .config/fish/config.fish
  hook.sh           # optional; runs as the agent user, through the proxy
```

`profile.yaml`:

```yaml
description: Fish as the agent's shell, with fisher
packages: [fish]            # apt packages, installed as root
shell: /usr/bin/fish        # agent's login shell
domains:                    # merged into the egress allowlist
  - raw.githubusercontent.com
hook: hook.sh               # runs after files and packages, as the agent
sources:                    # git repositories installed into the home
  - repo: https://github.com/your-org/some-skill
    into: .claude/skills/some-skill
```

Notes:

- Installing a profile means trusting its author with the agent's home, apt
  package selection, egress domains, and code execution as the agent user.
  Hooks never run as root, and a profile cannot touch the locked
  `.claude/settings.json`.
- `profile apply` also brings the guest applier up to the running `code-vm`
  build when it is older, so after upgrading `code-vm` a running VM picks up
  new profile features on the next apply without a restart. Other guest
  scripts still only change on the next start, and apply waits for the boot
  to finish first.
- List order matters: later profiles win file collisions; the last declared
  shell wins.
- Profile-shipped files are canonical — re-installed on every boot and every
  apply, so local edits to them do not survive a restart.
- Hooks run on every boot and every apply: write them idempotent.
- Deactivating a profile stops applying it, but does not uninstall packages,
  revert the shell, or delete files already in the home. `code-vm recreate`
  is the clean-slate path.

### Sources

A profile can install whole git repositories into the agent's home — a
team's skills, say — without vendoring them into `files/`:

```yaml
description: wetf team defaults
sources:
  - repo: https://github.com/wetransform/jira-tickets
    into: .claude/skills/jira-ticket
    ref: 3f2a9c1e7d0b4a5f8c6e2d1b9a7f3e5c4d2b1a0f   # commit: pinned until edited
  - repo: git@github.com:wetransform/some-skill.git
    into: .claude/skills/some-skill
    ref: main                                        # branch: tracks on update
  - repo: https://github.com/wetransform/other-skill
    into: .claude/skills/other-skill
    ref: v1.2.0                                      # tag: moves only if re-pointed upstream
```

For a single repository, skip writing a manifest: `--into` generates a local
wrapper profile with one source (named after the repository unless you give a
name), which you then activate like any other profile:

```
code-vm profile add https://github.com/wetransform/jira-tickets --into .claude/skills/jira-ticket --ref <commit>
```

- `repo` is any URL `git clone` accepts; private repositories use your own
  git credentials, as `profile add` does. A local repository must be an
  absolute path or a `file://` URL outside every shared directory (projects
  root and extra mounts), since the agent could otherwise plant commands
  that git runs on the host; relative paths are refused.
  `into` is a directory relative to the agent's home. Its last segment
  names the source, reduced to letters, digits and `-` (`.oh-my-zsh` is
  `oh-my-zsh`, `jira_tickets` is `jira-tickets`); two sources of one
  profile may not reduce to the same name.
- `ref` is a full commit hash, a tag or a branch, looked up in that order:
  a commit hash is never read as a ref name, so a branch or tag named like
  it cannot shadow the pin, and a tag wins over a branch of the same name
  (git's own precedence). Annotated tags resolve to the commit they point
  at. Only a full hash is a pin: a branch or tag moves on `code-vm profile
  update` whenever its owner moves it; a commit stays put until the
  manifest changes; no `ref` means the remote's default branch.
  Abbreviated hashes and `refs/...` names are rejected with a message. Pin a commit for team
  profiles, so everyone gets the same tree and an upstream push does not
  reach the agent unreviewed.
- Only `code-vm profile add` and `code-vm profile update` touch the network.
  They clone each repository's branches and tags into
  `~/.config/code-vm/sources/<profile>/<source>/`, which code-vm manages and
  never mounts into the guest. Boots and `profile apply` install from that
  local copy, so a fetched source keeps working offline. A change of the
  remote's default branch is picked up on update.
- Only tracked content ships (`git archive` of the resolved commit): no
  `.git`, no ignored files.
- **The destination directory is wiped and refilled on every boot and every
  apply**, so files removed upstream disappear and local edits do not
  survive. That holds even when `into` names a directory that already
  exists, such as `.config` or `.ssh`: everything else in it is deleted.
  Give each source a dedicated directory. No file, template or other source
  of an active profile may land inside it, and `into` cannot contain the
  locked `.claude/settings.json`.
- A source whose repository was never fetched, or whose `ref` no longer
  resolves in the local copy, is *unavailable*: commands print a warning on
  stderr and skip it, the rest of the profile applies, and a destination
  installed earlier stays as it was. `code-vm profile list` shows
  `unavailable: <reason>` under the profile.
- A fetch that fails while a previous copy exists keeps that copy, and the
  source keeps installing from it. `profile update` reports the failure,
  carries on with the remaining sources, and exits non-zero with a summary
  of the failures.
- `code-vm profile remove` also deletes the profile's checkouts.

### Credentials

Profiles can also ship **templates**: files rendered from placeholders
before delivery, so a team can share the whole shape of a credentialed
config (proxies, mirrors, server IDs) while each user supplies only their
own credential sources.

```
wetf-maven/
  profile.yaml
  templates/                 # home-mirroring tree, rendered before delivery
    .m2/settings.xml
```

`profile.yaml` gains two more sections:

```yaml
secrets:
  wetf-repo-user:
    description: Artifactory user for wetf-snapshots/releases
    suggest: gopass show -o wetf/artifactory-user   # inert hint, never executed
  wetf-repo-password:
    suggest: gopass show -o wetf/artifactory-password
vars:
  artifactory-url:
    description: Base URL of the Artifactory instance
```

A template uses `${secret:name}` and `${var:name}` placeholders; anything
else — Maven properties, `${env.FOO}` — passes through untouched. A shipped
`.m2/settings.xml` typically writes the static parts (proxies, mirrors)
verbatim and reserves placeholders only for the credentialed bits:

```xml
<settings>
  <servers>
    <server>
      <id>wetf-snapshots</id>
      <username>${secret:wetf-repo-user}</username>
      <password>${secret:wetf-repo-password}</password>
    </server>
  </servers>
  <proxies>...</proxies>   <!-- shipped as-is, no placeholders needed -->
  <mirrors>...</mirrors>
</settings>
```

`description` and `suggest` are inert display strings on the *host*: nothing
a profile ships is ever run there, and these two fields specifically are
never even parsed as commands. The user's own `secrets.yaml` `command` is
the only host execution in this mechanism. (Profile hooks are the deliberate
exception to "profiles don't execute" — they do run profile-shipped code,
but in the guest, as the agent, as described above.) Values come only from
the user's own mapping:

- **`~/.config/code-vm/secrets.yaml`** — 0600, host-trusted like
  `config.yaml`, never distributed with the profile:

  ```yaml
  secrets:
    wetf-repo-user:
      command: gopass show -o wetf/artifactory-user
    wetf-repo-password:
      command: gopass show -o wetf/artifactory-password
  ```

  `command` runs on the host through the shell; its stdout, with one
  trailing newline stripped, is the value. `value:` is also accepted for a
  literal — a footgun for a real credential, fine for a low-value token.
  (Neither stdin nor a tty is wired up, so a command that needs interactive
  pinentry rather than an already-cached agent/keyring will hang or fail.)

- **`vars:` in `config.yaml`** — the same non-secret literal map as any
  other config key, for things like `artifactory-url: https://...`.

Notes:

- Mapping a secret makes its value readable by the agent, and therefore by
  every active profile's hook, not just the one that declared it. Install
  profiles from sources you trust with the secrets you map, and map only
  sandbox-appropriate credentials.
- A declared-but-unmapped secret or var fails `code-vm start` /
  `profile apply` with the exact snippet to paste into `secrets.yaml` or
  `config.yaml`; nothing partial reaches the guest. `code-vm secrets` lists
  every secret and var the active profiles declare, mapped or not, without
  ever printing a value.
- Resolution happens at `code-vm start`, `code-vm profile apply`, and any
  invocation that has to boot the VM — never per invocation against an
  already-running VM, so there is no per-command secret-manager prompt.
- On a cold boot, hooks run as part of the guest's own boot sequence,
  before `code-vm start` pushes the first rendered template: a hook that
  reads a profile-shipped template must tolerate it not existing yet.
- Rotation: rotate the credential at its source (gopass, pass, op, …), then
  either restart the VM or run `code-vm profile apply` — code-vm
  re-resolves and re-pushes every time, never caching an old value.

## Verifying UI in a browser

Agents in every sandbox have a `browser` MCP tool: headless Chromium driven by
[Playwright MCP](https://github.com/microsoft/playwright-mcp), registered for
both Claude Code and OpenCode. An agent can open a page, read its accessibility
snapshot and take a screenshot to check what it built.

- **First boot.** The browser installs in the background, a minute or two after
  `code-vm start` returns. Until it finishes, the tool says so. The download
  runs as an unprivileged user through the proxy.
- **A failed install.** A failed attempt is retried every five minutes, up to
  six times, so a network that comes back heals it. When the tool reports that
  the install failed, see why with
  `code-vm admin -- sudo journalctl -u sandbox-browser-install`, then restart
  the VM or retry with
  `code-vm admin -- sudo systemctl reset-failed sandbox-browser-install` and
  `code-vm admin -- sudo systemctl restart sandbox-browser-install`. Use
  `restart`, not `start`: the unit stays active after a successful run, so
  `start` does nothing.
- **What it can reach.** Localhost dev servers, including `*.localhost` names
  and `[::1]`, are reached directly. Everything else goes through the proxy and
  follows the allowlist (`code-vm allow`).
- **Versions.** Node is pinned in `install-browser-mcp.sh`; Playwright MCP and
  every package it depends on are pinned by
  `internal/guest/files/browser-mcp/package-lock.json`. Renovate bumps both. A
  bump installs in the background on the VM's next restart; sessions already
  running keep the previous version until they end.
- **Upgrading code-vm.** The first restart after an upgrade that adds guest
  packages needs network access: they install while the VM boots, before the
  firewall is up.
- **Claude Code registration.** It lives in `~/.claude.json` and is restored on
  each boot and on `config apply`, so your own MCP servers keep working. When
  the entry is already present, the file is not touched. Restart running Claude
  sessions after a `config apply` that restored the entry. `browser` is a
  reserved server name there: an entry of your own under that name is replaced
  on the next boot or `config apply`.

## Security model

The perimeter is the VM boundary. Inside it, the agent is separated from guest
root: `devuser` has no sudo and the rootful Docker daemon is masked, so the
agent's own rootless `dockerd` cannot be used to become guest root.

The agent never has unfiltered egress, not even while the guest boots: an
early systemd unit rejects all traffic for the agent UID before the network,
sshd and the agent's user manager come up, and the full firewall replaces
that rule once the boot sequence builds it. The guard fails closed: the
agent's user manager requires it, and sshd refuses the agent's login while it
is not active. Both the guard and the firewall cover IPv6 and the agent's
subordinate UID ranges, so neither a user namespace nor the user-mode
network's IPv6 gateway is a way around them.

### Known limitations

These are consequences of the design, not oversights:

- **`--privileged` grants nothing outside the user namespace.** Rootless
  dockerd accepts the flag, but the capabilities it grants are confined to the
  daemon's user namespace: a privileged container still cannot write host
  kernel state, load modules, or reach guest root. Workloads that need *real*
  privileges (arbitrary `sysctl`s, host networking) do not work — that is the
  cost of rootless Docker, accepted in exchange for real separation between
  the agent and guest root.
- **No cross-project isolation.** One agent user with all workspaces mounted
  means one project's agent can read another's tree and injected credentials.
- **One allowlist for every workspace.** There is a single agent user and a
  single Squid, so a domain allowed for one project is allowed for all of them.
- **Mounts need a VM restart**, because Lima declares them in the instance
  config.
- **Guest root is reachable from the host** by anyone who can run `limactl` —
  you, never the agent.
- **Orca's relay is agent-controllable.** Orca installs its relay into the
  agent's home and trusts what it says; a compromised agent can speak to the
  Orca app through it, as with any SSH host Orca manages.
- **SSH sessions run under the agent's resource limits, `code-vm -- ...`
  sessions do not.** Logins as `devuser` land in its systemd slice
  (`TasksMax`, `MemoryMax`); sessions started through `sandbox-exec` are
  children of the admin login and unlimited.

## Testing

```bash
mise run test:unit   # Go tests: config, template rendering, argv construction
mise run lint        # golangci-lint + shellcheck
mise run test:vm     # full VM suite; requires KVM on Linux, HVF on macOS, python3
```

`mise run test:vm` builds its own throwaway VM (`code-sandbox-test`, minimal
resources) from a scratch config and deletes it afterwards, so it never touches
the instance you work in — it asserts that, comparing the default instance's
state and machine-id before and after. `CODE_VM_KEEP=1` leaves the test VM up for
debugging a failure.

Because `instance` is a config key, the same mechanism runs two VMs deliberately:
point `--config` at another file naming another instance.

CI runs `fmt-check`, `lint`, `test:unit` and `build` on every push. The VM suite
needs nested KVM and a Lima install, so it lives in a separate `vm-suite` job
that is **triggered manually** from the Actions tab (`workflow_dispatch`) while we
confirm the stack comes up on a GitHub runner at all. Run it locally with
`mise run test:vm` — and do, before anything that touches a security control,
because CI showing green does not yet mean the suite passed.

The VM suite asserts the primitives testcontainers depends on — API socket,
socket bind-mounting, Ryuk, published ports — rather than driving a JVM
testcontainers run, which belongs with the projects that use it.

## Releasing

Run the **Release** workflow from the Actions tab on `main`. Tick **Dry-Run**
first to preview the version and release notes without releasing anything.

The version comes from the conventional commits since the last release: `feat`
bumps the minor version, `fix` the patch version, and a breaking change the
major version. With none of those since the last release, nothing is released.
The workflow updates `CHANGELOG.md`, tags the release commit `vX.Y.Z`, and
attaches the archives and `checksums.txt` that `mise run ci:set-version` builds.

To check the packaging locally, run `mise run release:build --version
0.0.0-test` and look in `dist/release/`.

The workflow file (`.github/workflows/tf-release.yml`) is generated by
github-bootstrap from the presets in `.wetf-repo.yml`; don't edit it by hand.
