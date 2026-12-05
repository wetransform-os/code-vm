#!/usr/bin/env python3
"""End-to-end smoke test for the sandbox's browser MCP server.

Runs inside the guest as the agent, standard library only (use `python3 -I`).
Speaks newline-delimited JSON-RPC (the MCP stdio transport) to the launcher.

    browser-mcp-smoke.py URL [--expect-text TEXT] [--click NAME --expect-after-click TEXT]
                         [--expect-error]

--click presses the button named NAME (found by its ref in the snapshot) and
then requires TEXT in a fresh snapshot. --expect-error requires the navigation
to fail with a Chromium network error (net::ERR_...).

Exits 0 when every expectation holds; otherwise prints the reason and exits 1.
"""

import argparse
import json
import os
import re
import select
import subprocess
import sys
import time

LAUNCHER = "/usr/local/bin/sandbox-browser-mcp"
CALL_TIMEOUT = 60


class Failure(Exception):
    pass


class Client:
    def __init__(self):
        self.proc = subprocess.Popen(
            [LAUNCHER],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        self.buf = b""
        self.next_id = 0

    def send(self, msg):
        self.proc.stdin.write(json.dumps(msg).encode() + b"\n")
        self.proc.stdin.flush()

    def notify(self, method, params=None):
        msg = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            msg["params"] = params
        self.send(msg)

    def _line(self, deadline):
        fd = self.proc.stdout.fileno()
        while b"\n" not in self.buf:
            left = deadline - time.monotonic()
            if left <= 0:
                raise Failure("timed out after %ds" % CALL_TIMEOUT)
            ready, _, _ = select.select([fd], [], [], left)
            if not ready:
                continue
            chunk = os.read(fd, 65536)
            if not chunk:
                raise Failure("launcher closed its output (exit %s)" % self.proc.poll())
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return line

    def call(self, method, params=None):
        self.next_id += 1
        want = self.next_id
        msg = {"jsonrpc": "2.0", "id": want, "method": method}
        if params is not None:
            msg["params"] = params
        self.send(msg)
        deadline = time.monotonic() + CALL_TIMEOUT
        while True:
            line = self._line(deadline).strip()
            if not line:
                continue
            try:
                reply = json.loads(line)
            except ValueError:
                raise Failure("non-JSON output from launcher: %r" % line[:200])
            if reply.get("id") != want:
                continue  # a notification or log message
            if "error" in reply:
                raise Failure("%s failed: %s" % (method, reply["error"]))
            return reply["result"]

    def close(self):
        try:
            self.proc.stdin.close()
        except OSError:
            pass
        self.proc.terminate()
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()


def text_of(result):
    return "\n".join(
        c.get("text", "") for c in result.get("content", []) if c.get("type") == "text"
    )


def run(args):
    c = Client()
    try:
        c.call(
            "initialize",
            {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "browser-mcp-smoke", "version": "1"},
            },
        )
        c.notify("notifications/initialized")

        names = {t["name"] for t in c.call("tools/list")["tools"]}
        for need in ("browser_navigate", "browser_take_screenshot", "browser_snapshot", "browser_click"):
            if need not in names:
                raise Failure("tool %s missing (have: %s)" % (need, sorted(names)))

        nav = c.call("tools/call", {"name": "browser_navigate", "arguments": {"url": args.url}})
        if args.expect_error:
            if "net::ERR_" in text_of(nav):
                return
            raise Failure("expected an error navigating to %s, got: %s" % (args.url, text_of(nav)[:300]))
        if nav.get("isError"):
            raise Failure("navigation to %s failed: %s" % (args.url, text_of(nav)[:300]))

        snap = c.call("tools/call", {"name": "browser_snapshot", "arguments": {}})
        text = text_of(snap)
        if args.expect_text and args.expect_text not in text:
            raise Failure("snapshot lacks %r: %s" % (args.expect_text, text[:500]))

        if args.click:
            m = re.search(r'button "%s"[^\n]*\[ref=([^\]]+)\]' % re.escape(args.click), text)
            if not m:
                raise Failure("no button %r in the snapshot: %s" % (args.click, text[:500]))
            click = c.call(
                "tools/call",
                {
                    "name": "browser_click",
                    "arguments": {"element": "%s button" % args.click, "target": m.group(1)},
                },
            )
            if click.get("isError"):
                raise Failure("clicking %r failed: %s" % (args.click, text_of(click)[:300]))
            after = text_of(c.call("tools/call", {"name": "browser_snapshot", "arguments": {}}))
            if args.expect_after_click not in after:
                raise Failure(
                    "after the click the snapshot lacks %r: %s" % (args.expect_after_click, after[:500])
                )

        shot = c.call("tools/call", {"name": "browser_take_screenshot", "arguments": {}})
        if not any(
            i.get("type") == "image" and i.get("data") for i in shot.get("content", [])
        ):
            raise Failure("screenshot returned no image: %s" % text_of(shot)[:300])
    finally:
        c.close()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("url")
    p.add_argument("--expect-text")
    p.add_argument("--click")
    p.add_argument("--expect-after-click")
    p.add_argument("--expect-error", action="store_true")
    args = p.parse_args()
    if bool(args.click) != bool(args.expect_after_click):
        p.error("--click and --expect-after-click go together")
    try:
        run(args)
    except Failure as e:
        print("FAIL: %s" % e)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
