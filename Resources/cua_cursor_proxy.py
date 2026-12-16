#!/usr/bin/python3
"""Sits between Ollie's brain (claude -p) and `cua-driver mcp`, passing every MCP line through.

Right after the MCP handshake it sends, on the same connection, the calls that keep Cua Driver's
agent cursor on screen for session "Ollie" (shown, never hidden when idle). Cua only accepts these
from the connection that owns the session, and the agent doesn't reliably make them itself.
Their replies are swallowed so the brain never sees them.

It also applies Ollie's cursor settings (menu → Cursor: speed, motion style, drift, effects, the "Ollie" label).
Ollie writes them to cursor.json in its working folder (OLLIE_CURSOR_PREFS overrides the path); this proxy applies
them after the handshake and again whenever the file changes, on this same connection. A `preview` number that
goes up moves the agent cursor (only the on-screen overlay, never the real pointer) along the file's `path`.

It also fixes one slip the agent keeps making: putting `session` inside a run_steps batch's steps instead
of on run_steps itself. Cua rejects the whole batch for that ("session differs from the batch's session"),
which cost a wasted step each time, so the label is moved to where Cua wants it.

Usage: cua_cursor_proxy.py <cua-driver path> [args for cua-driver...]
"""
import json
import os
import re
import subprocess
import sys
import threading
import time

SESSION = os.environ.get("OLLIE_CUA_SESSION", "Ollie")  # override only for testing
SETUP = [
    ("set_agent_cursor_enabled", {"session": SESSION, "enabled": True}),
    ("set_agent_cursor_motion", {"session": SESSION, "idle_hide_ms": 0}),
]
PREFS = os.environ.get("OLLIE_CURSOR_PREFS",
                       os.path.expanduser("~/Library/Application Support/Ollie/cursor.json"))


# The power guard for clicks (Dec 16 audit). The brain's PreToolUse hook (power_guard.py) sees every Bash command,
# key and menu path, but a click names only an element token ("s00000010:4"), so clicking the Apple menu's Sleep,
# Restart…, Shut Down…, Lock Screen or Log Out… got past it. This proxy sees every accessibility tree Cua sends back,
# so it remembers which tokens are those menu items and refuses a click on one unless the user's own words for the
# task (the guard's said-file) ask for it.
SAID = os.environ.get("OLLIE_GUARD_SAID", os.path.join(os.path.dirname(PREFS), "guard", "said.txt"))
POWER_ITEMS = [("sleep", r"sleep"), ("restart", r"restart"), ("shutdown", r"shut down"),
               ("lock", r"lock screen"), ("logout", r"log out\b.*")]
TOKEN = re.compile(r"^s\d+:\d+$")
ITEM = re.compile(r'\[(\d+)\] AXMenuItem "([^"\n]*)"')
power_tokens = {}  # element token -> kind ("sleep", …), from trees Cua returned


def item_kind(label):
    t = label.strip().lower().rstrip(".…").strip()
    for kind, pat in POWER_ITEMS:
        if re.fullmatch(pat, t):
            return kind
    return None


def strings(o, depth=0):
    """Every string in a JSON value, opening strings that are JSON themselves (Cua's results are text-wrapped JSON)."""
    if depth > 6:
        return
    if isinstance(o, str):
        yield o
        if o[:1] in "{[" and len(o) < 8_000_000:
            try:
                yield from strings(json.loads(o), depth + 1)
            except ValueError:
                pass
    elif isinstance(o, dict):
        for v in o.values():
            yield from strings(v, depth + 1)
    elif isinstance(o, list):
        for v in o:
            yield from strings(v, depth + 1)


def note_trees(msg):
    """Remember the tokens of power menu items in any tree in this reply."""
    def walk(o, depth=0):
        if depth > 8:
            return
        if isinstance(o, str) and o[:1] == "{" and "AXMenuItem" in o:
            try:
                o = json.loads(o)
            except ValueError:
                return
        if isinstance(o, dict):
            snap = o.get("snapshot_id")
            tree = o.get("tree_markdown")
            if isinstance(snap, str) and isinstance(tree, str) and "AXMenuItem" in tree:
                for n, label in ITEM.findall(tree):
                    kind = item_kind(label)
                    if kind:
                        power_tokens[f"{snap}:{n}"] = kind
            for v in o.values():
                walk(v, depth + 1)
        elif isinstance(o, list):
            for v in o:
                walk(v, depth + 1)
    walk(msg)
    if len(power_tokens) > 400:
        for k in list(power_tokens)[:200]:
            del power_tokens[k]


