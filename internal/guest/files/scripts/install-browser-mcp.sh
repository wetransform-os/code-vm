#!/bin/bash
###############################################################################
# install-browser-mcp.sh — install the pinned Playwright MCP server, its own
# Node and the Chromium it drives under /opt/playwright-mcp
#
# Runs as root from sandbox-browser-install.service, which sandbox-boot.sh
# starts without waiting once the boot sequence is complete, so the download
# (~150 MB on a VM's first boot) never delays `code-vm start`. A failure exits
# non-zero, which fails that unit and nothing else: boot is already done, and
# the previous install stays active.
#
# No downloaded code runs as root. Node (through mise), npm, the package and
# Playwright's browser download all run in fetch-browser-mcp.sh as the system
# user sandbox-browser, which the firewall confines to Squid like every uid but
# root, _apt and proxy. Root only checks what came back, copies it into a tree
# of its own, sets ownership and modes, and swaps a symlink.
#
# Layout: every version lives in /opt/playwright-mcp-<mcp>-node<node>-<lock>,
# and /opt/playwright-mcp is a symlink to the active one, replaced by rename.
# The launcher (sandbox-browser-mcp) only ever sees a complete install, and
# the previous version stays on disk for sessions that started on it.
#
# Pins: the MCP package and every transitive dependency come from the
# package.json and package-lock.json that ship with code-vm (PKG_DIR below,
# installed with `npm ci`); Node is pinned here. <lock> is a prefix of the
# lockfile's sha256, so a lockfile-only change installs afresh.
#
# BROWSER_MCP_VERSION overrides the MCP pin and installs that bare version
# without the lockfile. It exists for the integration suite's failure tests;
# the installer only ever runs as root.
###############################################################################
set -euo pipefail
umask 022
PATH=/usr/local/bin:/usr/bin:/bin

log() { echo "[browser-install] $*"; }

# Everything below runs under the lock, so a manual run waits for the unit's
# (and vice versa) instead of racing it over the staging and target paths.
# The fetch child does not inherit fd 9 (9>&- below): downloaded code could
# otherwise `flock -u 9` and release it mid-run. The lock lives where only
# root can create files (/run/lock is world-writable).
exec 9> /run/sandbox-browser-install.lock
flock 9

# renovate: datasource=node-version depName=node
NODE_VERSION=26.14.0

# The path is defined in internal/guest/embed.go (BrowserMCPPackageDir).
PKG_DIR=/usr/local/share/sandbox-browser-mcp

if [ -n "${BROWSER_MCP_VERSION:-}" ]; then
    VERSION=$BROWSER_MCP_VERSION
    LOCKSUM=nolock
else
    VERSION=$(jq -er '.dependencies["@playwright/mcp"]' "$PKG_DIR/package.json") || {
        log "ERROR: $PKG_DIR/package.json pins no @playwright/mcp"
        exit 1
    }
    LOCKED=$(jq -er '.packages["node_modules/@playwright/mcp"].version' "$PKG_DIR/package-lock.json") || LOCKED=
    if [ "$LOCKED" != "$VERSION" ]; then
        log "ERROR: $PKG_DIR/package-lock.json does not lock @playwright/mcp $VERSION"
        exit 1
    fi
    LOCKSUM=$(sha256sum "$PKG_DIR/package-lock.json" | cut -c1-12)
fi
PREFIX=/opt/playwright-mcp
TARGET=$PREFIX-$VERSION-node$NODE_VERSION-$LOCKSUM
MARKER="$VERSION node$NODE_VERSION lock$LOCKSUM"
FETCH_USER=sandbox-browser
# Root-owned, like every path component above the two directories the fetch
# user may write (see below). The fetch user owns no directory outside them:
# the owner of a directory can rename or replace anything in it, root's
# entries included.
FETCH_ROOT=/var/lib/sandbox-browser-fetch

ACTIVE=$(cat "$PREFIX/.version" 2> /dev/null || true)
if [ "$ACTIVE" = "$MARKER" ]; then
    log "Playwright MCP $VERSION with Node $NODE_VERSION (lock $LOCKSUM) is already installed"
    exit 0
fi

# Root copies files the fetch user wrote. A hard link to a file that user does
# not own would make that copy publish it, and only this sysctl rules such
# links out. Ubuntu enables it by default; refuse to run without it.
if [ "$(cat /proc/sys/fs/protected_hardlinks 2> /dev/null)" != 1 ]; then
    log "ERROR: fs.protected_hardlinks is not 1; refusing to copy files the fetch user wrote"
    exit 1
fi

# Whatever the fetch started must be gone before root reads or removes its
# tree, or a leftover process could swap a file for a symlink between a
# check and an open. Nothing else runs as this user.
kill_fetch_user() {
    while pkill -KILL -u "$FETCH_USER"; do sleep 0.2; done
}

# Staging a crashed run left behind. Nothing else can be using it: the lock.
kill_fetch_user
install -d -m 0755 -o root -g root "$FETCH_ROOT"
rm -rf "$FETCH_ROOT"/stage.* "$PREFIX"-*.new.*

