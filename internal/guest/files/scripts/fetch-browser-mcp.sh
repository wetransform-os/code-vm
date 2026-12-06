#!/bin/bash
###############################################################################
# fetch-browser-mcp.sh — download Node, Playwright MCP and Chromium, unprivileged
#
# Usage: fetch-browser-mcp.sh STAGE MCP_VERSION NODE_VERSION [REUSE_NODE_DIR]
#
# Runs as the system user sandbox-browser, started by install-browser-mcp.sh
# with a clean environment and the proxy set. Every download of the browser
# install happens here, and so does every piece of downloaded code that runs
# during it (mise's Node, npm, Playwright's CLI): never as root. The result
# goes to STAGE/out, which root then copies, checks and takes ownership of.
# STAGE itself is root's; this user may write only STAGE/out and STAGE/work
# (caches, mise), both created by root. STAGE/pkg, when present, is root's
# copy of the shipped package.json and package-lock.json: the package is then
# installed with `npm ci` from that lockfile, and MCP_VERSION is the version
# it pins. Without it (the installer's BROWSER_MCP_VERSION override), the bare
# MCP_VERSION is installed. STAGE/out holds:
#
#   node-dist/   the Node distribution (reused from REUSE_NODE_DIR if given)
#   node         -> node-dist
#   package.json, package-lock.json (lockfile installs only)
#   node_modules/@playwright/mcp and its dependencies
#   browsers/    the Chromium build the MCP server launches
###############################################################################
set -euo pipefail

STAGE=$1
MCP_VERSION=$2
NODE_VERSION=$3
REUSE_NODE_DIR=${4:-}
OUT=$STAGE/out
WORK=$STAGE/work

log() { echo "[browser-fetch] $*"; }

# Every relative path any tool here resolves lands in the stage, never in
# whatever directory the installer was started from.
cd "$WORK"

# A bad pin fails here, before anything is downloaded.
# The per-version document is a few KB (the full packument is several MB) and
# is a 404 for a version that does not exist.
if ! curl -fsS --max-time 30 "https://registry.npmjs.org/@playwright%2fmcp/$MCP_VERSION" |
    jq -e --arg v "$MCP_VERSION" '.version == $v' > /dev/null; then
    log "ERROR: @playwright/mcp $MCP_VERSION is not on the npm registry, or the registry is unreachable"
    exit 1
fi

mkdir -p "$OUT/node-dist"
if [ -n "$REUSE_NODE_DIR" ]; then
    log "Reusing Node $NODE_VERSION from the active install"
    cp -a "$REUSE_NODE_DIR/." "$OUT/node-dist/"
else
    log "Installing Node $NODE_VERSION"
    # Every mise directory points into the stage, so nothing of the agent's
    # (or anyone's) mise setup is read, and nothing outlives the run. The
    # global config file does not exist (mise cannot parse /dev/null as one).
    env MISE_DATA_DIR="$WORK/mise" \
        MISE_CACHE_DIR="$WORK/mise-cache" \
        MISE_CONFIG_DIR="$WORK/mise-config" \
        MISE_STATE_DIR="$WORK/mise-state" \
        MISE_GLOBAL_CONFIG_FILE="$WORK/mise-config/config.toml" \
        mise install --quiet "node@$NODE_VERSION"
    cp -a "$WORK/mise/installs/node/$NODE_VERSION/." "$OUT/node-dist/"
fi
ln -s node-dist "$OUT/node"

# npm's `#!/usr/bin/env node` must find this Node; there is no other.
export PATH="$OUT/node/bin:$PATH"

NPM_FLAGS=(--prefix "$OUT" --ignore-scripts --no-audit --no-fund --no-update-notifier
    --fetch-timeout=60000 --fetch-retries=1 --cache "$WORK/npm-cache")
if [ -f "$STAGE/pkg/package-lock.json" ]; then
    # Every dependency at the version and integrity hash the lockfile pins.
    log "Installing @playwright/mcp $MCP_VERSION from the lockfile"
    cp "$STAGE/pkg/package.json" "$STAGE/pkg/package-lock.json" "$OUT/"
    npm ci "${NPM_FLAGS[@]}"
else
    log "Installing @playwright/mcp $MCP_VERSION (no lockfile)"
    npm install "${NPM_FLAGS[@]}" "@playwright/mcp@$MCP_VERSION"
fi

# `--browser chromium` runs the full Chrome for Testing build, not the
# headless shell, so only the former is needed.
log "Installing Chromium"
PLAYWRIGHT_BROWSERS_PATH="$OUT/browsers" \
    node "$OUT/node_modules/playwright-core/cli.js" install --no-shell --no-progress chromium
