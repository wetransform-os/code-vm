#!/bin/bash
###############################################################################
# provision-system.sh — root provisioning for the code-vm sandbox VM
#
# Runs on every boot via Lima `provision: mode: system`, after the mode:data
# files have been written. Every step is idempotent.
#
# Inputs come from /etc/sandbox/provision.env, a mode:data file rendered by
# code-vm: AGENT_USER, AGENT_UID, AGENT_GID, EXTRA_ALLOWED_DOMAINS,
# CONTAINER_PROXY, SWAP_SIZE.
###############################################################################
set -euo pipefail

# shellcheck source=/dev/null
. /etc/sandbox/provision.env

log() { echo "[provision] $*"; }

export DEBIAN_FRONTEND=noninteractive

# ── Host-side SSH clients ────────────────────────────────────────────────────
# Every SSH client on the host (Lima's own readiness probes, code-vm, Orca,
# plain ssh) reaches this sshd through Lima's port forward, so they all
# arrive from one guest-side address: the Lima gateway, host.lima.internal.
# OpenSSH's per-source penalties (on by default since 9.8) treat them as one
# client. A single misbehaving one, such as Orca still pinning a host key the
# guest rotated, disconnects before authenticating every few seconds, and
# sshd then refuses *every* host-side connection with "Not allowed at this
# time" for as long as that keeps up; Lima's start waits ten minutes on it.
# Exempting the gateway address keeps the penalties for every other source
# (the agent on loopback, containers) and removes the shared blast radius.
# This runs first: on an instance's first boot the drop-in does not exist
# yet, and until it does a stale client can keep Lima's readiness probe
# locked out, so the window must not also cover the package installs below.
# Nothing here needs them: sshd and getent ship with the image.
#
# sshd rejects a config it cannot parse and then refuses to start or reload,
# which would lock the host out for good, so the drop-in is validated on its
# own (sshd -t -f) before it is moved into place: the staged name is outside
# the *.conf include glob, so an interrupted write or an sshd too old for the
# directive never leaves a file that the next boot's sshd would choke on.
# reload-or-restart applies it to this boot and also starts an sshd that a
# previous boot left down; later boots read it at start. Like the trim timer
# below, a failure here is a warning.
SSHD_DROPIN=/etc/ssh/sshd_config.d/20-sandbox-host-clients.conf
# The lookup is best-effort (|| true, or set -e would abort provisioning on
# exactly the failure the fallback is for).
HOST_ADDR=$(getent ahostsv4 host.lima.internal 2> /dev/null | awk 'NR == 1 { print $1 }' || true)
: "${HOST_ADDR:=192.168.5.2}"
SSHD_DROPIN_WANT="# Written by code-vm (provision-system.sh). Every host-side SSH client arrives
# from the Lima gateway, so one misbehaving client must not get all of them
# refused; penalties stay on for every other source. See provision-system.sh.
PerSourcePenaltyExemptList ${HOST_ADDR}
"
if [ "$(cat "$SSHD_DROPIN" 2> /dev/null)" != "$(printf '%s' "$SSHD_DROPIN_WANT")" ]; then
    SSHD_DROPIN_STAGED="${SSHD_DROPIN}.staged"
    if ! { printf '%s' "$SSHD_DROPIN_WANT" > "$SSHD_DROPIN_STAGED"; } 2> /dev/null; then
        log "WARNING: could not write $SSHD_DROPIN_STAGED; host-side SSH clients stay subject to sshd's per-source penalties"
    elif SSHD_T_ERR=$(sshd -t -f "$SSHD_DROPIN_STAGED" 2>&1 | tr '\n' ' '); then
        if mv -f "$SSHD_DROPIN_STAGED" "$SSHD_DROPIN" 2> /dev/null; then
            systemctl reload-or-restart ssh 2> /dev/null ||
                log "WARNING: could not reload sshd; the host exemption from its per-source penalties applies on the next boot"
        else
            rm -f "$SSHD_DROPIN_STAGED"
            log "WARNING: could not install $SSHD_DROPIN; host-side SSH clients stay subject to sshd's per-source penalties"
        fi
    else
        rm -f "$SSHD_DROPIN_STAGED"
        log "WARNING: sshd rejects exempting ${HOST_ADDR} from its per-source penalties (${SSHD_T_ERR% }); host-side SSH clients stay subject to them"
    fi