# FETCH is root's (0755, from a root-owned parent). The fetch user gets
# FETCH/out for the result and FETCH/work for its caches and mise, and
# cannot replace either with a symlink: root then reads FETCH/out without
# ever following a path the fetch user controls. FETCH/pkg holds root's copy
# of the package files, so the fetch installs exactly the lockfile hashed
# above.
FETCH=$(mktemp -d "$FETCH_ROOT/stage.XXXXXXXX")
chmod 0755 "$FETCH"
WRAP=
cleanup() {
    kill_fetch_user
    rm -rf "$FETCH" ${WRAP:+"$WRAP"}
}
trap cleanup EXIT
mkdir "$FETCH/out" "$FETCH/work"
chown "$FETCH_USER:" "$FETCH/out" "$FETCH/work"
if [ "$LOCKSUM" != nolock ]; then
    mkdir "$FETCH/pkg"
    cp "$PKG_DIR/package.json" "$PKG_DIR/package-lock.json" "$FETCH/pkg/"
    if [ "$(sha256sum "$FETCH/pkg/package-lock.json" | cut -c1-12)" != "$LOCKSUM" ]; then
        log "ERROR: $PKG_DIR/package-lock.json changed during the install; rerun"
        exit 1
    fi
fi

# The active Node is reused when only the MCP pin or the lockfile changed.
REUSE=()
case "$ACTIVE" in
    *" node$NODE_VERSION "*) REUSE=("$(readlink -f "$PREFIX")/node-dist") ;;
esac

# setsid and </dev/null: the fetch gets no controlling terminal, so the code it
# runs cannot push input into the terminal of whoever ran this (TIOCSTI).
# -w waits for the fetch and returns its exit status. HOME is the per-run work
# directory, so no dotfile the downloaded code writes (~/.npmrc, ~/.curlrc)
# reaches a later install.
log "Fetching Playwright MCP $VERSION with Node $NODE_VERSION as $FETCH_USER"
setsid -w setpriv --reuid "$FETCH_USER" --regid "$FETCH_USER" --clear-groups \
    env -i \
    HOME="$FETCH/work" \
    PATH=/usr/local/bin:/usr/bin:/bin \
    http_proxy=http://localhost:3128 \
    https_proxy=http://localhost:3128 \
    no_proxy=localhost,127.0.0.1 \
    /usr/local/lib/sandbox/fetch-browser-mcp.sh "$FETCH" "$VERSION" "$NODE_VERSION" "${REUSE[@]}" < /dev/null 9>&-

kill_fetch_user
# Cannot fail given the ownership above; checked because everything below
# depends on it.
if [ ! -d "$FETCH/out" ] || [ -L "$FETCH/out" ]; then
    log "ERROR: $FETCH/out is no longer a plain directory"
    exit 1
fi

# Copied, not renamed: the fetch user keeps no handle on the tree root owns.
# cp -a copies symlinks as links, never what they point at. It also gives the
# copy out/'s own mode, which the fetch user chose, and the files keep theirs
# until the chmod below; the copy is made inside a root-only (0700) directory,
# so nobody else can reach any of it before then, whatever the modes are.
WRAP=$(mktemp -d "$TARGET.new.XXXXXXXX")
STAGE=$WRAP/tree
cp -a --no-preserve=ownership "$FETCH/out" "$STAGE"

# Every symlink must resolve inside the tree. One that leaves it, say for a
# file left world-writable in /tmp or one in the agent's home, would make the
# published install run code root never copied or locked, and the checks
# below follow links. Nobody else can reach the tree while this runs.
# Whatever the fetch left as the version marker goes first: the installer
# writes its own below, and a link there must not fail an otherwise sound
# fetch. rm removes a symlink without following it.
rm -rf "$STAGE/.version"
# %q, not %s: a name made only of newlines would print as newlines, which
# the command substitution strips, and the escape would go unreported.
ESCAPES=$(find "$STAGE" -type l -print0 | while IFS= read -r -d '' l; do
    case "$(readlink -m -- "$l")" in
        "$STAGE" | "$STAGE"/*) ;;
        *) printf '%q\n' "${l#"$STAGE"/}" ;;
    esac
done)
if [ -n "$ESCAPES" ]; then
    log "ERROR: the fetch produced symlinks that point outside the install: $(echo "$ESCAPES" | tr '\n' ' ')"
    exit 1
fi

for f in node/bin/node node_modules/@playwright/mcp/cli.js; do
    if [ ! -f "$STAGE/$f" ]; then
        log "ERROR: the fetch produced no $f"
        exit 1
    fi
done
if [ -z "$(find "$STAGE/browsers" -type f -name chrome -perm -u+x -print -quit 2> /dev/null)" ]; then
    log "ERROR: the fetch produced no Chromium executable"
    exit 1
fi
# The fetched marker was removed before the escape check, so this
# redirection cannot follow a symlink and have root write through it.
echo "$MARKER" > "$STAGE/.version"

# Readable and executable by everyone, writable by root alone, and no
# set-id bit survives from the downloaded tree.
chown -R root:root "$STAGE"
chmod 0755 "$STAGE"
chmod -R u+rwX,go+rX,go-w,ug-s "$STAGE"

# TARGET cannot be active (the version check above would have exited) and no
# other run is in flight (the lock), so a leftover one is safe to replace.
rm -rf "$TARGET"
mv -T "$STAGE" "$TARGET"
rmdir "$WRAP"
WRAP=
# Sessions started on the version being replaced resolved its directory once
# (see the launcher) and keep running from it, so it stays until the next
# install. Anything older goes.
PREVIOUS=$(readlink -e "$PREFIX" || true)
ln -sfn "$(basename "$TARGET")" "$PREFIX.link.tmp"
mv -T "$PREFIX.link.tmp" "$PREFIX"

for d in "$PREFIX"-*; do
    [ "$d" = "$TARGET" ] || [ "$d" = "$PREVIOUS" ] || rm -rf "$d"
done

log "Playwright MCP $VERSION with Node $NODE_VERSION installed at $TARGET"
