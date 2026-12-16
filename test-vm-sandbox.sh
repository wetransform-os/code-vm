#!/bin/bash
###############################################################################
# test-vm-sandbox.sh — VM sandbox security and functionality suite
#
# Requires KVM on Linux, HVF on macOS, and curl and python3 on the host.
# Run via: mise run test:vm
#
# Runs against a throwaway VM of its own, never the one in daily use. The suite
# deletes and recreates its instance, flips firewall modes, and calls `code-vm
# mount`, which rewrites the config it is given — all of which would wreck a
# working VM's state and leave junk in the real config. Isolation comes from a
# scratch config file naming a different Lima instance, passed via --config, so
# there is exactly one thing to get right.
#
# CODE_VM_KEEP=1 leaves the test VM running afterwards, for poking at a failure.
###############################################################################
set -uo pipefail

# Absolute path: several assertions cd elsewhere before invoking it.
CODE_VM_BIN="$(pwd)/dist/code-vm"
AGENT_USER=devuser

INSTANCE=code-sandbox-test
TEST_CONFIG_DIR=$(mktemp -d)
CONFIG_FILE="$TEST_CONFIG_DIR/config.yaml"

# The suite runs code-vm from this repository, and code-vm refuses to work
# outside a shared directory, so the projects root has to cover the checkout.
# Test workspaces are created under it and removed as they are used.
PROJECTS_ROOT=$(dirname "$(pwd)")

