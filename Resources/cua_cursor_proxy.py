#!/usr/bin/python3
"""Sits between Ollie's brain (claude -p) and `cua-driver mcp`, passing every MCP line through.

Right after the MCP handshake it sends, on the same connection, the calls that keep Cua Driver's
agent cursor on screen for session "Ollie" (shown, never hidden when idle). Cua only accepts these
from the connection that owns the session, and the agent doesn't reliably make them itself.
Their replies are swallowed so the brain never sees them.

It also fixes one slip the agent keeps making: putting `session` inside a run_steps batch's steps instead
of on run_steps itself. Cua rejects the whole batch for that ("session differs from the batch's session"),
which cost a wasted step each time, so the label is moved to where Cua wants it.

Usage: cua_cursor_proxy.py <cua-driver path> [args for cua-driver...]
"""
import json
import os
import subprocess
import sys
import threading

SESSION = os.environ.get("OLLIE_CUA_SESSION", "Ollie")  # override only for testing
SETUP = [
    ("set_agent_cursor_enabled", {"session": SESSION, "enabled": True}),
    ("set_agent_cursor_motion", {"session": SESSION, "idle_hide_ms": 0}),
]
OWN_IDS = {f"ollie-cursor-{i}" for i in range(len(SETUP))}


def log(msg):
    sys.stderr.write(f"cua_cursor_proxy: {msg}\n")
    sys.stderr.flush()


def fix_batch(line: bytes) -> bytes:
    """run_steps with `session` on the steps but not on the batch: hoist it. Anything else is left alone."""
    if b"run_steps" not in line:
        return line
    try:
        msg = json.loads(line)
        params = msg.get("params") or {}
        if msg.get("method") != "tools/call" or params.get("name") != "run_steps":
            return line
        args = params.get("arguments")
        steps = args.get("steps") if isinstance(args, dict) else None
        if not isinstance(steps, list):
            return line
        changed = False
        if not args.get("session"):
            args["session"] = SESSION
            changed = True
        for step in steps:
            inner = step.get("args") if isinstance(step, dict) else None
            if isinstance(inner, dict) and "session" in inner:
                del inner["session"]
                changed = True
        return (json.dumps(msg) + "\n").encode() if changed else line
    except (ValueError, AttributeError, TypeError):
        return line


def main():
    child = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    out = sys.stdout.buffer
    lock = threading.Lock()

    def send_child(data: bytes):
        with lock:
            child.stdin.write(data)
            child.stdin.flush()

    def pump_out():
        for line in child.stdout:
            if b"ollie-cursor-" in line[:200]:
                try:
                    msg = json.loads(line)
                    if msg.get("id") in OWN_IDS:
                        if "error" in msg or '"refused"' in line.decode("utf-8", "replace"):
                            log(f"{msg.get('id')}: {line[:300]!r}")
                        continue
                except ValueError:
                    pass
            out.write(line)
            out.flush()

    reader = threading.Thread(target=pump_out, daemon=True)
    reader.start()

    try:
        for line in sys.stdin.buffer:
            line = fix_batch(line)
            send_child(line)
            if b"notifications/initialized" in line:
                for i, (tool, args) in enumerate(SETUP):
                    req = {"jsonrpc": "2.0", "id": f"ollie-cursor-{i}", "method": "tools/call",
                           "params": {"name": tool, "arguments": args}}
                    send_child((json.dumps(req) + "\n").encode())
    except (BrokenPipeError, OSError):
        pass
    finally:
        try:
            child.stdin.close()
        except OSError:
            pass
    child.wait()
    reader.join(timeout=2)
    sys.exit(child.returncode or 0)


if __name__ == "__main__":
    main()