fi

# ── Agent user ───────────────────────────────────────────────────────────────
# UID/GID mirror the host user so virtiofs-shared workspace files are genuinely
# owned by the agent, and stay host-owned when viewed from the host.
# The agent's primary group must carry the host's GID so virtiofs ownership
# lines up. Its *name* is whatever the guest already calls that GID: stock
# groups occupy low GIDs (users=100 on many Linux distros, 20 for macOS hosts),
# and a second group with a duplicate GID would leave `stat -c %G` reporting the
# pre-existing name anyway. Nothing may assume this group is called
# "$AGENT_USER" — every consumer chowns by numeric GID instead.
if getent group "$AGENT_GID" > /dev/null; then
    log "Group for gid $AGENT_GID already exists: $(getent group "$AGENT_GID" | cut -d: -f1)"
else
    groupadd -g "$AGENT_GID" "$AGENT_USER"
    log "Created group $AGENT_USER (gid=$AGENT_GID)"
fi

# A different account already on the host's UID would make the agent share an
# identity with a guest user. Nothing in the stock image occupies it, so this is
# a loud failure rather than a silent reuse.
# `|| true` is required, not defensive noise: getent exits 2 when nothing matches,
# and under `set -euo pipefail` that status propagates out of the pipeline and
# aborts provisioning on the very first boot, when the agent does not exist yet.
EXISTING_UID_USER=$(getent passwd "$AGENT_UID" | cut -d: -f1 || true)
if [ -n "$EXISTING_UID_USER" ] && [ "$EXISTING_UID_USER" != "$AGENT_USER" ]; then
    echo "[provision] ERROR: uid $AGENT_UID already belongs to '$EXISTING_UID_USER';" >&2
    echo "[provision]        cannot create $AGENT_USER with the host user's UID." >&2
    exit 1
fi
if ! id -u "$AGENT_USER" > /dev/null 2>&1; then
    useradd -m -u "$AGENT_UID" -g "$AGENT_GID" -s /bin/bash "$AGENT_USER"
    log "Created $AGENT_USER (uid=$AGENT_UID gid=$AGENT_GID)"
fi

# The agent must never hold sudo. Re-asserted on every boot, not just creation.
deluser "$AGENT_USER" sudo > /dev/null 2>&1 || true
rm -f "/etc/sudoers.d/${AGENT_USER}" "/etc/sudoers.d/99-${AGENT_USER}"

# Subordinate ID ranges for rootless Docker's user namespaces.
grep -q "^${AGENT_USER}:" /etc/subuid || echo "${AGENT_USER}:100000:65536" >> /etc/subuid
grep -q "^${AGENT_USER}:" /etc/subgid || echo "${AGENT_USER}:100000:65536" >> /etc/subgid

# Keep the agent's systemd user instance alive without a login session, so
# rootless dockerd survives between code-vm invocations.
loginctl enable-linger "$AGENT_USER"

# ── Browser fetch user ───────────────────────────────────────────────────────
# install-browser-mcp.sh downloads (and runs, as npm and Playwright's CLI do)
# third-party code as this user, never as root. Like every uid but root,
# _apt and proxy, the firewall confines it to Squid. The fetch runs with HOME
# in its per-run staging directory; the account's home is root's, empty and
# not writable by the user, so nothing the downloaded code writes there can
# reach a later install.
if ! id -u sandbox-browser > /dev/null 2>&1; then
    useradd --system --home-dir /var/lib/sandbox-browser --no-create-home \
        --shell /usr/sbin/nologin sandbox-browser
    log "Created sandbox-browser"