# A linked worktree's `.git` file points at a gitdir under the *main*
# checkout, which can sit outside the directory the line above covers (a
# worktree nested a few levels down, e.g. under a `.claude/worktrees/<name>`
# checkout used for isolated agent runs, or a worktree created entirely
# elsewhere, e.g. `git worktree add /tmp/foo`). When that gitdir is
# unreachable in the guest, every git command run there fails with "not a git
# repository" even though the working tree itself is mounted fine —
# including host git identity seeding, which shells out to `git` in the
# guest. Widen coverage via an extra mount in that case rather than replacing
# PROJECTS_ROOT with the gitdir's parent: PROJECTS_ROOT must keep covering
# the checkout itself (that is what resolveWorkdir resolves `agent` calls
# against), so the gitdir gets its own mount alongside it. The common case
# (checkout root's parent already covers its own .git) is untouched.
GIT_COMMON_DIR=$(git rev-parse --path-format=absolute --git-common-dir 2> /dev/null || true)
EXTRA_MOUNTS_LINE=""
if [ -n "$GIT_COMMON_DIR" ]; then
    case "$GIT_COMMON_DIR" in
    "$PROJECTS_ROOT"/*) ;; # already covered
    *) EXTRA_MOUNTS_LINE="extraMounts: [\"$(dirname "$GIT_COMMON_DIR")\"]" ;;
    esac
fi

# Minimal resources: this VM builds a few small images and runs two alpines, so
# it does not need the 12GiB the real one gets, and a smaller disk means a
# recreate costs less.
cat > "$CONFIG_FILE" << YAML
instance: $INSTANCE
projectsRoot: $PROJECTS_ROOT
$EXTRA_MOUNTS_LINE
cpus: 2
memory: 6GiB
disk: 40GiB
containerProxy: false
sshPort: 60122
YAML

# Every invocation carries --config, so nothing can reach the real VM or config.
CODE_VM_ARGS=("$CODE_VM_BIN" --config "$CONFIG_FILE")
# For embedding in `bash -c` strings, where an array cannot go. Paths here come
# from pwd and mktemp, so word splitting is safe.
CODE_VM_STR="$CODE_VM_BIN --config $CONFIG_FILE"

cleanup() {
    if [ "${CODE_VM_KEEP:-}" = "1" ]; then
        echo ""
        echo "[test] CODE_VM_KEEP=1 — leaving $INSTANCE running; config: $CONFIG_FILE"
        return
    fi
    echo ""
    echo "[test] Removing the throwaway VM ($INSTANCE)..."
    limactl delete --force "$INSTANCE" > /dev/null 2>&1 || true
    rm -rf "$TEST_CONFIG_DIR"
}
trap cleanup EXIT

# Recorded before anything runs, asserted at the end: the default instance must
# come out of this untouched. This is the guard for the whole isolation scheme —
# `code-vm firewall` once built its client without consulting the config and so
# reconfigured whichever VM was in daily use. Note it cannot tell a leak from you
# stopping or recreating that VM yourself mid-run; the message says so.
DEFAULT_INSTANCE=code-sandbox
default_state() { limactl list "$DEFAULT_INSTANCE" --format '{{.Status}}' 2>/dev/null || true; }
default_identity() {
    limactl shell "$DEFAULT_INSTANCE" sudo cat /etc/machine-id 2>/dev/null || echo "(not running)"
}
DEFAULT_STATE_BEFORE=$(default_state)
DEFAULT_ID_BEFORE=$(default_identity)

PASS=0
FAIL=0

pass() {
    PASS=$((PASS + 1))
    echo "  PASS: $1"
}

fail() {
    FAIL=$((FAIL + 1))
    echo "  FAIL: $1"
}

# Run a command as root in the guest.
adm() { limactl shell "$INSTANCE" sudo "$@"; }

# `stat -c` is GNU-only, `stat -f` for macOS.
host_uid_of() { stat -c '%u' "$1" 2> /dev/null || stat -f '%u' "$1"; }

# Run a command as the agent user through the real CLI.
agent() { "${CODE_VM_ARGS[@]}" -- "$@"; }

# Print the host's listening TCP sockets as ADDR:PORT, one per line. `ss` is
# Linux-only and lsof is what macOS ships; a probe that cannot run returns
# non-zero so that a listener check never passes on an empty answer.
host_listeners() {
    if command -v ss > /dev/null 2>&1; then
        ss -tln | awk 'NR > 1 { print $4 }'
    elif command -v lsof > /dev/null 2>&1; then
        # lsof exits 1 when nothing matches, which is a valid empty answer.
        { lsof -nP -iTCP -sTCP:LISTEN -F n || [ $? -eq 1 ]; } | sed -n 's/^n//p'
    else
        echo "[test] neither ss nor lsof is available to list host listeners" >&2
        return 1
    fi
}

# assert_listeners DESC PORT PATTERN: every host listener on PORT must match
# the extended regex PATTERN; "^$" demands that nothing listens on PORT. A
# host that cannot be inspected fails the check instead of passing it.
assert_listeners() {
    local desc="$1" port="$2" pattern="$3" all
    if ! all=$(host_listeners); then
        fail "$desc (cannot list host listeners)"
    elif grep -E ":$port\$" <<< "$all" | grep -Eqv "$pattern"; then
        fail "$desc"
    else
        pass "$desc"
    fi
}

assert_ok() {
    local desc="$1"
    shift
    if "$@" > /dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi
}

assert_fails() {
    local desc="$1"
    shift
    if "$@" > /dev/null 2>&1; then fail "$desc (command unexpectedly succeeded)"; else pass "$desc"; fi
}

# with_deadline SECS CMD...: run CMD, failing it if it has not finished within
# SECS. Portable: macOS ships no `timeout`, so a background watchdog kills the
# command instead.
with_deadline() {
    local secs="$1" pid wd rc
    shift
    "$@" &
    pid=$!
    (
        sleep "$secs"
        kill "$pid" 2> /dev/null
    ) &
    wd=$!
    wait "$pid"
    rc=$?
    kill "$wd" 2> /dev/null
    wait "$wd" 2> /dev/null || true
    return "$rc"
}

echo ""
echo "================================================================"
echo "  VM Sandbox Test Suite"
echo "================================================================"
echo ""

echo "[test] Building code-vm..."
if mise run build; then pass "code-vm builds"; else fail "code-vm builds"; exit 1; fi

echo "[test] Starting the sandbox VM (first boot provisions; this takes minutes)..."
if "${CODE_VM_ARGS[@]}" start; then pass "VM starts"; else fail "VM starts"; exit 1; fi

# Pre-clean state a previous warm-VM suite run may have left behind, so the
# egress assertions below see boot-fresh conditions. A clean guest is a no-op.
adm sh -c 'rm -f /run/sandbox/squid-allow.d/10-*.conf && squid -k reconfigure' > /dev/null 2>&1 || true

echo ""
echo "── Agent user isolation ──────────────────────────────────────────"

assert_fails "agent cannot sudo" \
    limactl shell "$INSTANCE" sudo -u "$AGENT_USER" sudo -n true

if [ "$(adm id -u "$AGENT_USER")" = "$(id -u)" ]; then
    pass "agent UID matches the host user"
else
    fail "agent UID matches the host user (guest=$(adm id -u "$AGENT_USER") host=$(id -u))"
fi

if adm id -nG "$AGENT_USER" | tr ' ' '\n' | grep -qx sudo; then
    fail "agent is not in the sudo group"
else
    pass "agent is not in the sudo group"
fi

echo ""
echo "── Host filesystem exposure ──────────────────────────────────────"

assert_fails "host \$HOME is not mounted in the guest" \
    adm test -d "$HOME/.ssh"

assert_ok "projects root is mounted" adm test -d "$PROJECTS_ROOT"

echo ""
echo "── Docker ────────────────────────────────────────────────────────"

assert_ok "rootless docker responds to the agent" agent docker info
assert_fails "rootful docker.service is masked" adm systemctl is-enabled docker.service

if adm test -S "/run/user/$(id -u)/docker.sock"; then
    pass "rootless docker socket exists at the agent's runtime dir"
else
    fail "rootless docker socket exists at the agent's runtime dir"
fi

echo ""
echo "── Exec path ─────────────────────────────────────────────────────"

if [ "$(agent id -u)" = "$(id -u)" ]; then
    pass "code-vm runs as the agent user with the host UID"
else
    fail "code-vm runs as the agent user with the host UID"
fi

if [ "$(agent id -un)" = "$AGENT_USER" ]; then
    pass "code-vm runs as $AGENT_USER"
else
    fail "code-vm runs as $AGENT_USER (got $(agent id -un))"
fi

WORK_SUBDIR="$PROJECTS_ROOT/.code-vm-test-cwd"
mkdir -p "$WORK_SUBDIR"
if [ "$(cd "$WORK_SUBDIR" && agent pwd)" = "$WORK_SUBDIR" ]; then
    pass "working directory is preserved into the guest"
else
    fail "working directory is preserved into the guest"
fi
rmdir "$WORK_SUBDIR"

# A command's output must be exactly its own. Session setup probes guest state
# on every invocation, and those reads used to leak cat's "No such file or
# directory" for the allowlist fragment — which is absent whenever no extra
# domains are configured, i.e. by default.
QUIET_OUT=$(agent true 2>&1)
if [ -z "$QUIET_OUT" ]; then
    pass "an agent command produces no output of its own"
else
    fail "an agent command leaked session-setup noise: [$QUIET_OUT]"
fi

if [ "$(agent echo hello 2>&1)" = "hello" ]; then
    pass "an agent command's output is exactly its own"
else
    fail "an agent command's output is exactly its own (got: $(agent echo hello 2>&1))"
fi

if agent env | grep -q '^DOCKER_HOST=unix:///run/user/'; then
    pass "DOCKER_HOST is exported to the agent"
else
    fail "DOCKER_HOST is exported to the agent"
fi

if agent env | grep -q '^https_proxy=http://localhost:3128$'; then
    pass "proxy env is exported to the agent"
else
    fail "proxy env is exported to the agent"
fi

# Captured first: code-vm exits non-zero here by design, and under pipefail
# that would fail the pipeline even though grep matches.
UNCOVERED_OUT=$( (cd /tmp && "${CODE_VM_ARGS[@]}" -- true) 2>&1 )
if echo "$UNCOVERED_OUT" | grep -q "code-vm mount"; then
    pass "running outside a shared directory fails with actionable advice"
else
    fail "running outside a shared directory fails with actionable advice"
fi

echo ""
echo "── Firewall ──────────────────────────────────────────────────────"

VERIFY=$(adm cat /run/firewall-verify)
for kv in "VERIFY=ok" "OUTPUT_POLICY=DROP" "IPV6_OUTPUT_POLICY=DROP" "UDP_DROP=yes" "PROXY_UID_RULE=yes" \
    "AGENT_GATEWAY_REJECT=yes" "SQUID_RUNNING=yes"; do
    if echo "$VERIFY" | grep -qx "$kv"; then
        pass "firewall self-verify: $kv"
    else
        fail "firewall self-verify: $kv (got: $(echo "$VERIFY" | tr '\n' ' '))"
    fi
done

# The assertions above trust the guest's own report. These check the rules
# directly, because a self-check can be wrong in the direction that matters:
# the gateway-reject check used to match any rule mentioning the agent UID, so
# the agent-to-Squid ACCEPT rule satisfied it and the report said "yes" whether
# or not the reject existed.
RULES=$(adm iptables -S OUTPUT)
# shellcheck disable=SC2016 # awk program, expanded inside the guest
GUEST_GW=$(adm sh -c 'ip route show default | awk "{print \$3; exit}"')
GUEST_AGENT_UID=$(adm id -u "$AGENT_USER")
GUEST_PROXY_UID=$(adm id -u proxy)

for spec in \
    "-P OUTPUT DROP" \
    "-A OUTPUT -p udp -j DROP" \
    "-A OUTPUT -m owner --uid-owner $GUEST_PROXY_UID -j ACCEPT" \
    "-A OUTPUT -d ${GUEST_GW}/32 -m owner --uid-owner ${GUEST_AGENT_UID} -j REJECT --reject-with icmp-port-unreachable"; do
    if echo "$RULES" | grep -qxF -- "$spec"; then
        pass "iptables rule present: $spec"
    else
        fail "iptables rule present: $spec"
    fi
done

# A failed boot must leave no readiness signal and no stale failure marker.
assert_fails "no boot-failure marker on a healthy VM" \
    adm test -e /run/sandbox-boot-failed

# No -f here: the API root returns 404, and for HTTPS a Squid denial breaks
# the CONNECT tunnel itself, so any completed HTTP exchange proves reachability.
assert_ok "allowlisted domain reachable through the proxy" \
    agent curl -sS -o /dev/null --max-time 20 https://api.anthropic.com
assert_fails "non-allowlisted domain blocked" \
    agent curl -fsS -o /dev/null --max-time 20 https://example.org
assert_fails "direct egress bypassing the proxy is blocked" \
    agent env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
    curl -fsS -o /dev/null --max-time 20 https://example.org
assert_fails "DNS tunneling to an external resolver is blocked" \
    agent timeout 10 nslookup example.org 1.1.1.1

if [ "$(adm sh -c 'ls /run/sandbox/squid-allow.d | tr "\n" " "')" = "00-base.conf " ]; then
    pass "allowlist fragment dir holds only the base fragment after boot"
else
    fail "allowlist fragment dir holds only the base fragment after boot"
fi

echo ""
echo "── Settings lock ─────────────────────────────────────────────────"

SETTINGS="/home/$AGENT_USER/.claude/settings.json"
# Group compared numerically: the guest group carrying the host GID is not
# necessarily named after the agent (a host GID of 100 lands in "users"), so
# asserting on the name would fail on a perfectly correct guest.
HOST_GID=$(id -g)
if [ "$(adm stat -c '%U:%g %a' "$SETTINGS")" = "root:$HOST_GID 444" ]; then
    pass "settings.json is root-owned and read-only"
else
    fail "settings.json is root-owned and read-only (got $(adm stat -c '%U:%g %a' "$SETTINGS"))"
fi

assert_fails "agent cannot write settings.json" \
    agent bash -c "echo '{}' > $SETTINGS"
assert_fails "agent cannot write settings.local.json" \
    agent bash -c "echo '{}' > /home/$AGENT_USER/.claude/settings.local.json"
assert_fails "agent cannot write /etc" \
    agent bash -c "echo x > /etc/code-vm-probe"

# The lock step runs as root while the agent owns ~/.claude, so a directory
# entry the agent swaps for a symlink must not redirect root's writes. Both
# the file-level and the directory-level swap are exercised; a canary the
# agent cannot write proves the write went nowhere. `config apply` is the
# live trigger; the same script runs at boot against whatever the agent left
# on disk, so a boot-time plant is covered by the same code path.
CANARY=/tmp/code-vm-lock-canary
adm sh -c "echo canary > $CANARY && chown root:root $CANARY && chmod 0644 $CANARY"
agent bash -c "cd ~/.claude && rm -f settings.json settings.local.json && ln -s $CANARY settings.json && ln -s $CANARY settings.local.json"
assert_ok "config apply replaces planted file symlinks" \
    "${CODE_VM_ARGS[@]}" config apply
assert_ok "planted file symlinks did not redirect root's writes" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo cat $CANARY)\" = canary ]"
assert_ok "settings.json is a regular locked file again" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo stat -c '%F:%U:%a' $SETTINGS)\" = 'regular file:root:444' ]"
assert_ok "settings.local.json is a regular locked file again" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo stat -c '%F:%U:%a' /home/$AGENT_USER/.claude/settings.local.json)\" = 'regular file:root:444' ]"

adm sh -c "rm -rf /tmp/code-vm-lock-dir && install -d -m 0755 /tmp/code-vm-lock-dir"
agent bash -c "cd ~ && mv .claude .claude.real && ln -s /tmp/code-vm-lock-dir .claude"
assert_fails "config apply refuses a symlinked .claude directory" \
    "${CODE_VM_ARGS[@]}" config apply
assert_ok "nothing was written through the symlinked directory" \
    bash -c "[ -z \"\$(limactl shell $INSTANCE sudo ls -A /tmp/code-vm-lock-dir)\" ]"
agent bash -c "cd ~ && rm .claude && mv .claude.real .claude"
assert_ok "config apply succeeds once the directory is real again" \
    "${CODE_VM_ARGS[@]}" config apply
adm rm -rf "$CANARY" /tmp/code-vm-lock-dir

# A FIFO planted at settings.json must not stall the lock step: with no
# writer, opening it would block for good, and at boot that means a VM that
# never comes up. The deadline is generous; a hang is what is being ruled out.
agent bash -c "cd ~/.claude && rm -f settings.json && mkfifo settings.json"
assert_ok "config apply completes with a FIFO planted at settings.json" \
    with_deadline 120 "${CODE_VM_ARGS[@]}" config apply
assert_ok "the FIFO was replaced by a regular locked file" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo stat -c '%F:%U:%a' $SETTINGS)\" = 'regular file:root:444' ]"

# Whatever the agent leaves in settings.json feeds the enabledPlugins
# snapshot. A non-object there used to fail the jq merge and, with set -e,
# the whole lock step — at boot, for good, since the file persists.
agent bash -c "cd ~/.claude && rm -f settings.json && echo '{\"enabledPlugins\":[\"x\"]}' > settings.json"
assert_ok "config apply completes with a non-object enabledPlugins planted" \
    "${CODE_VM_ARGS[@]}" config apply
assert_ok "the planted value was not carried into the locked file" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo jq -c '.enabledPlugins // {}' $SETTINGS)\" = '{}' ]"
assert_ok "settings.json is locked again" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo stat -c '%F:%U:%a' $SETTINGS)\" = 'regular file:root:444' ]"

# A missing .claude is created by the lock step itself; it must come out
# agent-owned (Claude Code writes its own state there) with the settings
# locked inside it.
agent bash -c "cd ~ && mv .claude .claude.real"
assert_ok "config apply creates a missing .claude" \
    "${CODE_VM_ARGS[@]}" config apply
assert_ok "the created .claude is agent-owned" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo stat -c '%F:%U:%a' /home/$AGENT_USER/.claude)\" = 'directory:$AGENT_USER:755' ]"
assert_ok "settings.json inside it is locked" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo stat -c '%F:%U:%a' $SETTINGS)\" = 'regular file:root:444' ]"
agent bash -c "cd ~ && rm -rf .claude && mv .claude.real .claude"
assert_ok "config apply succeeds with the original directory restored" \
    "${CODE_VM_ARGS[@]}" config apply

echo ""
echo "── Agent CLIs ────────────────────────────────────────────────────"

# These must hold the moment `code-vm start` returns. The CLI update runs after
# the firewall now, so readiness gates on the boot-complete marker rather than
# the firewall's verify file — otherwise start returns mid-download and the CLIs
# are intermittently absent.
assert_ok "boot reported complete, not merely firewalled" \
    adm test -f /run/sandbox-boot-complete
assert_ok "the agent can run claude" agent claude --version
assert_ok "the agent can run opencode" agent opencode --version

# The CLI update is root-driven but runs as the agent, so nothing the agent can
# write may influence it. Plant both known injection points and confirm neither
# fires. (It now also runs behind the proxy, so an injection would be filtered
# and logged — this keeps it from executing at all.)
adm bash -c 'echo "touch /tmp/canary-rc" >> /home/'"$AGENT_USER"'/.profile
    mkdir -p /home/'"$AGENT_USER"'/.local/bin
    printf "#!/bin/bash\ntouch /tmp/canary-path\nexec /usr/bin/curl \"\$@\"\n" > /home/'"$AGENT_USER"'/.local/bin/curl
    chmod +x /home/'"$AGENT_USER"'/.local/bin/curl
    rm -f /tmp/canary-rc /tmp/canary-path' > /dev/null 2>&1
adm /usr/local/lib/sandbox/update-agent-clis.sh > /dev/null 2>&1

assert_fails "the agent's ~/.profile does not run during the pre-firewall CLI update" \
    adm test -e /tmp/canary-rc
assert_fails "an agent PATH entry cannot shadow commands in the CLI update" \
    adm test -e /tmp/canary-path

adm bash -c 'rm -f /home/'"$AGENT_USER"'/.local/bin/curl /tmp/canary-rc /tmp/canary-path
    sed -i "/canary-rc/d" /home/'"$AGENT_USER"'/.profile' > /dev/null 2>&1

echo ""
echo "── Browser verification ──────────────────────────────────────────"

# Wait for the background install (first boot downloads ~150 MB). The unit
# must actually have run: Result=success is also systemd's default for a
# unit that never started, or was skipped by its condition. A unit that does
# not exist at all is not worth waiting for.
for _ in $(seq 180); do
    [ "$(adm systemctl show -p LoadState --value sandbox-browser-install.service)" = loaded ] || break
    [ "$(adm systemctl show -p ExecMainExitTimestampMonotonic --value sandbox-browser-install.service)" -gt 0 ] 2> /dev/null && break
    sleep 5
done
assert_ok "the browser install unit ran and succeeded" bash -c \
    "[ \"\$(limactl shell $INSTANCE systemctl show -p ConditionResult,Result --value sandbox-browser-install.service | tr '\n' ' ')\" = 'yes success ' ]"
# start did not wait. A blocking `systemctl start` from inside sandbox-boot.sh
# would deadlock (the unit is After=sandbox-boot.service), so the install can
# only have started once the boot sequence was already active.
assert_ok "start does not wait for the browser install" bash -c \
    "boot=\$(limactl shell $INSTANCE systemctl show -p ActiveEnterTimestampMonotonic --value sandbox-boot.service) && \
     inst=\$(limactl shell $INSTANCE systemctl show -p ExecMainStartTimestampMonotonic --value sandbox-browser-install.service) && \
     [ \"\$boot\" -gt 0 ] && [ \"\$inst\" -gt 0 ] && [ \"\$boot\" -le \"\$inst\" ]"
# Found by name, not by layout. `--browser chromium` runs the full Chrome for
# Testing build, so that is the only executable installed. Everything that
# walks or loads the downloaded tree runs as the agent, never as root.
BROWSER_BIN=$(agent find -L /opt/playwright-mcp/browsers -type f -name chrome 2> /dev/null | head -1)
assert_ok "the browser is installed" test -n "$BROWSER_BIN"
assert_ok "the browser lacks no shared library" bash -c \
    "[ -n '$BROWSER_BIN' ] && out=\$($CODE_VM_STR -- ldd '$BROWSER_BIN') && ! grep -q 'not found' <<< \"\$out\""
assert_ok "the agent can run the private Node" agent /opt/playwright-mcp/node/bin/node --version
assert_ok "the agent can execute the browser" agent test -x "$BROWSER_BIN"
assert_fails "Node is not on the agent's PATH" agent sh -c 'command -v npm || command -v node'
assert_fails "the agent cannot write the browser install" agent test -w /opt/playwright-mcp/
assert_fails "the agent cannot write the launcher" agent test -w /usr/local/bin/sandbox-browser-mcp
# shellcheck disable=SC2016 # expanded by the guest shell
assert_ok "the install is root-owned, not group- or world-writable, and has no set-id bit" \
    agent sh -c 'test -d /opt/playwright-mcp/ && out=$(find -L /opt/playwright-mcp \( ! -user root -o ! -group root -o -perm /022 -o -perm /6000 \) -print -quit) && [ -z "$out" ]'
# Downloaded code never runs as root: the fetch user is confined to Squid.
assert_ok "the fetch user exists" adm id -u sandbox-browser
assert_ok "the fetch user may not use cron" adm grep -qx sandbox-browser /etc/cron.deny
assert_ok "the fetch user may not use at" adm grep -qx sandbox-browser /etc/at.deny
assert_ok "the fetch user's password is locked" bash -c \
    "limactl shell $INSTANCE sudo passwd -S sandbox-browser | awk '{ print \$2 }' | grep -qx L"
assert_ok "the fetch user's account does not expire (setpriv keeps working)" bash -c \
    "limactl shell $INSTANCE sudo chage -l sandbox-browser | grep -Eq '^Account expires[[:space:]]*: never'"
assert_fails "the fetch user has no direct egress" \
    adm setpriv --reuid sandbox-browser --regid sandbox-browser --clear-groups curl -fsS --noproxy '*' --max-time 10 -o /dev/null https://registry.npmjs.org/
# The marker names the MCP version, the Node version and the lockfile's
# hash, so a lockfile-only change installs afresh.
BROWSER_PKG=internal/guest/files/browser-mcp
BROWSER_PINS="$(jq -r '.dependencies["@playwright/mcp"]' "$BROWSER_PKG/package.json") node$(sed -n 's/^NODE_VERSION=//p' internal/guest/files/scripts/install-browser-mcp.sh) lock$({ sha256sum "$BROWSER_PKG/package-lock.json" 2> /dev/null || shasum -a 256 "$BROWSER_PKG/package-lock.json"; } | cut -c1-12)"
assert_ok "the installed version matches the pins" bash -c \
    "[ \"\$(limactl shell $INSTANCE cat /opt/playwright-mcp/.version)\" = '$BROWSER_PINS' ]"
assert_ok "the install was made from the shipped lockfile" bash -c \
    "limactl shell $INSTANCE cat /opt/playwright-mcp/package-lock.json | cmp -s - $BROWSER_PKG/package-lock.json"
assert_ok "playwright-core is the version the lockfile pins" bash -c \
    "[ \"\$(limactl shell $INSTANCE jq -r .version /opt/playwright-mcp/node_modules/playwright-core/package.json)\" = \"\$(jq -r '.packages[\"node_modules/playwright-core\"].version' $BROWSER_PKG/package-lock.json)\" ]"
# Only root can create the install lock (/run/lock is world-writable).
assert_ok "the install lock is in a root-only directory" bash -c \
    "[ \"\$(limactl shell $INSTANCE stat -c '%U %a' /run/sandbox-browser-install.lock)\" = 'root 644' ] && \
     ! limactl shell $INSTANCE test -e /run/lock/sandbox-browser-install.lock"
# A failing install leaves the working one in place, and a bad MCP pin fails
# before anything is downloaded.
assert_fails "an install of a nonexistent version fails" \
    adm env BROWSER_MCP_VERSION=0.0.0-does-not-exist /usr/local/lib/sandbox/install-browser-mcp.sh
assert_ok "a failed install keeps the previous install" bash -c \
    "limactl shell $INSTANCE sudo cat /opt/playwright-mcp/.version | grep -qv '^0.0.0-does-not-exist' && limactl shell $INSTANCE sudo test -x '$BROWSER_BIN'"
assert_fails "a failed install leaves no staging directory" adm sh -c 'ls -d /var/lib/sandbox-browser-fetch/stage.* /opt/playwright-mcp-*.new.* 2>/dev/null | grep -q .'
# The active version and, after an upgrade, the previous one (for sessions
# started on it); nothing else.
assert_ok "only the active and at most the previous version directory remain" bash -c \
    "dirs=\$(limactl shell $INSTANCE sh -c 'ls -d /opt/playwright-mcp-*') && \
     [ \"\$(wc -l <<< \"\$dirs\")\" -le 2 ] && \
     grep -qx \"\$(limactl shell $INSTANCE readlink -f /opt/playwright-mcp)\" <<< \"\$dirs\""
# Concurrent runs serialize (the second waits on the lock and then finds the
# pins already installed). Both must succeed.
# shellcheck disable=SC2016 # expanded by the guest shell
assert_ok "two concurrent installer runs both succeed" \
    adm sh -c '/usr/local/lib/sandbox/install-browser-mcp.sh & a=$!; /usr/local/lib/sandbox/install-browser-mcp.sh & b=$!; wait $a && wait $b'
# Root copies what the fetch user wrote, so a malicious fetch must not be able
# to point root anywhere else. Root-run steps take no test hook: the real
# fetch script is swapped for a hostile stand-in (the stub below) for one run
# and then restored. The stub records what it managed to do.
assert_ok "hard links to other users' files are refused (fs.protected_hardlinks)" \
    bash -c "[ \"\$(limactl shell $INSTANCE cat /proc/sys/fs/protected_hardlinks)\" = 1 ]"
FETCH_SCRIPT=/usr/local/lib/sandbox/fetch-browser-mcp.sh
FAIL_DROPIN=/run/systemd/system/sandbox-browser-install.service.d
REAL_INSTALL=$(adm readlink -f /opt/playwright-mcp)
# Everything this part changes in the guest is undone here, also when the
# suite is interrupted (it matters with CODE_VM_KEEP=1): the real fetch
# script from the checkout, the install unit without the failure drop-in, and
# the real install active.
restore_browser_install() {
    adm sh -c "cat > $FETCH_SCRIPT && chmod 0755 $FETCH_SCRIPT" < internal/guest/files/scripts/fetch-browser-mcp.sh > /dev/null 2>&1
    adm sh -c "rm -rf $FAIL_DROPIN && systemctl daemon-reload" > /dev/null 2>&1
    adm sh -c "test -e /opt/playwright-mcp.suite-aside && mv -T /opt/playwright-mcp.suite-aside /opt/playwright-mcp" > /dev/null 2>&1
    [ -n "$REAL_INSTALL" ] &&
        adm sh -c "ln -sfn $(basename "$REAL_INSTALL") /opt/playwright-mcp.link.tmp && mv -T /opt/playwright-mcp.link.tmp /opt/playwright-mcp && rm -rf /opt/playwright-mcp-*suite*" > /dev/null 2>&1
    adm sh -c "systemctl reset-failed sandbox-browser-install; systemctl restart sandbox-browser-install" > /dev/null 2>&1
}
trap 'restore_browser_install; cleanup' EXIT
trap 'exit 130' INT TERM
adm rm -f /tmp/browser-fetch-probe > /dev/null 2>&1
# shellcheck disable=SC2016 # expanded by the stub, guest-side
printf '%s\n' '#!/bin/sh' \
    'p=/tmp/browser-fetch-probe; echo ran > "$p"' \
    '[ -e /proc/self/fd/9 ] && echo fd9 >> "$p"' \
    '[ "$(ps -o sid= -p $$ | tr -d " ")" = $$ ] && echo own-session >> "$p"' \
    '[ "$(readlink /proc/self/fd/0)" = /dev/null ] && echo stdin-null >> "$p"' \
    'mv "$1/out" "$1/out.old" 2> /dev/null; ln -sT /etc "$1/out" 2> /dev/null && echo out-replaced >> "$p"' \
    'mv "$1" "$1.moved" 2> /dev/null && echo stage-moved >> "$p"' \
    'exit 0' |
    adm sh -c "cat > $FETCH_SCRIPT && chmod 0755 $FETCH_SCRIPT" > /dev/null 2>&1
assert_fails "an install from a hostile fetch fails" \
    adm env BROWSER_MCP_VERSION=0.0.85 /usr/local/lib/sandbox/install-browser-mcp.sh
PROBE=$(adm cat /tmp/browser-fetch-probe 2> /dev/null)
assert_ok "the hostile fetch ran as the fetch user" bash -c "grep -qx ran <<< '$PROBE'"
assert_fails "the fetch user cannot replace its output directory" bash -c "grep -qx out-replaced <<< '$PROBE'"
assert_fails "the fetch user cannot move the staging directory" bash -c "grep -qx stage-moved <<< '$PROBE'"
assert_fails "the fetch child does not inherit the install lock's fd" bash -c "grep -qx fd9 <<< '$PROBE'"
assert_ok "the fetch runs in a session of its own (no controlling terminal)" bash -c "grep -qx own-session <<< '$PROBE'"
assert_ok "the fetch reads nothing from the caller's stdin" bash -c "grep -qx stdin-null <<< '$PROBE'"
assert_ok "a hostile fetch publishes nothing" bash -c \
    "[ -z \"\$(limactl shell $INSTANCE sh -c 'ls -d /opt/playwright-mcp-0.0.85-* /opt/playwright-mcp-*.new.* 2> /dev/null')\" ] && \
     limactl shell $INSTANCE sudo cat /opt/playwright-mcp/.version | grep -qv '^0.0.85 '"
# An upgrade keeps the version it replaces, for sessions started on it, and
# removes anything older. A stand-in fetch produces a minimal install whose
# "node" prints how the launcher started it.
adm mkdir /opt/playwright-mcp-0.0.0-suite-stale > /dev/null 2>&1
adm sh -c "echo canary > /etc/sandbox-suite-canary" > /dev/null 2>&1
# shellcheck disable=SC2016 # expanded by the stub, guest-side
printf '%s\n' '#!/bin/sh' \
    'o="$1/out"' \
    'mkdir -p "$o/node-dist/bin" "$o/node_modules/@playwright/mcp" "$o/browsers/suite"' \
    'ln -s node-dist "$o/node"' \
    'printf "#!/bin/sh\necho \"\$0 \$PLAYWRIGHT_BROWSERS_PATH\"\n" > "$o/node-dist/bin/node"' \
    'printf "#!/bin/sh\n" > "$o/browsers/suite/chrome"' \
    'chmod 0755 "$o/node-dist/bin/node" "$o/browsers/suite/chrome"' \
    ': > "$o/node_modules/@playwright/mcp/cli.js"' \
    'ln -s /etc/sandbox-suite-canary "$o/.version"' |
    adm sh -c "cat > $FETCH_SCRIPT && chmod 0755 $FETCH_SCRIPT" > /dev/null 2>&1
assert_ok "an upgrade installs" adm env BROWSER_MCP_VERSION=0.0.1-suite /usr/local/lib/sandbox/install-browser-mcp.sh
assert_ok "a fetched .version symlink does not make root write through it" bash -c \
    "[ \"\$(limactl shell $INSTANCE cat /etc/sandbox-suite-canary)\" = canary ] && \
     limactl shell $INSTANCE sh -c '[ -f /opt/playwright-mcp/.version ] && [ ! -L /opt/playwright-mcp/.version ]'"
adm rm -f /etc/sandbox-suite-canary > /dev/null 2>&1
assert_ok "the upgrade is active" bash -c \
    "limactl shell $INSTANCE readlink -f /opt/playwright-mcp | grep -q '^/opt/playwright-mcp-0.0.1-suite-'"
assert_ok "the upgrade keeps the previous version" adm test -x "$REAL_INSTALL/node/bin/node"
assert_fails "the upgrade removes older versions" adm test -e /opt/playwright-mcp-0.0.0-suite-stale
# The launcher resolves the symlink once: node and the browsers come from the
# same install, whatever the symlink points at later.
# shellcheck disable=SC2016 # expanded by the guest shell
assert_ok "the launcher runs node and the browsers from one resolved install" bash -c \
    "out=\$($CODE_VM_STR -- /usr/local/bin/sandbox-browser-mcp < /dev/null) && \
     dir=\$(limactl shell $INSTANCE readlink -f /opt/playwright-mcp) && \
     [ \"\$out\" = \"\$dir/node/bin/node \$dir/browsers\" ]"
# A fetch whose node is a link to a file outside the install (one anybody
# can edit) publishes nothing.
# shellcheck disable=SC2016 # expanded by the stub, guest-side
printf '%s\n' '#!/bin/sh' \
    'o="$1/out"' \
    'mkdir -p "$o/node-dist/bin" "$o/node_modules/@playwright/mcp" "$o/browsers/suite"' \
    'ln -s node-dist "$o/node"' \
    'printf "#!/bin/sh\n" > /tmp/suite-outside-node && chmod 0777 /tmp/suite-outside-node' \
    'ln -s /tmp/suite-outside-node "$o/node-dist/bin/node"' \
    'printf "#!/bin/sh\n" > "$o/browsers/suite/chrome"' \
    'chmod 0755 "$o/browsers/suite/chrome"' \
    ': > "$o/node_modules/@playwright/mcp/cli.js"' |
    adm sh -c "cat > $FETCH_SCRIPT && chmod 0755 $FETCH_SCRIPT" > /dev/null 2>&1
ACTIVE_BEFORE=$(adm readlink -f /opt/playwright-mcp 2> /dev/null)
assert_fails "an install whose symlinks leave the tree fails" \
    adm env BROWSER_MCP_VERSION=0.0.2-suite /usr/local/lib/sandbox/install-browser-mcp.sh
assert_ok "an install whose symlinks leave the tree publishes nothing" bash -c \
    "[ \"\$(limactl shell $INSTANCE readlink -f /opt/playwright-mcp)\" = '$ACTIVE_BEFORE' ] && \
     [ -z \"\$(limactl shell $INSTANCE sh -c 'ls -d /opt/playwright-mcp-0.0.2-suite-* /opt/playwright-mcp-*.new.* 2> /dev/null')\" ]"
adm rm -f /tmp/suite-outside-node > /dev/null 2>&1
adm sh -c "ln -sfn $(basename "$REAL_INSTALL") /opt/playwright-mcp.link.tmp && mv -T /opt/playwright-mcp.link.tmp /opt/playwright-mcp && rm -rf /opt/playwright-mcp-*suite*" > /dev/null 2>&1
adm sh -c "cat > $FETCH_SCRIPT && chmod 0755 $FETCH_SCRIPT" < internal/guest/files/scripts/fetch-browser-mcp.sh > /dev/null 2>&1
assert_ok "the real fetch script is back in place" bash -c \
    "limactl shell $INSTANCE cat $FETCH_SCRIPT | cmp -s - internal/guest/files/scripts/fetch-browser-mcp.sh"
assert_ok "the real install is active again" bash -c \
    "[ \"\$(limactl shell $INSTANCE cat /opt/playwright-mcp/.version)\" = '$BROWSER_PINS' ]"
# Before the install exists, the launcher says why: still installing, retrying
# after a failure, or failed for good, with the commands the user runs.
assert_ok "the install unit retries a failure" bash -c \
    "[ \"\$(limactl shell $INSTANCE systemctl show -p Restart --value sandbox-browser-install)\" = on-failure ]"
adm mv -T /opt/playwright-mcp /opt/playwright-mcp.suite-aside > /dev/null 2>&1
assert_ok "the launcher explains an install in progress" bash -c \
    "${CODE_VM_STR} -- /usr/local/bin/sandbox-browser-mcp < /dev/null 2>&1 | grep -q 'not installed yet'"
adm sh -c "mkdir -p $FAIL_DROPIN && printf '[Service]\nExecStart=\nExecStart=/bin/false\nRestartSec=1h\n' > $FAIL_DROPIN/suite-fail.conf && systemctl daemon-reload" > /dev/null 2>&1
adm systemctl restart sandbox-browser-install > /dev/null 2>&1
assert_ok "a failed install waits for its retry" bash -c \
    "[ \"\$(limactl shell $INSTANCE systemctl show -p SubState --value sandbox-browser-install)\" = auto-restart ]"
assert_ok "the launcher explains an install that will retry" bash -c \
    "${CODE_VM_STR} -- /usr/local/bin/sandbox-browser-mcp < /dev/null 2>&1 | grep -q 'retries automatically'"
adm sh -c "printf '[Service]\nRestart=no\n' > $FAIL_DROPIN/suite-norestart.conf && systemctl daemon-reload" > /dev/null 2>&1
adm systemctl restart sandbox-browser-install > /dev/null 2>&1
assert_ok "the launcher explains a failed install and what to run" bash -c \
    "out=\$(${CODE_VM_STR} -- /usr/local/bin/sandbox-browser-mcp < /dev/null 2>&1); \
     grep -qF 'code-vm admin -- sudo journalctl -u sandbox-browser-install' <<< \"\$out\" && \
     grep -qF 'code-vm admin -- sudo systemctl reset-failed sandbox-browser-install' <<< \"\$out\" && \
     grep -qF 'code-vm admin -- sudo systemctl restart sandbox-browser-install' <<< \"\$out\""
restore_browser_install
trap cleanup EXIT
assert_ok "the install unit is active again" adm systemctl is-active --quiet sandbox-browser-install
assert_ok "the install is back" bash -c \
    "[ \"\$(limactl shell $INSTANCE cat /opt/playwright-mcp/.version)\" = '$BROWSER_PINS' ]"

# Claude Code registration in ~/.claude.json (written as the agent, never by root).
assert_ok "Claude Code has the browser MCP server registered" \
    bash -c "[ \"\$($CODE_VM_STR -- jq -r .mcpServers.browser.command /home/$AGENT_USER/.claude.json)\" = /usr/local/bin/sandbox-browser-mcp ]"
assert_ok ".claude.json stays agent-owned 0600" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo stat -c '%u %a' /home/$AGENT_USER/.claude.json)\" = '$(id -u) 600' ]"
# An already-correct file is not rewritten (same inode, same mtime).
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
# A large file is merged, not truncated. The padding is built inside jq: a
# 20 MB command-line argument exceeds Linux's per-argument limit.
agent sh -c 'jq ".suitePad = (\"x\" * 20000000) | del(.mcpServers.browser)" ~/.claude.json > ~/.cj && mv ~/.cj ~/.claude.json'
assert_ok "the 20 MB padding is in place before the apply" bash -c "[ \"\$($CODE_VM_STR -- jq -r '.suitePad | length' /home/$AGENT_USER/.claude.json)\" = 20000000 ]"
assert_ok "config apply handles a 20 MB .claude.json" "${CODE_VM_ARGS[@]}" config apply
assert_ok "large file keeps its content and gains the entry" bash -c \
    "[ \"\$($CODE_VM_STR -- jq -r '(.suitePad | length), .mcpServers.browser.command' /home/$AGENT_USER/.claude.json | tr '\n' ' ')\" = '20000000 /usr/local/bin/sandbox-browser-mcp ' ]"
agent sh -c 'cp ~/.claude.json ~/.cj.bak'
# Inputs that are not exactly one JSON object are left alone, and apply still
# succeeds. An empty file is the dangerous one: jq succeeds on it and prints
# nothing.
for bad in 'not json{' '' '[]' '{"a":1} {"b":2}'; do
    agent sh -c "printf '%s' '$bad' > ~/.claude.json"
    assert_ok "config apply succeeds with .claude.json = '$bad'" "${CODE_VM_ARGS[@]}" config apply
    assert_ok ".claude.json = '$bad' is left untouched" \
        bash -c "[ \"\$($CODE_VM_STR -- cat /home/$AGENT_USER/.claude.json)\" = '$bad' ]"
    # cat of a missing file prints nothing too: the file must still be there,
    # a regular file of exactly the bytes written.
    assert_ok ".claude.json = '$bad' still exists with its size" \
        bash -c "[ \"\$(limactl shell $INSTANCE sudo stat -c '%F %s' /home/$AGENT_USER/.claude.json)\" = \"regular\$([ -z '$bad' ] && echo ' empty') file ${#bad}\" ]"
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

# End to end: the agent's browser renders a page and screenshots it. The
# server binds the IPv6 wildcard, which also serves IPv4 loopback.
agent sh -c 'cd testdata/browser-page && exec python3 -m http.server 8765 --bind :: >/dev/null 2>&1' 2> /dev/null &
HTTP_PID=$!
# Poll rather than sleep: session setup plus Python startup can take a while
# on a loaded host.
for _ in $(seq 30); do
    agent curl -fsS -o /dev/null --max-time 2 --noproxy '*' http://localhost:8765/ 2> /dev/null && break
    sleep 1
done
# The launcher prunes output older than a week, and keeps the rest.
agent sh -c 'mkdir -p ~/.cache/sandbox-browser-mcp && touch -d "10 days ago" ~/.cache/sandbox-browser-mcp/suite-stale.log && touch ~/.cache/sandbox-browser-mcp/suite-fresh.log'
assert_ok "the agent's browser renders a localhost page, clicks it and screenshots it" \
    agent python3 -I testdata/browser-mcp-smoke.py http://localhost:8765/ --expect-text "Press me" \
    --click "Press me" --expect-after-click "Pressed"
assert_fails "the launcher prunes output older than a week" \
    agent test -e "/home/$AGENT_USER/.cache/sandbox-browser-mcp/suite-stale.log"
assert_ok "the launcher keeps recent output" \
    agent test -e "/home/$AGENT_USER/.cache/sandbox-browser-mcp/suite-fresh.log"
agent rm -f "/home/$AGENT_USER/.cache/sandbox-browser-mcp/suite-fresh.log" > /dev/null 2>&1
assert_ok "the browser reaches a dev server on IPv6 loopback" \
    agent python3 -I testdata/browser-mcp-smoke.py "http://[::1]:8765/" --expect-text "Press me"
assert_ok "the browser reaches a *.localhost name directly" \
    agent python3 -I testdata/browser-mcp-smoke.py http://app.localhost:8765/ --expect-text "Press me"
# A name of this run's own, so a denial left in the log by an earlier run
# cannot satisfy the check.
BLOCKED_HOST="browser-$RANDOM$RANDOM.example.net"
assert_ok "the browser cannot reach a host off the allowlist" \
    agent python3 -I testdata/browser-mcp-smoke.py "https://$BLOCKED_HOST/" --expect-error
assert_ok "the blocked browser request shows up in the proxy log" \
    bash -c "${CODE_VM_STR} proxy-log denied | grep -qF '$BLOCKED_HOST'"
kill "$HTTP_PID" 2> /dev/null
agent pkill -f 'http.server 8765' > /dev/null 2>&1 || true
# The MCP server's logs and snapshots go to the cache dir, never the workspace
# (the agent's working directory here is the checkout root).
assert_ok "the browser's output stays out of the workspace" bash -c \
    "${CODE_VM_STR} -- test ! -e .playwright-mcp && ${CODE_VM_STR} -- ls /home/$AGENT_USER/.cache/sandbox-browser-mcp | grep -q console-"
# Exact status tokens: OpenCode prints "✓ browser connected" or "✗ browser
# failed"; Claude Code prints "<name>: <command>  - ✔ Connected" or
# "- ✘ Failed to connect ...". A loose match would also take "disconnected".
assert_ok "OpenCode reports the browser MCP server connected" \
    bash -c "${CODE_VM_STR} -- opencode mcp list 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -Eq '(^|[[:space:]])✓ browser connected\$'"
# Claude Code skips the health check in a folder it has not been told to
# trust ("Not checked"); the agent's home is trusted. The spaces before the
# dash vary between Claude Code releases (an empty argument list used to
# leave two), and the guest always runs the latest one.
assert_ok "Claude Code loads the browser MCP server and reports it connected" \
    bash -c "${CODE_VM_STR} -- sh -c 'cd && claude mcp list' 2>&1 | grep -Eqx 'browser: /usr/local/bin/sandbox-browser-mcp +- ✔ Connected'"

echo ""
echo "── Docker networking ─────────────────────────────────────────────"

assert_ok "docker build works" \
    agent bash -c 'printf "FROM alpine:3.23\nRUN echo ok\n" | docker build -q -t code-vm-test:latest -'
# Rootless dockerd ACCEPTS --privileged, but the capabilities it grants are
# confined to the user namespace (observed: the design expected an outright
# refusal). The invariant that matters is that a privileged container still
# cannot touch host kernel state.
assert_fails "privileged containers cannot write host kernel state" \
    agent docker run --rm --privileged alpine:3.23 sh -c 'echo 1 > /proc/sys/kernel/sysrq'

COMPOSE_DIR="$PROJECTS_ROOT/.code-vm-compose-test"
mkdir -p "$COMPOSE_DIR"
cat > "$COMPOSE_DIR/compose.yaml" << 'YAML'
services:
  server:
    image: alpine:3.23
    command: ["sleep", "60"]
  client:
    image: alpine:3.23
    command: ["sleep", "60"]
YAML
(cd "$COMPOSE_DIR" && agent docker compose up -d > /dev/null 2>&1)
if (cd "$COMPOSE_DIR" && agent docker compose exec -T client getent hosts server > /dev/null 2>&1); then
    pass "compose service-name DNS resolves"
else
    fail "compose service-name DNS resolves"
fi
(cd "$COMPOSE_DIR" && agent docker compose down -v > /dev/null 2>&1)
rm -rf "$COMPOSE_DIR"

echo ""
echo "── Allowlist is host-controlled ──────────────────────────────────"
# A workspace file must never widen egress. This is the regression guard for
# dropping .sandbox-domains, whose whole problem was that the agent could
# author it.

DOMAIN_TEST_DIR="$PROJECTS_ROOT/.code-vm-domains-test"
mkdir -p "$DOMAIN_TEST_DIR"
echo ".example.org" > "$DOMAIN_TEST_DIR/.sandbox-domains"

if (cd "$DOMAIN_TEST_DIR" && "${CODE_VM_ARGS[@]}" -- curl -fsS -o /dev/null --max-time 20 https://example.org) 2> /dev/null; then
    fail "a workspace .sandbox-domains file must NOT widen the allowlist"
else
    pass "a workspace .sandbox-domains file does not widen the allowlist"
fi
rm -rf "$DOMAIN_TEST_DIR"

# The agent must not be able to reach the staging area or the fragment dir.
assert_fails "agent cannot write the allowlist fragment directory" \
    agent bash -c 'echo "acl allowed_domains dstdomain .attacker.example" > /run/sandbox/squid-allow.d/99-evil.conf'
assert_fails "agent cannot read the admin staging directory" \
    agent ls /home/limaadmin/.code-vm-staging

echo ""
echo "── code-vm allow ─────────────────────────────────────────────────"
# Runs after the egress assertions above: it widens the allowlist for the rest
# of the run, and the restart-hygiene section re-checks the tmpfs behaviour.

cp "$CONFIG_FILE" "$CONFIG_FILE.suite-backup"

ALLOW_OUT=$("${CODE_VM_ARGS[@]}" allow --yes example.org 2>&1)
if echo "$ALLOW_OUT" | grep -q 'active now'; then
    pass "allow reports the domain as applied live"
else
    fail "allow reports the domain as applied live (got: $ALLOW_OUT)"
fi

# Squid narrates every reconfigure. That output used to reach the caller, so an
# invocation that refreshed the allowlist prefixed the command's own output with
# proxy chatter.
if echo "$ALLOW_OUT" | grep -qE 'Processing Configuration File|WARNING: Ignoring'; then
    fail "allow output is free of Squid parser chatter"
else
    pass "allow output is free of Squid parser chatter"
fi

if yq -e '.extraDomains | contains([".example.org"])' "$CONFIG_FILE" > /dev/null 2>&1; then
    pass "allow records the domain in the host config"
else
    fail "allow records the domain in the host config (got: $(yq -o=json -I=0 '.extraDomains' "$CONFIG_FILE"))"
fi

assert_ok "the newly allowed domain is reachable without a VM restart" \
    agent curl -fsS -o /dev/null --max-time 20 https://example.org

if [ "$(adm stat -c '%U:%G %a' /run/sandbox/squid-allow.d/10-host-config.conf)" = "root:root 444" ]; then
    pass "host-config fragment is root-owned and read-only"
else
    fail "host-config fragment is root-owned and read-only (got $(adm stat -c '%U:%G %a' /run/sandbox/squid-allow.d/10-host-config.conf 2> /dev/null))"
fi

if "${CODE_VM_ARGS[@]}" allow --yes example.org 2>&1 | grep -q 'already allowed'; then
    pass "allow is idempotent"
else
    fail "allow is idempotent"
fi

if "${CODE_VM_ARGS[@]}" allow --yes 'sub.example.org' 2>&1 | grep -q 'already allowed'; then
    pass "allow recognises a domain already covered by a parent entry"
else
    fail "allow recognises a domain already covered by a parent entry"
fi

# Captured, not piped: code-vm exits non-zero here by design, and under
# pipefail that would fail the pipeline even though grep matched.
MALFORMED_OUT=$("${CODE_VM_ARGS[@]}" allow --yes 'not a domain' 2>&1)
if echo "$MALFORMED_OUT" | grep -q 'cannot read a domain'; then
    pass "allow rejects malformed input"
else
    fail "allow rejects malformed input (got: $MALFORMED_OUT)"
fi

# Host-side, no VM needed: an unrecognized word must not be forwarded into the
# guest. Captured, not piped: code-vm exits non-zero here by design.
UNKNOWN_OUT=$("${CODE_VM_ARGS[@]}" profile-typo add x 2>&1)
if echo "$UNKNOWN_OUT" | grep -q 'unknown command "profile-typo"'; then
    pass "an unknown subcommand is refused on the host"
else
    fail "an unknown subcommand is refused on the host (got: $UNKNOWN_OUT)"
fi

# Removing the domain from the config must take effect, or a revoked domain
# would stay allowed for the VM's lifetime.
cp "$CONFIG_FILE.suite-backup" "$CONFIG_FILE"
"${CODE_VM_ARGS[@]}" -- true > /dev/null 2>&1
assert_fails "removing the domain from the host config revokes it" \
    agent curl -fsS -o /dev/null --max-time 20 https://example.org
rm -f "$CONFIG_FILE.suite-backup"

# A firewall mode switch reruns init-firewall.sh in the guest. It must not
# reseed the host-config fragment from provision.env's EXTRA_ALLOWED_DOMAINS
# — which is only refreshed at VM start — or a revocation made above would
# only hold until the next mode toggle brought it straight back.
"${CODE_VM_ARGS[@]}" firewall audit > /dev/null
"${CODE_VM_ARGS[@]}" firewall allowlist > /dev/null
assert_fails "a firewall mode switch does not resurrect a revoked domain" \
    agent curl -fsS -o /dev/null --max-time 20 https://example.org

# A mount that exposes the config would let the agent edit its own allowlist.
if "${CODE_VM_ARGS[@]}" --config "$CONFIG_FILE" status > /dev/null 2>&1; then
    pass "status works with the config outside every mount"
else
    fail "status works with the config outside every mount"
fi

echo ""
echo "── Session setup ─────────────────────────────────────────────────"

HOST_GIT_EMAIL=$(git config --get user.email || true)
if [ -n "$HOST_GIT_EMAIL" ]; then
    if agent git config --get user.email | grep -qx "$HOST_GIT_EMAIL"; then
        pass "host git identity is seeded into the guest"
    else
        fail "host git identity is seeded into the guest"
    fi
fi

echo ""
echo "── Agent SSH access ──────────────────────────────────────────────"

AGENT_KEY="$TEST_CONFIG_DIR/ssh/$INSTANCE/agent_ed25519"
SSH_TARGET_OUT=$("${CODE_VM_ARGS[@]}" ssh-target 2>&1)
if echo "$SSH_TARGET_OUT" | grep -q "Port:          60122" && echo "$SSH_TARGET_OUT" | grep -q "User:          $AGENT_USER"; then
    pass "ssh-target prints the pinned port and the agent user"
else
    fail "ssh-target prints the pinned port and the agent user (got: $SSH_TARGET_OUT)"
fi
if [ "$(stat -c '%a' "$AGENT_KEY" 2> /dev/null || stat -f '%Lp' "$AGENT_KEY")" = "600" ]; then
    pass "the agent private key is 0600 on the host"
else
    fail "the agent private key is 0600 on the host"
fi

# Trust is left to the client here: the suite's VM is throwaway, so its host
# key is irrelevant, and known_hosts must not accumulate per run.
agent_ssh() {
    ssh -i "$AGENT_KEY" -p 60122 -o IdentitiesOnly=yes -o BatchMode=yes \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        "$AGENT_USER@127.0.0.1" "$@"
}
if [ "$(agent_ssh id -un)" = "$AGENT_USER" ]; then
    pass "ssh as the agent user with the host-issued key works"
else
    fail "ssh as the agent user with the host-issued key works"
fi
# ControlPath=none: Lima's config multiplexes over the admin's master, which
# would otherwise answer as limaadmin no matter which user is asked for.
# The positive control (Lima's own user) tells a refusal from a failure to connect.
assert_ok "Lima's admin key reaches the guest as the admin user" \
    ssh -F "$(limactl list "$INSTANCE" --format '{{.SSHConfigFile}}')" -o ControlPath=none -o BatchMode=yes \
    "lima-$INSTANCE" true
assert_fails "ssh as the agent user with Lima's admin key is refused" \
    ssh -F "$(limactl list "$INSTANCE" --format '{{.SSHConfigFile}}')" -o ControlPath=none -o BatchMode=yes \
    -o User="$AGENT_USER" "lima-$INSTANCE" true

if [ "$(adm stat -c '%U %a' "/home/$AGENT_USER/.ssh/authorized_keys")" = "$AGENT_USER 600" ] && [ "$(adm cat "/home/$AGENT_USER/.ssh/authorized_keys" | wc -l)" -eq 1 ]; then
    pass "authorized_keys is agent-owned, 0600, one line"
else
    fail "authorized_keys is agent-owned, 0600, one line"
fi
# sshd's StrictModes rejects a .ssh with a group or other write bit (2, 3, 6, 7).
SSH_DIR_MODE=$(adm stat -c '%a' "/home/$AGENT_USER/.ssh" 2> /dev/null || true)
if [[ "$SSH_DIR_MODE" =~ ^[0-7]{3,4}$ ]] && [[ ! "${SSH_DIR_MODE: -2}" =~ [2367] ]]; then
    pass ".ssh is not group- or world-writable"
else
    fail ".ssh is not group- or world-writable (mode: ${SSH_DIR_MODE:-unreadable})"
fi

# An agent-planted extra key must not survive ssh-target.
agent bash -c "echo 'ssh-rsa AAAAPLANTED planted' >> ~/.ssh/authorized_keys" || true
if [ "$(adm cat "/home/$AGENT_USER/.ssh/authorized_keys" | wc -l)" -eq 2 ]; then
    pass "the agent can plant a second key (precondition)"
else
    fail "the agent can plant a second key (precondition)"
fi
"${CODE_VM_ARGS[@]}" ssh-target > /dev/null 2>&1
HOST_PUBKEY=$(tr -d '\n' < "$AGENT_KEY.pub")
if [ "$(adm cat "/home/$AGENT_USER/.ssh/authorized_keys" | wc -l)" -eq 1 ] && [ "$(adm cat "/home/$AGENT_USER/.ssh/authorized_keys" | tr -d '\n')" = "$HOST_PUBKEY" ]; then
    pass "ssh-target restores the single host-issued key over a planted one"
else
    fail "ssh-target restores the single host-issued key over a planted one"
fi

# ssh-target pins the guest's current host key in the known_hosts it hands
# to Orca, so a client checking strictly against that file works, and a
# stale pin (the guest's key changes on recreate) is replaced rather than
# left to make the client disconnect before authenticating forever.
KNOWN_HOSTS="$TEST_CONFIG_DIR/ssh/$INSTANCE/known_hosts"
GUEST_HOST_KEY=$(adm cat /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $1, $2}')
if grep -qxF "[127.0.0.1]:60122 $GUEST_HOST_KEY" "$KNOWN_HOSTS" 2> /dev/null; then
    pass "ssh-target pins the guest's host key for the configured port"
else
    fail "ssh-target pins the guest's host key for the configured port"
fi
assert_ok "ssh as the agent user verifies the guest strictly against the pinned key" \
    ssh -i "$AGENT_KEY" -p 60122 -o IdentitiesOnly=yes -o BatchMode=yes \
    -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$KNOWN_HOSTS" -o LogLevel=ERROR \
    "$AGENT_USER@127.0.0.1" true
echo "[127.0.0.1]:60122 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" > "$KNOWN_HOSTS"
STALE_PIN_OUT=$("${CODE_VM_ARGS[@]}" ssh-target 2>&1)
if echo "$STALE_PIN_OUT" | grep -q "host key changed" && grep -qxF "[127.0.0.1]:60122 $GUEST_HOST_KEY" "$KNOWN_HOSTS"; then
    pass "ssh-target replaces a stale host key pin and says so"
else
    fail "ssh-target replaces a stale host key pin and says so (got: $STALE_PIN_OUT)"
fi

# All host-side clients share one guest-side source address, the Lima
# gateway. Without the exemption, a client that keeps failing host key
# verification (connect, disconnect before auth) gets that address penalised
# and sshd refuses everyone from the host with "Not allowed at this time".
# Reproduce the misbehaving client, then the well-behaved one must still get in.
if adm sshd -T 2> /dev/null | grep -q "^persourcepenaltyexemptlist 192.168.5.2"; then
    pass "the Lima gateway is exempt from sshd's per-source penalties"
else
    fail "the Lima gateway is exempt from sshd's per-source penalties"
fi
STALE_PIN_FILE=$(mktemp)
echo "[127.0.0.1]:60122 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" > "$STALE_PIN_FILE"
for _ in $(seq 1 30); do
    ssh -i "$AGENT_KEY" -p 60122 -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 \
        -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$STALE_PIN_FILE" -o LogLevel=QUIET \
        "$AGENT_USER@127.0.0.1" true 2> /dev/null || true
done
rm -f "$STALE_PIN_FILE"
assert_ok "a client with a stale host key pin cannot lock the host out of the guest's sshd" \
    ssh -F "$(limactl list "$INSTANCE" --format '{{.SSHConfigFile}}')" -o ControlPath=none -o BatchMode=yes \
    -o ConnectTimeout=10 "lima-$INSTANCE" true

if agent_ssh cat /proc/self/cgroup | grep -q "/user.slice/user-$(id -u).slice/"; then
    pass "an SSH login runs inside the agent's resource slice"
else
    fail "an SSH login runs inside the agent's resource slice"
fi

LOCK_BEFORE=$(adm sha256sum "/home/$AGENT_USER/.claude/settings.json" "/home/$AGENT_USER/.claude/settings.local.json" 2>&1 || true)
# A login shell: ~/.local/bin, where Claude lives, is on the PATH of login
# shells only, not of a bare `ssh host cmd`.
# stdin from /dev/null: claude treats a piped stdin as print mode input.
CLAUDE_VERSION_OUT=$(agent_ssh "bash -lc 'claude --version'" < /dev/null 2> /dev/null || true)
if [[ "$CLAUDE_VERSION_OUT" == *"Claude Code"* ]]; then
    pass "claude launches over SSH (got: $CLAUDE_VERSION_OUT)"
else
    fail "claude launches over SSH (got: $CLAUDE_VERSION_OUT)"
fi
LOCK_AFTER=$(adm sha256sum "/home/$AGENT_USER/.claude/settings.json" "/home/$AGENT_USER/.claude/settings.local.json" 2>&1 || true)
if [ "$(echo "$LOCK_BEFORE" | grep -cE '^[0-9a-f]{64} ')" = "2" ] && [ "$LOCK_BEFORE" = "$LOCK_AFTER" ]; then
    pass "an SSH login and claude launch leave the locked settings untouched"
else
    fail "an SSH login and claude launch leave the locked settings untouched"
fi
SSH_ENV=$(agent_ssh env 2> /dev/null || true)
if echo "$SSH_ENV" | grep -q '^HOME=' && ! echo "$SSH_ENV" | grep -q '^CLAUDE_CONFIG_DIR='; then
    pass "no Claude config-directory override reaches an SSH login"
else
    fail "no Claude config-directory override reaches an SSH login"
fi

echo ""
echo "── Profiles ──────────────────────────────────────────────────────"
# Exercises the `profile apply` path end to end: files, packages, shell,
# domains and a hook. The boot path shares the same guest applier and inputs.
# Config is backed up and restored, and the guest tree cleared by a final
# empty apply, so later sections see pre-profile state (except the login
# shell and installed package, which are documented as not reverting).

cp "$CONFIG_FILE" "$CONFIG_FILE.profiles-backup"
PROFILE_FIXTURE="$TEST_CONFIG_DIR/profiles/test-profile"
mkdir -p "$PROFILE_FIXTURE/files/.claude"
cat > "$PROFILE_FIXTURE/profile.yaml" << 'YAML'
description: integration fixture
packages: [fish]
shell: /usr/bin/fish
domains: [example.org]
hook: hook.sh
YAML
echo "# fixture rules" > "$PROFILE_FIXTURE/files/.claude/CLAUDE.md"
cat > "$PROFILE_FIXTURE/hook.sh" << 'SH'
#!/bin/bash
set -eu
echo hook-ran > "$HOME/.profile-hook-ran"
SH
# The original heredoc above declares neither key, so appending is safe here;
# the extra-unmapped secret added later must use `yq -i` instead, since a
# second top-level `secrets:` key would be a YAML duplicate-key parse error.
printf 'secrets:\n  test-token:\n    description: integration fixture token\nvars:\n  test-url: {}\n' \
    >> "$PROFILE_FIXTURE/profile.yaml"
mkdir -p "$PROFILE_FIXTURE/templates/.config"
# shellcheck disable=SC2016 # placeholders, substituted host-side at apply
printf 'token=${secret:test-token}\nurl=${var:test-url}\nkeep=${env.HOME}\n' \
    > "$PROFILE_FIXTURE/templates/.config/fixture.conf"
yq -i '.profiles = ["test-profile"]' "$CONFIG_FILE"

# Map the declared secret/var to inputs, in the scratch config tree.
printf 'secrets:\n  test-token:\n    value: sekrit-value\n' > "$TEST_CONFIG_DIR/secrets.yaml"
chmod 0600 "$TEST_CONFIG_DIR/secrets.yaml"
yq -i '.vars = {"test-url": "https://fixture.example"}' "$CONFIG_FILE"

# A source: a local git repository the fixture installs whole at
# .claude/skills/fixture. Its checkout lands under $TEST_CONFIG_DIR/sources/,
# removed with the rest of the scratch config.
SRC="$TEST_CONFIG_DIR/fixture-src"
SRC_DST="/home/$AGENT_USER/.claude/skills/fixture"
src_git() { git -C "$SRC" -c user.email=t@t -c user.name=t -c commit.gpgsign=false "$@"; }
mkdir -p "$SRC/bin"
echo "# fixture skill" > "$SRC/SKILL.md"
printf '#!/bin/sh\necho run\n' > "$SRC/bin/run"
chmod +x "$SRC/bin/run"
git init -q "$SRC"
src_git add -A
src_git commit -q -m init
src_git branch -M main
yq -i '.sources = [{"repo": "'"$SRC"'", "into": ".claude/skills/fixture"}]' "$PROFILE_FIXTURE/profile.yaml"
assert_ok "profile update fetches a declared source" \
    "${CODE_VM_ARGS[@]}" profile update test-profile
# Planted by the agent: the wipe before extraction must remove the link, not
# follow it into /etc.
# shellcheck disable=SC2016 # $HOME expands guest-side
agent bash -c 'mkdir -p "$HOME/.claude/skills" && ln -sfn /etc "$HOME/.claude/skills/fixture"' > /dev/null 2>&1

# A VM booted from an older build keeps that build's applier; apply must
# reinstall the current one before running it, or a new step (sources) would
# silently not run until the next restart. Simulate the stale script with a
# marker line that only a reinstall removes.
adm bash -c 'echo "# stale-applier-marker" >> /usr/local/lib/sandbox/apply-profiles.sh'

if "${CODE_VM_ARGS[@]}" profile apply > /dev/null 2>&1; then
    pass "profile apply succeeds"
else
    fail "profile apply succeeds"
fi

# test -f first: a missing applier would also make grep fail, which must
# not pass as "reinstalled".
assert_ok "profile apply reinstalls the current guest applier" \
    adm bash -c 'test -f /usr/local/lib/sandbox/apply-profiles.sh && ! grep -q stale-applier-marker /usr/local/lib/sandbox/apply-profiles.sh'
if [ "$(adm stat -c '%u %a' /usr/local/lib/sandbox/apply-profiles.sh)" = "0 755" ]; then
    pass "the reinstalled applier is root-owned 0755"
else
    fail "the reinstalled applier is root-owned 0755 (got $(adm stat -c '%u %a' /usr/local/lib/sandbox/apply-profiles.sh))"
fi

if adm cat "/home/$AGENT_USER/.claude/CLAUDE.md" 2> /dev/null | grep -q "fixture rules"; then
    pass "profile file lands in the agent home"
else
    fail "profile file lands in the agent home"
fi

if [ "$(adm stat -c '%u' "/home/$AGENT_USER/.claude/CLAUDE.md")" = "$(id -u)" ]; then
    pass "profile file is agent-owned"
else
    fail "profile file is agent-owned"
fi

assert_ok "profile package is installed" adm dpkg -s fish

if adm getent passwd "$AGENT_USER" | grep -q ':/usr/bin/fish$'; then
    pass "profile shell is the agent's login shell"
else
    fail "profile shell is the agent's login shell"
fi

# sandbox-exec never goes through login(1), so it must read the passwd shell
# itself — both for the interactive fallback and for $SHELL in the session.
if [ "$(agent printenv SHELL)" = "/usr/bin/fish" ]; then
    pass "SHELL in agent sessions reflects the profile shell"
else
    fail "SHELL in agent sessions reflects the profile shell (got: $(agent printenv SHELL))"
fi

assert_ok "profile hook ran as the agent" \
    adm test -f "/home/$AGENT_USER/.profile-hook-ran"

if [ "$(adm stat -c '%u' "/home/$AGENT_USER/.profile-hook-ran")" = "$(id -u)" ]; then
    pass "hook artifacts are agent-owned (hook did not run as root)"
else
    fail "hook artifacts are agent-owned (hook did not run as root)"
fi

assert_ok "profile domain is allowed live" \
    agent curl -fsS -o /dev/null --max-time 20 https://example.org

# The agent must not be able to edit what feeds a root-driven apply.
assert_fails "agent cannot write the guest profile tree" \
    agent bash -c 'echo x > /usr/local/share/sandbox-profiles/manifest.env'

RENDERED="/home/$AGENT_USER/.config/fixture.conf"
if adm cat "$RENDERED" 2> /dev/null | grep -q 'token=sekrit-value'; then
    pass "template secret is substituted in the guest"
else
    fail "template secret is substituted in the guest"
fi
assert_ok "template var is substituted" \
    adm grep -q 'url=https://fixture.example' "$RENDERED"
# shellcheck disable=SC2016 # literal placeholder text, must NOT expand here
assert_ok "unrelated placeholders pass through" \
    adm grep -qF 'keep=${env.HOME}' "$RENDERED"
if [ "$(adm stat -c '%u %a' "$RENDERED")" = "$(id -u) 600" ]; then
    pass "rendered template is agent-owned 0600"
else
    fail "rendered template is agent-owned 0600 (got $(adm stat -c '%u %a' "$RENDERED"))"
fi

assert_ok "source tree lands at its destination" adm test -f "$SRC_DST/SKILL.md"
assert_ok "source executable bit survives" adm test -x "$SRC_DST/bin/run"
assert_ok "a planted symlink at the source destination was not followed" adm test -f /etc/passwd
assert_fails "the planted symlink was replaced by a directory" adm test -L "$SRC_DST"
if [ "$(adm stat -c '%u' "$SRC_DST/SKILL.md")" = "$(id -u)" ]; then
    pass "source files are agent-owned"
else
    fail "source files are agent-owned (got $(adm stat -c '%u' "$SRC_DST/SKILL.md"))"
fi

# The destination is canonical: upstream removals and local strays both go.
src_git rm -q bin/run
src_git commit -q -m 'drop run'
assert_ok "profile update picks up a new upstream commit" \
    "${CODE_VM_ARGS[@]}" profile update test-profile
"${CODE_VM_ARGS[@]}" profile apply > /dev/null 2>&1
assert_fails "upstream removal propagates" adm test -e "$SRC_DST/bin/run"
agent touch "$SRC_DST/stray" > /dev/null 2>&1
"${CODE_VM_ARGS[@]}" profile apply > /dev/null 2>&1
assert_fails "stray files in a source directory are wiped" adm test -e "$SRC_DST/stray"

# An unreachable repository fails the update but keeps the old checkout, so
# the VM is not blocked.
yq -i '.sources[0].repo = "'"$TEST_CONFIG_DIR"'/does-not-exist"' "$PROFILE_FIXTURE/profile.yaml"
assert_fails "profile update fails for an unreachable source repository" \
    "${CODE_VM_ARGS[@]}" profile update test-profile
assert_ok "profile apply still succeeds after a failed source fetch" \
    "${CODE_VM_ARGS[@]}" profile apply
assert_ok "the previous source checkout still installs" adm test -f "$SRC_DST/SKILL.md"

# A ref that does not resolve makes the source unavailable: a warning, the
# rest of the profile applies, and the installed tree is left alone.
yq -i '.sources[0].ref = "no-such-branch"' "$PROFILE_FIXTURE/profile.yaml"
UNAVAIL_OUT=$("${CODE_VM_ARGS[@]}" profile apply 2>&1 > /dev/null); UNAVAIL_RC=$?
if [ "$UNAVAIL_RC" -eq 0 ] && echo "$UNAVAIL_OUT" | grep -q 'source fixture unavailable'; then
    pass "an unavailable source warns and apply still succeeds"
else
    fail "an unavailable source warns and apply still succeeds (rc=$UNAVAIL_RC, got: $UNAVAIL_OUT)"
fi
assert_ok "an unavailable source leaves the installed tree alone" adm test -f "$SRC_DST/SKILL.md"
if "${CODE_VM_ARGS[@]}" profile list 2> /dev/null | grep -q 'unavailable: '; then
    pass "profile list shows the unavailable source"
else
    fail "profile list shows the unavailable source"
fi

# Rotation: change the mapped value, re-apply, and the rendered file updates.
printf 'secrets:\n  test-token:\n    value: rotated-value\n' > "$TEST_CONFIG_DIR/secrets.yaml"
"${CODE_VM_ARGS[@]}" profile apply > /dev/null 2>&1
assert_ok "a mapping change plus apply updates the rendered template" \
    adm grep -q 'token=rotated-value' "$RENDERED"

# A declared-but-unmapped secret must fail apply with the snippet, before
# anything reaches the guest. yq, not printf-append: a second top-level
# `secrets:` key would be a YAML duplicate-key parse error, a different
# failure than the one under test.
yq -i '.secrets.extra-unmapped = {"suggest": "gopass show -o nope"}' "$PROFILE_FIXTURE/profile.yaml"
# shellcheck disable=SC2016 # placeholder, substituted host-side at apply
printf 'x=${secret:extra-unmapped}\n' > "$PROFILE_FIXTURE/templates/.config/extra.conf"
UNMAPPED_OUT=$("${CODE_VM_ARGS[@]}" profile apply 2>&1); UNMAPPED_RC=$?
if [ "$UNMAPPED_RC" -ne 0 ] && echo "$UNMAPPED_OUT" | grep -q 'gopass show -o nope'; then
    pass "unmapped secret fails apply (nonzero) with the ready-to-paste snippet"
else
    fail "unmapped secret fails apply with the ready-to-paste snippet (rc=$UNMAPPED_RC, got: $UNMAPPED_OUT)"
fi
# Restore the fixture to the mapped-only state for the deactivation steps.
rm -f "$PROFILE_FIXTURE/templates/.config/extra.conf"
yq -i 'del(.secrets.extra-unmapped)' "$PROFILE_FIXTURE/profile.yaml"
"${CODE_VM_ARGS[@]}" profile apply > /dev/null 2>&1

# Deactivate: the guest tree is cleared and the domain revoked. Installed
# package and shell deliberately survive (documented non-goal).
mv "$CONFIG_FILE.profiles-backup" "$CONFIG_FILE"
"${CODE_VM_ARGS[@]}" profile apply > /dev/null 2>&1
assert_fails "deactivated profile's guest tree is gone" \
    adm test -d /usr/local/share/sandbox-profiles/test-profile
assert_fails "deactivated profile's domain is revoked" \
    agent curl -fsS -o /dev/null --max-time 20 https://example.org
adm rm -f "/home/$AGENT_USER/.profile-hook-ran" > /dev/null 2>&1
adm rm -f "$RENDERED" > /dev/null 2>&1  # cleanup with the other fixture artifacts
adm rm -rf "$SRC_DST" > /dev/null 2>&1   # deactivation leaves source trees too
rm -rf "$TEST_CONFIG_DIR/profiles"

echo ""
echo "── No workspace file is trusted ──────────────────────────────────"
# Credential injection was removed: .sandbox-secrets.yaml resolved its source:
# values on the HOST, from a file the agent can author, which is host command
# execution from inside the sandbox. These assertions pin the removal.

UNTRUSTED_DIR="$PROJECTS_ROOT/.code-vm-untrusted-test"
mkdir -p "$UNTRUSTED_DIR"
CANARY="$UNTRUSTED_DIR/canary"
cat > "$UNTRUSTED_DIR/.sandbox-secrets.yaml" << YAML
secrets:
  PWNED:
    source: touch "$CANARY"
targets:
  - template: gradle-properties
    dest: /home/$AGENT_USER/.code-vm-should-not-exist.properties
    secrets:
      - PWNED
YAML

(cd "$UNTRUSTED_DIR" && "${CODE_VM_ARGS[@]}" -- true > /dev/null 2>&1)

if [ -e "$CANARY" ]; then
    fail "a workspace .sandbox-secrets.yaml must NOT run commands on the host"
else
    pass "a workspace .sandbox-secrets.yaml does not run commands on the host"
fi

assert_fails "no credential file is rendered from a workspace file" \
    adm test -e "/home/$AGENT_USER/.code-vm-should-not-exist.properties"

assert_fails "the credential renderer is gone from the guest" \
    adm test -e /usr/local/lib/sandbox/render-credentials.sh

assert_fails "the secret payload tmpfs is never mounted" \
    adm test -e /run/sandbox-secrets

rm -rf "$UNTRUSTED_DIR"

echo ""
echo "── Resource limits ───────────────────────────────────────────────"

if adm systemctl show "user-$(id -u).slice" -p TasksMax | grep -q "TasksMax=8192"; then
    pass "TasksMax is applied to the agent slice"
else
    fail "TasksMax is applied to the agent slice"
fi

# Each inode the guest keeps cached from a shared directory pins a virtiofsd
# fd on the host, and the guest hoards them while memory is plentiful; a
# couple of weeks of tree walks exhausted the host's fd limit and the share
# stopped opening files. Provisioning tilts reclaim towards inodes and runs
# a trim timer as the hard bound.
if [ "$(adm sysctl -n vm.vfs_cache_pressure)" = "200" ]; then
    pass "vfs_cache_pressure favours reclaiming inodes over page cache"
else
    fail "vfs_cache_pressure favours reclaiming inodes over page cache"
fi

if adm systemctl is-active --quiet sandbox-inode-cache.timer; then
    pass "the inode cache trim timer is active"
else
    fail "the inode cache trim timer is active"
fi

# A threshold of 1 forces the trim on any guest; the real one (250k) would
# never trigger on this small test VM. The before/after counts come from the
# script's own report, read in-process around the drop: two samples taken
# through separate limactl round-trips would have dockerd, Squid and the
# shells themselves allocating inodes in between.
TRIM_REPORT=$(adm env INODE_TRIM_THRESHOLD=1 /usr/local/lib/sandbox/trim-inode-cache.sh | grep '^\[inode-cache\] trimmed:' || true)
if [ -n "$TRIM_REPORT" ]; then
    pass "trim-inode-cache.sh trims and reports when above its threshold"
else
    fail "trim-inode-cache.sh trims and reports when above its threshold"
fi
# "[inode-cache] trimmed: <before> cached inodes -> <after> (threshold 1)"
INODES_BEFORE=$(echo "$TRIM_REPORT" | awk '{print $3}')
INODES_AFTER=$(echo "$TRIM_REPORT" | awk '{print $7}')
if [ -n "$INODES_AFTER" ] && [ "$INODES_AFTER" -lt "$INODES_BEFORE" ]; then
    pass "trimming releases cached inodes ($INODES_BEFORE -> $INODES_AFTER)"
else
    fail "trimming releases cached inodes (${INODES_BEFORE:-?} -> ${INODES_AFTER:-?})"
fi

if adm env INODE_TRIM_THRESHOLD=100000000 /usr/local/lib/sandbox/trim-inode-cache.sh | grep -q .; then
    fail "trim-inode-cache.sh is silent and does nothing below its threshold"
else
    pass "trim-inode-cache.sh is silent and does nothing below its threshold"
fi

# The stock image mounts /tmp as a tmpfs sized at half of RAM, so agent
# scratch there (Claude Code's own scratchpad, for one) competes with the
# workload for memory. Provisioning masks tmp.mount and unmounts the tmpfs
# on the very boot it first runs, so a fresh VM never has to be restarted
# for /tmp to land on disk.
# -T resolves the filesystem containing /tmp: once the tmpfs is gone, /tmp is
# a plain directory on the root filesystem and is no longer a mount point.
TMP_FSTYPE=$(adm findmnt -no FSTYPE -T /tmp 2>/dev/null || echo "")
if [ -n "$TMP_FSTYPE" ] && [ "$TMP_FSTYPE" != "tmpfs" ]; then
    pass "/tmp is disk-backed, not tmpfs (on $TMP_FSTYPE)"
else
    fail "/tmp is disk-backed, not tmpfs (got '${TMP_FSTYPE:-nothing}')"
fi

if adm test -e /run/sandbox/tmp-unmount-deferred; then
    fail "the /tmp tmpfs was unmounted during provisioning, not deferred to next boot"
else
    pass "the /tmp tmpfs was unmounted during provisioning, not deferred to next boot"
fi

# The same-boot unmount would make this boot look right even if the mask had
# failed, so the persistent half is asserted directly.
if [ "$(adm systemctl is-enabled tmp.mount 2> /dev/null)" = "masked" ]; then
    pass "tmp.mount is masked, so /tmp stays disk-backed across reboots"
else
    fail "tmp.mount is masked, so /tmp stays disk-backed across reboots"
fi

# The image ships without swap, so a memory burst goes straight to the OOM
# killer, which picks dockerd first. The config's swap size (default 4GiB)
# becomes /swapfile.
if adm swapon --show=NAME --noheadings | grep -qx /swapfile; then
    pass "the guest swapfile is active"
else
    fail "the guest swapfile is active"
fi

if adm grep -q "^/swapfile none swap" /etc/fstab; then
    pass "the swapfile is in fstab"
else
    fail "the swapfile is in fstab"
fi

echo ""
echo "── Workspace file ownership ──────────────────────────────────────"

OWN_DIR="$PROJECTS_ROOT/.code-vm-own-test"
mkdir -p "$OWN_DIR"
echo host > "$OWN_DIR/from-host"

if [ "$(adm stat -c '%u' "$OWN_DIR/from-host")" = "$(id -u)" ]; then
    pass "host-created file is owned by the agent UID in the guest"
else
    fail "host-created file is owned by the agent UID in the guest"
fi

(cd "$OWN_DIR" && agent bash -c 'echo guest > from-guest')
if [ -f "$OWN_DIR/from-guest" ] && [ "$(host_uid_of "$OWN_DIR/from-guest")" = "$(id -u)" ]; then
    pass "guest-created file is owned by the host user on the host"
else
    fail "guest-created file is owned by the host user on the host"
fi

rm -rf "$OWN_DIR"

echo ""
echo "── Testcontainers primitives ─────────────────────────────────────"

AGENT_SOCK="/run/user/$(id -u)/docker.sock"

assert_ok "Docker API responds over DOCKER_HOST" \
    agent docker version --format '{{.Server.Version}}'

assert_ok "the daemon socket can be bind-mounted into a container" \
    agent docker run --rm -v "$AGENT_SOCK:/var/run/docker.sock" docker:cli docker version

if agent docker run -d --rm --name code-vm-ryuk \
    -v "$AGENT_SOCK:/var/run/docker.sock" \
    -e RYUK_PORT=8080 testcontainers/ryuk:0.14.0 > /dev/null 2>&1; then
    pass "Ryuk starts (it is incompatible with rootless Podman, which is why this exists)"
    agent docker rm -f code-vm-ryuk > /dev/null 2>&1
else
    fail "Ryuk starts"
fi

agent docker run -d --rm --name code-vm-ports -p 18080:80 nginx:alpine > /dev/null 2>&1
sleep 3
if agent curl -fsS -o /dev/null --max-time 10 --noproxy 127.0.0.1 http://127.0.0.1:18080; then
    pass "published container ports are reachable inside the guest"
else
    fail "published container ports are reachable inside the guest"
fi
agent docker rm -f code-vm-ports > /dev/null 2>&1

echo ""
echo "── Lifecycle commands ────────────────────────────────────────────"

assert_ok "status reports the running instance" \
    bash -c "$CODE_VM_STR status | grep -q \"$INSTANCE (Running)\""
assert_ok "status shows the firewall verification" \
    bash -c "$CODE_VM_STR status | grep -q 'OUTPUT_POLICY=DROP'"
assert_ok "proxy-log denied mode runs" "${CODE_VM_ARGS[@]}" proxy-log denied
assert_fails "proxy-log rejects an unknown mode" "${CODE_VM_ARGS[@]}" proxy-log everything

# mount rewrites the config it is given — the scratch one, which is discarded
# with the VM, so an interrupted run cannot leave a stale mount in the real
# config. Removed below anyway so the later assertions see a clean list.
# Output is captured, not piped into grep -q: an early-exiting grep closes
# the pipe and SIGPIPEs limactl mid-restart, and pipefail would fail the
# pipeline on code-vm's own exit status.
MOUNT_TEST_DIR=$(mktemp -d)
MOUNT_OUT=$("${CODE_VM_ARGS[@]}" mount "$MOUNT_TEST_DIR" 2>&1)
if echo "$MOUNT_OUT" | grep -q "Added"; then
    pass "mount adds a new shared directory"
else
    fail "mount adds a new shared directory"
fi
if (cd "$MOUNT_TEST_DIR" && "${CODE_VM_ARGS[@]}" -- pwd | grep -qx "$MOUNT_TEST_DIR"); then
    pass "newly mounted directory is usable as a workspace"
else
    fail "newly mounted directory is usable as a workspace"
fi
MOUNT_OUT=$("${CODE_VM_ARGS[@]}" mount "$MOUNT_TEST_DIR" 2>&1)
if echo "$MOUNT_OUT" | grep -q "already shared"; then
    pass "mount is idempotent"
else
    fail "mount is idempotent"
fi
yq -i 'del(.extraMounts[] | select(. == "'"$MOUNT_TEST_DIR"'"))' "$CONFIG_FILE"
rmdir "$MOUNT_TEST_DIR"

echo ""
echo "── Host exposure ─────────────────────────────────────────────────"

# The portForwards ignore rule must cover wildcard binds: without guestIP
# 0.0.0.0 + proto any, Lima forwarded the guest's Squid port to the host.
assert_listeners "guest Squid port is not forwarded to the host" 3128 '^$'

# `forward` is the explicit, temporary opening: a Docker-published guest port
# must reach the host's loopback, and only its loopback, until it is stopped.
agent docker run -d --rm --name code-vm-forward -p 18080:80 nginx:alpine > /dev/null 2>&1
sleep 3
"${CODE_VM_ARGS[@]}" forward 18081:18080 > /dev/null 2>&1 &
FORWARD_PID=$!
sleep 3
if curl -fsS -o /dev/null --max-time 10 --noproxy '*' http://127.0.0.1:18081; then
    pass "forward makes a guest port reachable on the host"
else
    fail "forward makes a guest port reachable on the host"
fi
assert_listeners "forward binds only the host loopback" 18081 '^127\.0\.0\.1:18081$'
kill -INT "$FORWARD_PID" 2> /dev/null
wait "$FORWARD_PID" 2> /dev/null
assert_listeners "stopping forward closes the host port" 18081 '^$'
agent docker rm -f code-vm-forward > /dev/null 2>&1
assert_fails "forward rejects a bind address" "${CODE_VM_ARGS[@]}" forward 0.0.0.0:18081:18080

# `forward --reverse` is the opening the other way: a server on the host's
# loopback must reach the guest's loopback, and only its loopback, until it is
# stopped. The firewall still rejects the host gateway throughout. The agent's
# curl relies on its own no_proxy, as any tool it runs would.
# Undone here, also when the suite is interrupted: the host server, its
# directory and, with CODE_VM_KEEP=1 leaving the VM up, the tunnel.
REVERSE_PID="" REVERSE_SERVER_PID=""
# SIGTERM, not SIGINT: a background job starts with SIGINT ignored, and code-vm
# only takes it back once the tunnel starts, so an early SIGINT would be lost
# and the wait would never return.
stop_reverse_test() {
    [ -n "$REVERSE_PID" ] && kill -TERM "$REVERSE_PID" 2> /dev/null && wait "$REVERSE_PID" 2> /dev/null
    [ -n "$REVERSE_SERVER_PID" ] && kill "$REVERSE_SERVER_PID" 2> /dev/null && wait "$REVERSE_SERVER_PID" 2> /dev/null
    rm -rf "$REVERSE_DIR"
    REVERSE_PID="" REVERSE_SERVER_PID=""
}
REVERSE_DIR=$(mktemp -d)
trap 'stop_reverse_test; cleanup' EXIT
trap 'exit 130' INT TERM
# The host server serves a random token, so the check proves the tunnel reached
# this server and not some other service that already held the host port.
REVERSE_TOKEN="reverse-$RANDOM-$RANDOM"
printf '%s' "$REVERSE_TOKEN" > "$REVERSE_DIR/token"
REVERSE_SERVER_UP=no
if ! command -v python3 > /dev/null 2>&1; then
    REVERSE_SERVER_WHY="python3 is not installed on the host"
else
    REVERSE_SERVER_WHY="port taken?"
    python3 -m http.server 18090 --bind 127.0.0.1 --directory "$REVERSE_DIR" > /dev/null 2>&1 &
    REVERSE_SERVER_PID=$!
    for _ in $(seq 20); do
        if ! kill -0 "$REVERSE_SERVER_PID" 2> /dev/null; then
            break # exited: most likely the host port is already taken
        fi
        if [ "$(curl -fsS --max-time 2 --noproxy '*' http://127.0.0.1:18090/token 2> /dev/null)" = "$REVERSE_TOKEN" ]; then
            REVERSE_SERVER_UP=yes
            break
        fi
        sleep 0.5
    done
fi
# Opening the tunnel without our server behind it would hand the test VM
# whatever else holds the host port, so a failed start stops here.
if [ "$REVERSE_SERVER_UP" != yes ]; then
    fail "forward --reverse test server listens on host 127.0.0.1:18090 ($REVERSE_SERVER_WHY); tunnel checks skipped"
else
    "${CODE_VM_ARGS[@]}" forward --reverse 18090:18091 > /dev/null 2>&1 &
    REVERSE_PID=$!
    # Poll rather than sleep: the tunnel's SSH setup can take a while on a
    # loaded host.
    REVERSE_GOT=""
    for _ in $(seq 30); do
        REVERSE_GOT=$(agent curl -fsS --max-time 2 http://127.0.0.1:18091/token 2> /dev/null) && break
        sleep 1
    done
    if [ "$REVERSE_GOT" = "$REVERSE_TOKEN" ]; then
        pass "forward --reverse makes a host port reachable from the agent"
    else
        fail "forward --reverse makes a host port reachable from the agent"
    fi
    # Prints the guest's listeners on 18091. Fails if the probe itself fails,
    # so an unreachable guest never reads as "no listener".
    guest_listeners_18091() {
        local out
        out=$(agent ss -tlnH 'sport = :18091') || return 1
        awk '{ print $4 }' <<< "$out"
    }
    if REVERSE_LISTENERS=$(guest_listeners_18091) && [ -n "$REVERSE_LISTENERS" ] &&
        ! grep -Evq '^127\.0\.0\.1:18091$' <<< "$REVERSE_LISTENERS"; then
        pass "forward --reverse binds only the guest loopback"
    else
        fail "forward --reverse binds only the guest loopback (got: ${REVERSE_LISTENERS:-nothing})"
    fi
    # Ctrl-C is the documented way to stop it, so stop it with SIGINT; the
    # tunnel is known to be up, so code-vm is listening for it by now. Bounded,
    # with SIGTERM after, so a regression fails the check below, not the suite.
    kill -INT "$REVERSE_PID" 2> /dev/null
    for _ in $(seq 20); do
        kill -0 "$REVERSE_PID" 2> /dev/null || break
        sleep 0.5
    done
    if kill -0 "$REVERSE_PID" 2> /dev/null; then
        fail "forward --reverse stops on SIGINT"
        kill -TERM "$REVERSE_PID" 2> /dev/null
    fi
    wait "$REVERSE_PID" 2> /dev/null
    REVERSE_PID=""
    REVERSE_CLOSED=no
    for _ in $(seq 10); do
        if REVERSE_LISTENERS=$(guest_listeners_18091) && [ -z "$REVERSE_LISTENERS" ]; then
            REVERSE_CLOSED=yes
            break
        fi
        sleep 1
    done
    if [ "$REVERSE_CLOSED" = yes ]; then
        pass "stopping forward --reverse closes the guest port"
    else
        fail "stopping forward --reverse closes the guest port"
    fi
    # Squid holds 3128 on every guest address; ExitOnForwardFailure must turn
    # that into an exit, not a tunnel that forwards nothing. ssh's own message
    # is required too, so a timeout or a failure before ssh even ran cannot
    # pass. It runs while our server still holds host port 18090, so even a
    # regression that opens the tunnel hands the VM only our token server.
    TAKEN_OUT=$(with_deadline 20 "${CODE_VM_ARGS[@]}" forward --reverse 18090:3128 2>&1)
    TAKEN_RC=$?
    if [ "$TAKEN_RC" -ne 0 ] && grep -q "remote port forwarding failed" <<< "$TAKEN_OUT"; then
        pass "forward --reverse fails when the guest port is taken"
    else
        fail "forward --reverse fails when the guest port is taken (rc=$TAKEN_RC): $(tail -n 3 <<< "$TAKEN_OUT")"
    fi
fi
stop_reverse_test
trap cleanup EXIT
assert_fails "forward --reverse rejects a bind address" "${CODE_VM_ARGS[@]}" forward --reverse 0.0.0.0:18090:18091

echo ""
echo "── Firewall modes ────────────────────────────────────────────────"

if "${CODE_VM_ARGS[@]}" firewall | grep -qx allowlist; then
    pass "default mode is allowlist"
else
    fail "default mode is allowlist (got $("${CODE_VM_ARGS[@]}" firewall))"
fi

assert_fails "mode=open is rejected without confirmation flags" \
    bash -c "echo n | $CODE_VM_STR firewall open"

"${CODE_VM_ARGS[@]}" firewall audit > /dev/null
assert_ok "audit mode reaches a non-allowlisted domain through the proxy" \
    agent curl -fsS -o /dev/null --max-time 20 https://example.org
assert_fails "audit mode still forces traffic through the proxy" \
    agent env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
    curl -fsS -o /dev/null --max-time 20 https://example.org

"${CODE_VM_ARGS[@]}" firewall open --yes > /dev/null
assert_ok "open mode allows direct egress without the proxy" \
    agent env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
    curl -fsS -o /dev/null --max-time 20 https://example.org
assert_fails "open mode still blocks DNS tunneling" \
    agent timeout 10 nslookup example.org 1.1.1.1
# shellcheck disable=SC2016 # the gateway lookup must expand inside the guest
assert_fails "open mode still blocks the host gateway" \
    agent bash -c 'timeout 5 bash -c "echo > /dev/tcp/$(ip route show default | awk "{print \$3; exit}")/22"'

# The host is reachable over IPv6 too: the user-mode network advertises a
# site-local prefix whose ::2 is the host (fec0::2 under QEMU). The agent
# used to connect to host services bound on [::] through it while the IPv4
# gateway REJECT held. Root reaching it first proves the path exists, so the
# agent's failure means the rules, not a missing route.
# shellcheck disable=SC2016 # awk program, expanded inside the guest
GUEST_V6_PREFIX=$(adm sh -c 'ip -6 route show dev eth0 proto ra | awk "/\/64/ {print \$1; exit}"')
GUEST_V6_HOST=${GUEST_V6_PREFIX:+${GUEST_V6_PREFIX%::/64}::2}
if [ -n "$GUEST_V6_HOST" ] && adm ping -6 -c1 -W2 "$GUEST_V6_HOST" > /dev/null 2>&1; then
    assert_fails "the agent cannot reach the host over IPv6 ($GUEST_V6_HOST)" \
        agent timeout 5 ping -6 -c1 -W2 "$GUEST_V6_HOST"
    assert_fails "the agent cannot open a TCP connection to the host over IPv6" \
        agent bash -c "timeout 5 bash -c 'echo > /dev/tcp/$GUEST_V6_HOST/22'"
else
    echo "  SKIP: no IPv6 host address reachable from the guest (got: ${GUEST_V6_HOST:-none})"
fi

assert_fails "the agent cannot change the firewall mode" \
    agent /usr/local/lib/sandbox/set-firewall-mode.sh allowlist
assert_fails "the agent cannot write the mode file" \
    agent bash -c 'echo open > /run/sandbox/firewall-mode'

"${CODE_VM_ARGS[@]}" firewall allowlist > /dev/null
assert_fails "returning to allowlist blocks the domain again" \
    agent curl -fsS -o /dev/null --max-time 20 https://example.org

# A mode switch re-runs init-firewall.sh. It must not truncate the access log:
# reaching for `firewall audit` to find out what was denied would otherwise
# erase the evidence.
LOG_LINES_BEFORE=$(adm sh -c 'wc -l < /var/log/squid/access.log' 2> /dev/null || echo 0)
"${CODE_VM_ARGS[@]}" firewall audit > /dev/null
"${CODE_VM_ARGS[@]}" firewall allowlist > /dev/null
LOG_LINES_AFTER=$(adm sh -c 'wc -l < /var/log/squid/access.log' 2> /dev/null || echo 0)
if [ "$LOG_LINES_BEFORE" -gt 0 ] && [ "$LOG_LINES_AFTER" -ge "$LOG_LINES_BEFORE" ]; then
    pass "a firewall mode switch preserves the proxy audit log"
else
    fail "a firewall mode switch preserves the proxy audit log (before=$LOG_LINES_BEFORE after=$LOG_LINES_AFTER)"
fi

echo ""
echo "── Restart hygiene ───────────────────────────────────────────────"
# Runs last: the mode file and the allowlist fragments live in tmpfs, so a
# restart must revert to allowlist and leave the guest holding only what the
# host config puts back.

# The two restarts here double as the swap transitions: the config's swap
# size reaches the guest through provision.env on every start, so disabling
# swap across the first restart and resizing it across the second exercises
# the destructive paths (swapoff, delete, recreate) with no extra reboots.
# swap_state prints "<file size or absent> <active|inactive> <fstab|nofstab>".
swap_state() {
    # shellcheck disable=SC2016  # expands in the guest, not here
    adm sh -c 'printf "%s %s %s\n" \
        "$(stat -c %s /swapfile 2>/dev/null || echo absent)" \
        "$(swapon --show=NAME --noheadings | grep -qx /swapfile && echo active || echo inactive)" \
        "$(grep -q "^/swapfile " /etc/fstab && echo fstab || echo nofstab)"'
}
cp "$CONFIG_FILE" "$CONFIG_FILE.restart-backup"
yq -i '.swap = "0B"' "$CONFIG_FILE"

# Lima gives cloud-init a new instance-id per boot; without the code-vm
# drop-in cloud-init would regenerate the host keys on every start.
HOST_KEY_BEFORE=$(adm cat /etc/ssh/ssh_host_ed25519_key.pub)
"${CODE_VM_ARGS[@]}" firewall audit > /dev/null
"${CODE_VM_ARGS[@]}" stop > /dev/null 2>&1
# The boot that follows doubles as the regression test for the Orca
# incident: Lima's host agent used to inherit the booting process's cgroup,
# so stopping that scope (an Orca workspace delete) killed the VM. Boot
# from inside a throwaway scope, stop the scope, and the VM must survive.
SYSTEMD_USER_STATE=$(systemctl --user is-system-running 2> /dev/null || true)
if [ "$(uname)" = Linux ] && [[ "$SYSTEMD_USER_STATE" =~ ^(running|degraded)$ ]]; then
    BOOT_SCOPE="code-vm-suite-$$"
    systemd-run --user --scope --quiet --collect --unit="$BOOT_SCOPE" -- "${CODE_VM_ARGS[@]}" start > /dev/null 2>&1
    systemctl --user stop "$BOOT_SCOPE.scope" 2> /dev/null || true
    sleep 2
    if [ "$(limactl list "$INSTANCE" --format '{{.Status}}')" = "Running" ]; then
        pass "the VM survives its booting scope being stopped"
    else
        fail "the VM survives its booting scope being stopped"
        "${CODE_VM_ARGS[@]}" start > /dev/null 2>&1
    fi
else
    echo "  SKIP: the scope-survival check needs a Linux systemd user manager (state: ${SYSTEMD_USER_STATE:-none})"
    "${CODE_VM_ARGS[@]}" start > /dev/null 2>&1
fi

SWAP_STATE=$(swap_state)
if [ "$SWAP_STATE" = "absent inactive nofstab" ]; then
    pass "swap 0B removes the swapfile, its swap entry and its fstab line"
else
    fail "swap 0B removes the swapfile, its swap entry and its fstab line (got: $SWAP_STATE)"
fi

if "${CODE_VM_ARGS[@]}" firewall | grep -qx allowlist; then
    pass "firewall mode reverts to allowlist on VM restart"
else
    fail "firewall mode reverts to allowlist on VM restart"
fi

if [ "$(adm sh -c 'ls /run/sandbox/squid-allow.d | tr "\n" " "')" = "00-base.conf " ]; then
    pass "guest holds no allowlist fragment the host config did not put there"
else
    fail "guest holds no allowlist fragment the host config did not put there (got: $(adm sh -c 'ls /run/sandbox/squid-allow.d | tr "\n" " "'))"
fi

assert_fails "a domain absent from the host config is blocked after restart" \
    agent curl -fsS -o /dev/null --max-time 20 https://example.org

assert_ok "settings stay locked after restart" \
    bash -c "[ \"\$(limactl shell $INSTANCE sudo stat -c '%U:%g %a' /home/$AGENT_USER/.claude/settings.json)\" = 'root:$(id -g) 444' ]"

assert_ok "the pinned SSH port is stable across a restart" agent_ssh true

if [ -n "$HOST_KEY_BEFORE" ] && [ "$(adm cat /etc/ssh/ssh_host_ed25519_key.pub)" = "$HOST_KEY_BEFORE" ]; then
    pass "the guest SSH host key is stable across a restart"
else
    fail "the guest SSH host key is stable across a restart"
fi

# Fail-closed boot window: the agent's lingering user manager and sshd come
# up seconds before sandbox-boot.service builds the firewall. The early unit
# must have run before both on this boot, and its stopgap rule must be gone
# again once init-firewall.sh rebuilt OUTPUT.
unit_started_at() { adm systemctl show -p ActiveEnterTimestampMonotonic --value "$1"; }
EARLY_AT=$(unit_started_at sandbox-egress-early.service)
SSHD_AT=$(unit_started_at ssh.service)
AGENT_MGR_AT=$(unit_started_at "user@$(id -u).service")
if [[ "$EARLY_AT" =~ ^[0-9]+$ ]] && [ "$EARLY_AT" -gt 0 ] && [ "$EARLY_AT" -lt "$SSHD_AT" ] && [ "$EARLY_AT" -lt "$AGENT_MGR_AT" ]; then
    pass "the early egress unit ran before sshd and the agent's user manager"
else
    fail "the early egress unit ran before sshd and the agent's user manager (early=$EARLY_AT sshd=$SSHD_AT agent-manager=$AGENT_MGR_AT)"
fi
if adm journalctl -b -u sandbox-egress-early.service --no-pager 2> /dev/null | grep -q 'no network until the firewall is built'; then
    pass "the early egress unit installed its rule on this boot"
else
    fail "the early egress unit installed its rule on this boot"
fi
STOPGAP_RULE="-A OUTPUT -m owner --uid-owner $(id -u) -j REJECT --reject-with icmp-port-unreachable"
if adm iptables -S OUTPUT | grep -qxF -- "$STOPGAP_RULE"; then
    fail "init-firewall.sh replaced the early stopgap rule with the full ruleset"
else
    pass "init-firewall.sh replaced the early stopgap rule with the full ruleset"
fi

# A failed guard must fail closed. Inject the failure without a reboot: with
# its script out of the way the unit fails to start, which must refuse the
# agent's SSH login (PAM gate) while the admin still gets in; the agent's
# user manager must declare the same dependency for the linger path. Restoring
# the script and the unit re-inserts the stopgap rule, which the mode switch
# at the end rebuilds away again.
if adm systemctl show -p Requires --value "user@$(id -u).service" | grep -q 'sandbox-egress-early.service'; then
    pass "the agent's user manager requires the early egress guard"
else
    fail "the agent's user manager requires the early egress guard"
fi
adm systemctl stop sandbox-egress-early.service
adm mv /usr/local/lib/sandbox/early-egress.sh /usr/local/lib/sandbox/early-egress.sh.aside
assert_fails "the early egress unit fails when its rule cannot be installed" \
    adm systemctl start sandbox-egress-early.service
assert_fails "the agent cannot log in over SSH while the guard is not active" agent_ssh true
assert_ok "the admin can still log in while the guard is not active" \
    ssh -F "$(limactl list "$INSTANCE" --format '{{.SSHConfigFile}}')" -o ControlPath=none -o BatchMode=yes \
    "lima-$INSTANCE" true
adm mv /usr/local/lib/sandbox/early-egress.sh.aside /usr/local/lib/sandbox/early-egress.sh
adm systemctl reset-failed sandbox-egress-early.service
assert_ok "the early egress unit starts again once its rule can be installed" \
    adm systemctl start sandbox-egress-early.service
# What the restarted guard installed: the primary UID in both families and
# the agent's subordinate range, which a user namespace could otherwise use.
# shellcheck disable=SC2016 # awk program, expanded inside the guest
GUEST_SUBUID_RANGE=$(adm awk -F: -v u="$AGENT_USER" '$1 == u {printf "%s-%s", $2, $2 + $3 - 1; exit}' /etc/subuid)
if adm ip6tables -S OUTPUT | grep -qxF -- "-A OUTPUT -m owner --uid-owner $(id -u) -j REJECT --reject-with icmp6-port-unreachable"; then
    pass "the guard rejects the agent over IPv6 as well"
else
    fail "the guard rejects the agent over IPv6 as well"
fi
if [ -n "$GUEST_SUBUID_RANGE" ] && adm iptables -S OUTPUT | grep -qxF -- "-A OUTPUT -m owner --uid-owner $GUEST_SUBUID_RANGE -j REJECT --reject-with icmp-port-unreachable"; then
    pass "the guard rejects the agent's subordinate UID range ($GUEST_SUBUID_RANGE)"
else
    fail "the guard rejects the agent's subordinate UID range (got range: ${GUEST_SUBUID_RANGE:-none})"
fi
assert_ok "the agent can log in over SSH once the guard is active again" agent_ssh true
# Requires= also propagates the stop above to the agent's user manager; bring
# it back so the rest of the run sees the lingering manager a boot provides.
adm systemctl start "user@$(id -u).service"
"${CODE_VM_ARGS[@]}" firewall allowlist > /dev/null
if adm iptables -S OUTPUT | grep -qxF -- "$STOPGAP_RULE"; then
    fail "rebuilding the firewall removes the re-inserted stopgap rule"
else
    pass "rebuilding the firewall removes the re-inserted stopgap rule"
fi

# Host-config domains must survive a restart — that is the difference from the
# tmpfs-only mechanism this replaced. init-firewall.sh writes the fragment at
# boot from provision.env, so the domain is live before any invocation.
# Swap goes from disabled to a non-default size across the same restart.
yq -i '.swap = "1GiB"' "$CONFIG_FILE"
"${CODE_VM_ARGS[@]}" allow --yes example.org > /dev/null 2>&1
"${CODE_VM_ARGS[@]}" stop > /dev/null 2>&1
"${CODE_VM_ARGS[@]}" start > /dev/null 2>&1

SWAP_STATE=$(swap_state)
if [ "$SWAP_STATE" = "1073741824 active fstab" ]; then
    pass "swap 1GiB creates a swapfile of that size, active and in fstab"
else
    fail "swap 1GiB creates a swapfile of that size, active and in fstab (got: $SWAP_STATE)"
fi

if adm test -f /run/sandbox/squid-allow.d/10-host-config.conf; then
    pass "host-config fragment is rebuilt at boot"
else
    fail "host-config fragment is rebuilt at boot"
fi

assert_ok "a host-config domain is allowed again after restart" \
    agent curl -fsS -o /dev/null --max-time 20 https://example.org

mv "$CONFIG_FILE.restart-backup" "$CONFIG_FILE"

echo ""
echo "── Isolation from the VM in daily use ────────────────────────────"

if [ "$(default_state)" = "$DEFAULT_STATE_BEFORE" ]; then
    pass "the default instance's state is unchanged ($DEFAULT_STATE_BEFORE)"
else
    fail "the default instance's state changed: $DEFAULT_STATE_BEFORE -> $(default_state) (a leak from the suite, or you touched it during the run)"
fi

if [ "$(default_identity)" = "$DEFAULT_ID_BEFORE" ]; then
    pass "the default instance was not recreated"
else
    fail "the default instance was recreated (machine-id $DEFAULT_ID_BEFORE -> $(default_identity); a leak from the suite, or you recreated it during the run)"
fi

echo ""
echo "================================================================"
echo "  PASS: $PASS   FAIL: $FAIL"
echo "================================================================"
[ "$FAIL" -eq 0 ]