def guard_click(msg):
    """None = pass it on; else the reason a click on a power menu item is refused."""
    if not power_tokens or msg.get("method") != "tools/call":
        return None
    params = msg.get("params") or {}
    if params.get("name") not in ("click", "double_click", "right_click", "run_steps", "run_script", "set_value"):
        return None
    kinds = {power_tokens[s] for s in strings(params.get("arguments")) if TOKEN.match(s) and s in power_tokens}
    if not kinds:
        return None
    said = ""
    try:
        import power_guard
        said = power_guard.read_said(SAID)[0]
        allowed = all(power_guard.permits(k, said) for k in kinds)
    except Exception as e:  # no said-file or no guard: a power click is refused
        log(f"guard: {e!r}")
        allowed = False
    if allowed:
        return None
    kind = sorted(kinds)[0]
    what = {"shutdown": "shut down the Mac", "restart": "restart the Mac", "sleep": "put the Mac to sleep",
            "lock": "lock the Mac", "logout": "log the user out"}[kind]
    try:
        with open(os.path.expanduser("~/Library/Logs/Ollie-guard.log"), "a", encoding="utf-8") as f:
            f.write(time.strftime("%Y-%m-%dT%H:%M:%S") + f" blocked click on a {kind} menu item: " +
                    json.dumps(params)[:300] + "\n")
    except OSError:
        pass
    return (f"Blocked by Ollie's guard: that menu item would {what}, and the user didn't ask for that. Ollie never "
            "shuts down, restarts, sleeps, locks or logs out the Mac on its own. Don't try another way.")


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


def read_prefs():
    try:
        with open(PREFS) as f:
            p = json.load(f)
        return p if isinstance(p, dict) else None
    except (OSError, ValueError):
        return None


def main():
    child = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    out = sys.stdout.buffer
    out_lock = threading.Lock()
    lock = threading.Lock()
    waiting = {}  # id of one of our own calls -> Event set when its reply comes
    counter = [0]

    def send_child(data: bytes):
        with lock:
            child.stdin.write(data)
            child.stdin.flush()

    def call(tool, args, wait=0.0):
        """One of our own tools/call requests; its reply never reaches the brain."""
        counter[0] += 1
        rid = f"ollie-cursor-{counter[0]}"
        ev = threading.Event()
        waiting[rid] = ev
        req = {"jsonrpc": "2.0", "id": rid, "method": "tools/call", "params": {"name": tool, "arguments": args}}
        try:
            send_child((json.dumps(req) + "\n").encode())
        except (BrokenPipeError, OSError):
            return
        if wait:
            ev.wait(wait)

    def pump_out():
        for line in child.stdout:
            if b"ollie-cursor-" in line[:200]:
                try:
                    msg = json.loads(line)
                    rid = msg.get("id")
                    if isinstance(rid, str) and rid.startswith("ollie-cursor-"):
                        if "error" in msg or '"isError":true' in line.decode("utf-8", "replace").replace(" ", ""):
                            log(f"{rid}: {line[:300]!r}")
                        ev = waiting.pop(rid, None)
                        if ev:
                            ev.set()
                        continue
                except ValueError:
                    pass
            if b"AXMenuItem" in line:
                try:
                    note_trees(json.loads(line))
                except (ValueError, RecursionError):
                    pass
            with out_lock:
                out.write(line)
                out.flush()

    reader = threading.Thread(target=pump_out, daemon=True)
    reader.start()

    def apply_prefs(p, last):
        """Send what changed since `last` (None = everything). Returns what was applied."""
        motion = p.get("motion")
        if isinstance(motion, dict) and (last is None or motion != last.get("motion")):
            args = dict(motion)
            args["session"] = SESSION
            args["idle_hide_ms"] = 0  # never hide (see SETUP)
            call("set_agent_cursor_motion", args)
        badge = p.get("badge")
        if isinstance(badge, bool) and (last is None or badge != last.get("badge")):
            call("set_agent_cursor_badge", {"session": SESSION, "show_session_label": badge})
        return p

    def preview(path):
        # Waits for each move to land before the next, so the motion style shows whole.
        for pt in path[:8]:
            if isinstance(pt, list) and len(pt) == 2:
                call("move_cursor", {"session": SESSION, "x": pt[0], "y": pt[1]}, wait=5)
                time.sleep(0.25)

    def watch_prefs():
        last = apply_prefs(read_prefs() or {}, None)
        seen_preview = last.get("preview", 0)
        stamp = None
        while child.poll() is None:
            time.sleep(0.4)
            try:
                st = os.stat(PREFS)
                now = (st.st_mtime_ns, st.st_size)
            except OSError:
                continue
            if now == stamp:
                continue
            stamp = now
            p = read_prefs()
            if p is None:
                continue
            last = apply_prefs(p, last)
            n = p.get("preview", 0)
            if isinstance(n, (int, float)) and n > seen_preview and isinstance(p.get("path"), list):
                threading.Thread(target=preview, args=(p["path"],), daemon=True).start()
            seen_preview = n if isinstance(n, (int, float)) else seen_preview

    try:
        for line in sys.stdin.buffer:
            line = fix_batch(line)
            if power_tokens and b"tools/call" in line:
                try:
                    msg = json.loads(line)
                    why = guard_click(msg)
                except (ValueError, AttributeError, TypeError):
                    why = None
                if why:
                    reply = {"jsonrpc": "2.0", "id": msg.get("id"),
                             "result": {"content": [{"type": "text", "text": why}], "isError": True}}
                    with out_lock:
                        out.write((json.dumps(reply) + "\n").encode())
                        out.flush()
                    continue
            send_child(line)
            if b"notifications/initialized" in line:
                for tool, args in SETUP:
                    call(tool, args)
                threading.Thread(target=watch_prefs, daemon=True).start()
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