fi
# Re-asserted on every boot, like the agent's.
deluser sandbox-browser sudo > /dev/null 2>&1 || true
install -d -o root -g root -m 0755 /var/lib/sandbox-browser
# Nothing the fetch runs may outlive it: no cron or at jobs, and no password
# login (usermod -L). setpriv, which the installer drops privileges with,
# goes through no PAM and is unaffected. No account expiry is set: the deny
# files already cover cron and at.
for f in /etc/cron.deny /etc/at.deny; do
    grep -qx sandbox-browser "$f" 2> /dev/null || echo sandbox-browser >> "$f"
done
usermod -L sandbox-browser

# ── Packages ─────────────────────────────────────────────────────────────────
NEEDED=(uidmap dbus-user-session iptables squid util-linux git jq curl ca-certificates)
# Shared libraries of the browser tool's Chromium (installed in the background
# after boot, see install-browser-mcp.sh). Root never runs Playwright's own
# `install-deps`, so the list is taken from its table instead: the "chromium"
# entry for ubuntu26.04-x64 (arm64 is identical) in playwright-core
# 1.66.0-alpha-2026-11-18, lib/coreBundle.js (nativeDeps). All of them, not
# just what ldd shows: some are loaded at runtime (NSS modules, for example).
# Revisit when the Playwright MCP pin moves to a new playwright-core.
NEEDED+=(
    libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatspi2.0-0t64
    libcairo2 libcups2t64 libdbus-1-3 libdrm2 libgbm1 libglib2.0-0t64
    libnspr4 libnss3 libpango-1.0-0 libx11-6 libxcb1 libxcomposite1
    libxdamage1 libxext6 libxfixes3 libxkbcommon0 libxrandr2
)
# Fonts for legible screenshots: Latin, emoji and a broad fallback. No CJK.
NEEDED+=(fonts-liberation fonts-noto-color-emoji fonts-freefont-ttf)
# No nodejs or npm here, ever: the browser tool brings its own private Node,
# and a system Node would put one on the agent's PATH.
MISSING=()
for p in "${NEEDED[@]}"; do
    dpkg -s "$p" > /dev/null 2>&1 || MISSING+=("$p")
