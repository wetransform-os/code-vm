#!/bin/bash
# Registers the browser MCP server for Claude Code in ~/.claude.json.
#
# Runs as the agent (lock-settings.sh drops privileges with setpriv); root
# never touches this file. The file is large, written by a live Claude Code
# session, and not ours: it is only ever replaced after a complete, validated
# merge, and an already-correct file is not rewritten at all.
set -euo pipefail
umask 077

# The launcher path is defined in internal/guest/embed.go (BrowserMCPLauncher).
ENTRY='{"type":"stdio","command":"/usr/local/bin/sandbox-browser-mcp","args":[],"env":{}}'
F="$HOME/.claude.json"
MAX_BYTES=$((64 * 1024 * 1024))

warn() { echo "[register-browser-mcp] WARNING: $*" >&2; }

TMP=""
cleanup() {
    if [ -n "$TMP" ]; then
        rm -f -- "$TMP" "$TMP.in"
    fi
}
trap cleanup EXIT

if [ ! -e "$F" ] && [ ! -L "$F" ]; then
    TMP="$(mktemp "$HOME/.claude.json.XXXXXX")"
    jq -n --argjson e "$ENTRY" '{mcpServers: {browser: $e}}' > "$TMP"
    [ -s "$TMP" ] || {
        warn "could not build ~/.claude.json"
        exit 0
    }
    mv -T -- "$TMP" "$F"
    exit 0
fi

# Not a plain regular file (symlink, FIFO, directory): leave it alone.
if [ ! -f "$F" ] || [ -L "$F" ]; then
    warn "$F is not a regular file; leaving it alone"
    exit 0
fi
if [ "$(stat -c %s -- "$F")" -gt "$MAX_BYTES" ]; then
    warn "$F is larger than 64 MiB; leaving it alone"
    exit 0
fi

# The checks above are only a fast path: the file can be swapped between them
# and this read. nofollow refuses a symlink, nonblock makes a FIFO read empty
# (rejected below as not one object) instead of hanging, and the byte cap
# bounds whatever is read.
TMP="$(mktemp "$HOME/.claude.json.XXXXXX")"
if ! dd if="$F" of="$TMP.in" iflag=nonblock,nofollow,count_bytes \
    count=$((MAX_BYTES + 1)) bs=1M status=none 2> /dev/null; then
    warn "$F could not be read; leaving it alone"
    exit 0
fi
if [ "$(stat -c %s -- "$TMP.in")" -gt "$MAX_BYTES" ]; then
    warn "$F is larger than 64 MiB; leaving it alone"
    exit 0
fi

# One jq pass over the snapshot validates and decides. -s makes an empty file
# an empty array (length 0) rather than silent success.
if ! ACTION="$(jq -rs --argjson e "$ENTRY" '
    if length == 1 and (.[0] | type == "object")
    then (if (.[0].mcpServers | if type == "object" then .browser else null end) == $e
          then "same" else "merge" end)
    else "invalid" end' "$TMP.in" 2> /dev/null)"; then
    warn "$F is not valid JSON; leaving it alone"
    exit 0
fi

case "$ACTION" in
    same) exit 0 ;;
    merge) ;;
    *)
        warn "$F is not a single JSON object; leaving it alone"
        exit 0
        ;;
esac

jq --argjson e "$ENTRY" \
    '.mcpServers = ((.mcpServers | if type == "object" then . else {} end) + {browser: $e})' \
    "$TMP.in" > "$TMP"
[ -s "$TMP" ] || {
    warn "merge produced no output; leaving $F alone"
    exit 0
}
mv -T -- "$TMP" "$F"