done
if [ ${#MISSING[@]} -gt 0 ]; then
    log "Installing packages: ${MISSING[*]}"
    apt-get update -qq
    apt-get install -y -qq "${MISSING[@]}"
fi

# ── Profile packages ─────────────────────────────────────────────────────────
# Declared by active profiles; manifest.env is delivered as mode:data before
# provisioning runs. Installed here, pre-firewall, like the base packages.
# apply-profiles.sh repeats a missing-only install for the `profile apply`
# path on a running VM.
PROFILE_MANIFEST=/usr/local/share/sandbox-profiles/manifest.env
if [ -f "$PROFILE_MANIFEST" ]; then
    # shellcheck source=/dev/null
    . "$PROFILE_MANIFEST"
    PROFILE_MISSING=()
    for p in ${PROFILE_PACKAGES:-}; do
        dpkg -s "$p" > /dev/null 2>&1 || PROFILE_MISSING+=("$p")
    done
    if [ ${#PROFILE_MISSING[@]} -gt 0 ]; then
        log "Installing profile packages: ${PROFILE_MISSING[*]}"
        apt-get update -qq
        apt-get install -y -qq "${PROFILE_MISSING[@]}"
    fi
fi

# Rootless Docker manages iptables inside its own network namespace.
modprobe ip_tables > /dev/null 2>&1 || true
modprobe iptable_nat > /dev/null 2>&1 || true
modprobe ip6_tables > /dev/null 2>&1 || true

# ── mise ─────────────────────────────────────────────────────────────────────
# Available to the agent for project toolchains. yq and gomplate used to be
# installed here for credential rendering; that mechanism was removed, and
# nothing in the guest uses them now.
if [ ! -x /usr/local/bin/mise ]; then
    log "Installing mise"
    curl -fsSL https://mise.run | MISE_INSTALL_PATH=/usr/local/bin/mise sh
fi

# ── Docker ───────────────────────────────────────────────────────────────────
if ! command -v docker > /dev/null 2>&1; then
    log "Installing Docker"
    curl -fsSL https://get.docker.com | sh
fi
# The rootful daemon is never used: the agent runs its own rootless dockerd,
# which is what keeps guest root separated from the agent.
systemctl disable --now docker.service docker.socket containerd.service containerd.socket > /dev/null 2>&1 || true
systemctl mask docker.service docker.socket containerd.service containerd.socket > /dev/null 2>&1 || true

# ── Sandbox-managed environment ──────────────────────────────────────────────
# Single source of truth for proxy and Docker env. sandbox-exec sources this
# because `limactl shell` launches a non-login shell that would never read it.
cat > /etc/environment << EOF
http_proxy=http://localhost:3128
https_proxy=http://localhost:3128
HTTP_PROXY=http://localhost:3128
HTTPS_PROXY=http://localhost:3128
no_proxy=localhost,127.0.0.1
NO_PROXY=localhost,127.0.0.1
JAVA_TOOL_OPTIONS="-Dhttp.proxyHost=localhost -Dhttp.proxyPort=3128 -Dhttps.proxyHost=localhost -Dhttps.proxyPort=3128 -Dhttp.nonProxyHosts=localhost|127.0.0.1"
DOCKER_HOST=unix:///run/user/${AGENT_UID}/docker.sock
EOF

# ── Resource limits ──────────────────────────────────────────────────────────
# Replaces the container sandbox's --pids-limit. MemoryMax leaves headroom for
# the guest OS and Squid. SSH logins as the agent (Orca's relay and Node
# runtime, Claude, Gradle and Testcontainers runs) share this slice with
# rootless Docker, which the former 2048 tasks did not allow for.
TOTAL_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
MEM_MAX_MB=$((TOTAL_KB / 1024 - 2048))
[ "$MEM_MAX_MB" -lt 1024 ] && MEM_MAX_MB=1024
install -d "/etc/systemd/system/user-${AGENT_UID}.slice.d"
cat > "/etc/systemd/system/user-${AGENT_UID}.slice.d/50-sandbox.conf" << EOF
[Slice]
TasksMax=8192
MemoryMax=${MEM_MAX_MB}M
EOF
systemctl daemon-reload

# ── Shared-directory inode cache ─────────────────────────────────────────────
# virtiofsd on the host keeps one file descriptor per inode the guest has
# cached from a shared directory, and the guest keeps inodes cached while it
# has memory to spare. Tree walks over big workspaces exhausted the host's
# 1,048,576-fd limit after a week or two, and every open on the share then
# failed with "No such file or directory" until the VM was restarted.
# Two measures, both guest-side so they ship with the template and work the
# same under QEMU and vz:
#   - vfs_cache_pressure above its default of 100 makes memory reclaim take
#     dentries and inodes ahead of page cache, so the natural churn of a busy
#     guest releases host fds instead of hoarding them;
#   - sandbox-inode-cache.timer is the hard bound: trim-inode-cache.sh drops
#     the dentry/inode cache whenever the count passes its threshold.
# Like swap, this is a mitigation, not a prerequisite: a failure here is
# logged and provisioning continues, so a broken timer can never leave the
# guest without /tmp, swap or Docker.
cat > /etc/sysctl.d/50-sandbox-inode-cache.conf << EOF
# Written by code-vm (provision-system.sh). Each cached inode on a shared
# directory pins a virtiofsd fd on the host; reclaim them ahead of page cache.
vm.vfs_cache_pressure = 200
EOF
sysctl -q -p /etc/sysctl.d/50-sandbox-inode-cache.conf ||
    log "WARNING: could not apply vm.vfs_cache_pressure; the inode cache trim timer is the only bound"
systemctl enable sandbox-inode-cache.timer > /dev/null 2>&1 || true
systemctl start sandbox-inode-cache.timer ||
    log "WARNING: could not start sandbox-inode-cache.timer; the guest inode cache is unbounded (see trim-inode-cache.sh)"

# ── /tmp on disk ─────────────────────────────────────────────────────────────
# The stock image mounts /tmp as a tmpfs sized at half of RAM (tmp.mount, a
# static unit). Agent scratch written there — Claude Code's own scratchpad
# among it — then competes with the workload for memory: 3.7 GB of scratch on
# a 12 GB guest was what tipped a Gradle-plus-Testcontainers run into the OOM
# killer. On the root filesystem the same scratch is just disk, which
# systemd-tmpfiles still ages out (stock tmp.conf: 10 days).
#
# The mask is what persists across boots. Unmounting here as well makes it
# effective on this very boot: provisioning runs before anything
# sandbox-specific has touched /tmp, so the tmpfs is empty and unused. If it
# is busy, it is left alone (a lazy unmount would let its holders keep
# writing into an orphaned tmpfs) and takes effect on the next boot; the
# marker tells the integration suite which of the two happened.
#
# The mask's result is checked rather than assumed: the unmount below would
# make this boot look right even if the mask silently failed, and the tmpfs
# would be back on the next one.
systemctl mask tmp.mount > /dev/null 2>&1 || true
if [ "$(systemctl is-enabled tmp.mount 2> /dev/null || true)" != "masked" ]; then
    log "WARNING: could not mask tmp.mount; /tmp returns to tmpfs on the next boot"
fi
install -d -m 0755 /run/sandbox
rm -f /run/sandbox/tmp-unmount-deferred
if [ "$(findmnt -no FSTYPE /tmp 2> /dev/null || true)" = "tmpfs" ]; then
    if umount /tmp 2> /dev/null; then
        chmod 1777 /tmp
        log "/tmp: tmpfs unmounted; now on the root filesystem"
    else
        touch /run/sandbox/tmp-unmount-deferred
        log "/tmp: tmpfs is busy, stays until the next boot (tmp.mount is masked)"
    fi
fi

# ── Swap ─────────────────────────────────────────────────────────────────────
# The image ships without swap, so a memory burst goes straight to the OOM
# killer. That picks dockerd (highest oom_score_adj), the workload restarts
# it, and the loop leaves the guest unresponsive. A swapfile on the guest disk
# turns the burst into slowness instead. It also changes what the agent
# slice's MemoryMax above does: with swap present, the slice hitting its
# limit swaps (MemorySwapMax is unlimited) instead of being OOM-killed.
#
# SWAP_SIZE is a Lima-style size ("4GiB") validated on the host; "0B" means
# no swap. A wrong-sized swapfile is recreated so a config change takes
# effect on the next start. Swap is a mitigation, not a prerequisite, so
# failing to set it up is logged and provisioning continues.
SWAPFILE=/swapfile
SWAP_HAVE=0
[ -f "$SWAPFILE" ] && SWAP_HAVE=$(stat -c %s "$SWAPFILE")
swap_active() { swapon --show=NAME --noheadings | grep -qx "$SWAPFILE"; }
# The host bounds the value, so this only fails on a hand-edited provision.env.
# An unparseable size is not a request for no swap: keep whatever exists
# rather than delete it, and skip the reconcile below by wanting what we have.
if ! SWAP_WANT=$(numfmt --from=iec-i "${SWAP_SIZE%B}" 2> /dev/null); then
    log "WARNING: cannot parse SWAP_SIZE=${SWAP_SIZE}; leaving swap as it is"
    SWAP_WANT=$SWAP_HAVE
fi
if [ "$SWAP_WANT" -eq 0 ] || [ "$SWAP_HAVE" -ne "$SWAP_WANT" ]; then
    if [ -f "$SWAPFILE" ]; then
        if swap_active && ! swapoff "$SWAPFILE"; then
            log "WARNING: swapoff $SWAPFILE failed; keeping the existing $(numfmt --to=iec-i "$SWAP_HAVE")B swapfile"
        else
            rm -f "$SWAPFILE"
            SWAP_HAVE=0
        fi
    fi
fi
if [ "$SWAP_WANT" -ne 0 ] && [ "$SWAP_HAVE" -eq 0 ]; then
    log "Creating ${SWAP_SIZE} swapfile at $SWAPFILE"
    # fallocate is fine for ext4, which the image's root filesystem is.
    if fallocate -l "$SWAP_WANT" "$SWAPFILE" && chmod 0600 "$SWAPFILE" && mkswap -q "$SWAPFILE"; then
        SWAP_HAVE=$SWAP_WANT
    else
        log "WARNING: could not create the swapfile; the guest runs without swap"
        rm -f "$SWAPFILE"
    fi
fi
# Activate first, persist second: fstab mirrors what is actually working,
# not what was attempted. An entry for a swapfile that fails to activate
# would give every later boot a failing swap unit, and since the file would
# already be the right size, provisioning would never rebuild it either. So
# on activation failure the file goes too, and the next boot starts clean.
if [ "$SWAP_HAVE" -ne 0 ] && ! swap_active && ! swapon "$SWAPFILE"; then
    log "WARNING: swapon $SWAPFILE failed; removing it, the guest runs without swap"
    rm -f "$SWAPFILE"
    SWAP_HAVE=0
fi
if [ "$SWAP_HAVE" -eq 0 ]; then
    sed -i "\|^${SWAPFILE} |d" /etc/fstab
else
    grep -q "^${SWAPFILE} " /etc/fstab || echo "${SWAPFILE} none swap sw 0 0" >> /etc/fstab
fi

# ── Rootless Docker for the agent ────────────────────────────────────────────
# Lima's `mode: user` scripts run as limaadmin, so the agent's rootless setup is
# driven from here into the agent's own systemd user session.
if [ ! -S "/run/user/${AGENT_UID}/docker.sock" ]; then
    log "Setting up rootless Docker for $AGENT_USER"
    setpriv --reuid "$AGENT_UID" --regid "$AGENT_GID" --init-groups --reset-env \
        env HOME="/home/${AGENT_USER}" \
        USER="$AGENT_USER" \
        XDG_RUNTIME_DIR="/run/user/${AGENT_UID}" \
        PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin \
        CONTAINER_PROXY="$CONTAINER_PROXY" \
        bash /usr/local/lib/sandbox/provision-user-docker.sh
fi

# ── Boot sequence ────────────────────────────────────────────────────────────
# sandbox-boot.service is ordered after cloud-final.service so on later boots it
# runs only once provisioning has finished — provisioning needs unrestricted
# egress for apt and get.docker.com, and the firewall closes at the end of the
# boot sequence. Enabling a unit mid-boot does not queue it for this boot, so
# start it explicitly here too.
systemctl enable sandbox-boot.service > /dev/null 2>&1 || true
systemctl start --no-block sandbox-boot.service
# The early egress unit closes the agent's network from the next boot's
# sysinit onwards (see the unit). Starting it now too covers the rest of
# this boot, where the agent's lingering user manager is already up and the
# firewall is not yet built; init-firewall.sh replaces its rule later.
# A failed guard must fail closed: the agent's lingering user manager (and
# every unit the agent enabled under it) does not start without it, and
# agent-login-gate.sh refuses the agent's SSH logins while it is not active.
# Other accounts are untouched, so limaadmin can still get in to diagnose.
install -d "/etc/systemd/system/user@${AGENT_UID}.service.d"
cat > "/etc/systemd/system/user@${AGENT_UID}.service.d/50-sandbox-egress.conf" << EOF
[Unit]
Requires=sandbox-egress-early.service
After=sandbox-egress-early.service
EOF
LOGIN_GATE='account    required     pam_exec.so quiet /usr/local/lib/sandbox/agent-login-gate.sh'
if ! grep -qF 'agent-login-gate.sh' /etc/pam.d/sshd; then
    sed -i "/pam_nologin.so/a $LOGIN_GATE" /etc/pam.d/sshd
fi
grep -qF 'agent-login-gate.sh' /etc/pam.d/sshd
systemctl daemon-reload
systemctl enable sandbox-egress-early.service > /dev/null 2>&1 || true
systemctl start sandbox-egress-early.service

log "Provisioning complete"
