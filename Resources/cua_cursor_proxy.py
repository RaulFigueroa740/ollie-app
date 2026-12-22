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

Clicks that miss are retried here, so the brain never spends a model step (1.5-4 s) on them (Dec 16):
- "session 'Ollie' has ended": Cua never revives an ended name by itself, and that error cost 60+ failed steps in
  the log. The session is started again (cursor settings re-applied) and the call re-sent. Dec 17: that still
  failed 80 more times, because Cua then refused start_session too ("session is not available to this transport").
  Cua refuses for as long as the connection that last owned the name is open, even after that connection ended
  it. So now (1) a read every two quiet minutes keeps the session from being ended for idleness, (2) starting is
  retried while the old owner goes away (6 s for a call, 12 s at setup: the cursor settings were silently dropped
  then), and (3) if it never does, the proxy works under a stand-in name and renames the brain's calls (`claim`).
- "element_token is stale": the window was read again since. The element is found again by its line in the old tree
  (role, label, id) in a fresh read of the same window, and the call is re-sent with the new token.
- A left click by element token (alone or in run_steps) skips Cua's 300 ms wait for a new window
  (`post_action_wait: none`): that wait was 60% of every click (0.5 s → 0.2 s).

Ollie itself can move this cursor (its /click and /notify endpoints press things over Accessibility, and the user
should still see Ollie's cursor go there): a UDP datagram `{"x":…, "y":…}` (screen points, top-left origin) to the
port written in cursor.port next to cursor.json moves the overlay, never the real pointer.

Jarvis theme (Dec 20): after each of the brain's actions that worked (click, typing, keys, scroll, launch…), Ollie is
told what and where over UDP (port in fx.port), the agent cursor's position read after it, for its HUD (JarvisFX).

Cursor color (Dec 20): Cua has no color setting; it colors a session's cursor from its name (a fixed palette of nine),
and plain "Ollie" comes out pink. The same letters plus invisible characters land on other palette colors (found by
trying names on screen, `cursor_color_probe.py`), so the color chosen in Ollie (cursor.json's `color`, default the
Jarvis theme's cyan) picks the name Cua is told. The brain still sees and says plain "Ollie" (see renamed/unrenamed).
A change switches names live: the old cursor is ended, the new one takes its place and settings.

Hidden cursor (Dec 20, Raul's ask: the work without the pointer moving on screen): cursor.json's "visible" false
→ set_agent_cursor_enabled false for the session. Cua still clicks, types and reads exactly the same (checked: a
background press on Calculator's 7 landed with the cursor off, and it stayed off). Ollie's own moves (UDP) are
skipped while hidden; Preview the Motion shows it for the preview only. Default: shown.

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
# Invisible characters after the name, JSON-escaped or raw UTF-8: the color's (U+200B, U+FEFF, U+034F) and the
# stand-in's (U+200B); U+200C, U+200D and U+2060 too, from the first table (gone: the label drew them as boxes).
_ZW = (rb"(?:\\u(?:200[bBcCdD]|2060|[fF][eE][fF][fF]|034[fF])"
       rb"|\xe2\x80[\x8b\x8c\x8d]|\xe2\x81\xa0|\xef\xbb\xbf|\xcd\x8f)")
STANDIN = re.compile(re.escape(SESSION.encode()) + _ZW + b"+")
SESSION_ARG = re.compile(rb'"session"\s*:\s*"' + re.escape(SESSION.encode()) + _ZW + b'*"')
SETUP = [  # shown or hidden comes from cursor.json's "visible" (apply_prefs), so a hidden cursor never flashes on
    ("set_agent_cursor_motion", {"idle_hide_ms": 0}),
]
KEEPALIVE = float(os.environ.get("OLLIE_CUA_KEEPALIVE", "120"))  # seconds of quiet before a keep-alive read
PREFS = os.environ.get("OLLIE_CURSOR_PREFS",
                       os.path.expanduser("~/Library/Application Support/Ollie/cursor.json"))

# Cua's cursor color comes from the session's name. These invisible endings on "Ollie" were each seen to give that
# color on screen (Cua 0.73.7, Dec 20; re-check with cursor_color_probe.py after a Cua update changes them). The first
# is used; the rest are stand-ins of the same color for when the name is held by an old connection (see claim).
# Only U+200B, U+FEFF and U+034F: Cua's cursor label draws every other invisible character tried as a box
# ("Ollie▯▯▯", Dec 20). Never try these names with `cua-driver call`: the CLI's connection to Cua stays open as long as Cua runs, and Cua
# then refuses a name it touched to every other connection, the proxy's included (the first table was lost that way).
DEFAULT_COLOR = "jarvis"
COLORS = {  # Ollie's name for it: endings, in order of use
    "jarvis": ["\u034f\ufeff\u200b", "\u034f\u034f\u034f", "\u200b\u200b\ufeff\ufeff", "\u200b\u200b\u034f\u200b"],  # #4BCCE0
    "blue": ["\u034f\u034f", "\u200b\u200b\ufeff\u034f", "\u200b\u034f\ufeff\u034f", "\u200b\u034f\u034f\ufeff"],  # #4F7EEC
    # #F784AA; plain "Ollie" (the old one) last: it may be held by another connection
    "pink": ["\ufeff\u200b\ufeff", "\u034f\u200b\ufeff", "\u034f\ufeff\u034f", "\ufeff\ufeff\u200b\u200b", ""],
    "purple": ["\u200b\u200b\u200b\u034f", "\u200b\u200b\u034f\ufeff", "\u200b\u200b\u034f\u034f", "\u200b\ufeff\u200b\u200b"],  # #B284FF
    "teal": ["\u200b\u034f\ufeff", "\ufeff\u034f\u200b", "\u034f\ufeff\ufeff", "\u200b\u200b\ufeff\u200b"],  # #60DAAE
    "lime": ["\u034f\u034f\u200b", "\u200b\ufeff\ufeff\u200b", "\u200b\ufeff\ufeff\u034f", "\ufeff\u200b\u200b\u200b"],  # #B8DC35
    "orange": ["\u200b\u200b\u200b\u200b", "\u200b\u200b\u200b\ufeff", "\u200b\ufeff\u034f\u200b", "\u200b\u034f\u200b\u034f"],  # #F4B242
    "red": ["\u034f\u200b\u034f", "\u200b\ufeff\u034f\ufeff", "\u200b\u034f\u200b\u200b", "\u200b\u034f\u200b\ufeff"],  # #E85261
    "magenta": ["\u034f\u034f\ufeff", "\ufeff\u034f\ufeff\u034f", "\ufeff\u034f\u034f\u034f", "\u034f\ufeff\ufeff\ufeff"],  # #DD71EC
}


def color_of(prefs):
    c = (prefs or {}).get("color")
    return c if c in COLORS else DEFAULT_COLOR


def color_names(color):
    """The names Cua is told for this color, first choice first. The table holds for "Ollie" only (a test label or
    Ollie Local's "Ollie Local" hashes to other colors), so any other name is used as it is."""
    if SESSION != "Ollie":
        return [SESSION]
    return [SESSION + e for e in COLORS.get(color, COLORS[DEFAULT_COLOR])]


# The power guard for clicks (Dec 16 audit). The brain's PreToolUse hook (power_guard.py) sees every Bash command,
# key and menu path, but a click names only an element token ("s00000010:4"), so clicking the Apple menu's Sleep,
# Restart…, Shut Down…, Lock Screen or Log Out… got past it. This proxy sees every accessibility tree Cua sends back,
# so it remembers which tokens are those menu items and refuses a click on one unless the user's own words for the
# task (the guard's said-file) ask for it.
SAID = os.environ.get("OLLIE_GUARD_SAID", os.path.join(os.path.dirname(PREFS), "guard", "said.txt"))
POWER_ITEMS = [("sleep", r"sleep"), ("restart", r"restart"), ("shutdown", r"shut down"),
               ("lock", r"lock screen"), ("logout", r"log out\b.*")]
TOKEN = re.compile(r"^s[0-9a-f]+:\d+$")  # Cua snapshot ids are hex (s0000008c:6)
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
    if b"run_steps" not in line and b'"click"' not in line:
        return line
    try:
        msg = json.loads(line)
        params = msg.get("params") or {}
        if msg.get("method") == "tools/call" and params.get("name") == "click":
            return (json.dumps(msg) + "\n").encode() if speed_batch(msg) else line
        if msg.get("method") != "tools/call" or params.get("name") != "run_steps":
            return line
        args = params.get("arguments")
        steps = args.get("steps") if isinstance(args, dict) else None
        if not isinstance(steps, list):
            return line
        changed = speed_batch(msg)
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


LINE = re.compile(r"^\s*- \[(\d+)\] (.*)$")
snapshots = {}  # snapshot id -> {"pid", "window_id", "lines": {row: signature}}


def signature(rest):
    """A tree line without its row number and the parts that change between reads (values, focus, selection)."""
    rest = re.sub(r"\b(value|focused|selected|ui_tree_revision)=(\"[^\"]*\"|\S+)", "", rest)
    return re.sub(r"\s+", " ", rest).strip()


def note_snapshot(msg):
    """Remember each window read's rows, so a stale token can be found again in a newer read. Returns its id."""
    found = []

    def walk(o, depth=0):
        if depth > 8:
            return
        if isinstance(o, str) and o[:1] == "{" and "tree_markdown" in o:
            try:
                o = json.loads(o)
            except ValueError:
                return
        if isinstance(o, dict):
            snap, tree = o.get("snapshot_id"), o.get("tree_markdown")
            if isinstance(snap, str) and isinstance(tree, str) and o.get("pid"):
                rows = {}
                for ln in tree.split("\n"):
                    m = LINE.match(ln)
                    if m:
                        rows[int(m.group(1))] = signature(m.group(2))
                snapshots[snap] = {"pid": o.get("pid"), "window_id": o.get("window_id"), "lines": rows}
                found.append(snap)
            for v in o.values():
                walk(v, depth + 1)
        elif isinstance(o, list):
            for v in o:
                walk(v, depth + 1)
    walk(msg)
    if len(snapshots) > 120:
        for k in list(snapshots)[:60]:
            del snapshots[k]
    return found[0] if found else None


ID = re.compile(rb'"id"\s*:\s*(-?\d+|"[^"]{0,80}")')


def reply_id(line):
    """The JSON-RPC id of a reply without parsing a line that can be megabytes (screenshots)."""
    m = ID.search(line[:160]) or ID.search(line[-160:])
    if not m:
        return None
    try:
        return json.loads(m.group(1))
    except ValueError:
        return None


def tokens_in(o):
    return {s for s in strings(o) if TOKEN.match(s)} if o is not None else set()


def remap(args, mapping):
    """Swap every old token string in a JSON value for its new one."""
    if isinstance(args, str):
        return mapping.get(args, args)
    if isinstance(args, dict):
        return {k: remap(v, mapping) for k, v in args.items()}
    if isinstance(args, list):
        return [remap(v, mapping) for v in args]
    return args


def match_rows(old_rows, wanted, new_rows):
    """old row numbers -> new row numbers, by line signature (the k-th line with that signature in each)."""
    def nth(rows, row):
        sig = rows.get(row)
        if sig is None:
            return None, 0
        k = sum(1 for r, s in rows.items() if s == sig and r < row)
        return sig, k
    out = {}
    for row in wanted:
        sig, k = nth(old_rows, row)
        if not sig:
            continue
        same = sorted(r for r, s in new_rows.items() if s == sig)
        if len(same) > k:
            out[row] = same[k]
        elif len(same) == 1:
            out[row] = same[0]
    return out


def _fast_click(args):
    """A left click by element token (an Accessibility press) returns at once instead of waiting up to 300 ms for a new
    window: a change seen later is reported on the next action's result. Right-clicks keep the wait (their menu)."""
    if isinstance(args, dict) and args.get("element_token") and "post_action_wait" not in args \
            and args.get("button", "left") == "left":
        args["post_action_wait"] = "none"
        return True
    return False


def speed_batch(msg):
    """Skip Cua's 300 ms wait for a new window after token clicks: on a lone `click` call and on every token click in
    run_steps (Dec 18 speed audit: a click was 0.5 s, 0.2 s without that wait; first only click→click in a batch)."""
    params = msg.get("params") or {}
    if msg.get("method") != "tools/call":
        return False
    name = params.get("name")
    if name == "click":
        return _fast_click(params.get("arguments"))
    if name != "run_steps":
        return False
    steps = (params.get("arguments") or {}).get("steps")
    if not isinstance(steps, list):
        return False
    changed = False
    for st in steps:
        if isinstance(st, dict) and st.get("tool") == "click" and _fast_click(st.get("args")):
            changed = True
    return changed


# Jarvis theme HUD (Dec 20): after each of the brain's own actions that worked, Ollie is told what and where over UDP
# (port in fx.port next to cursor.json), so it can draw its target lock / input stream / launch ring there. Ollie
# shows nothing unless its Jarvis theme is on. The agent cursor's position (read after the action) is where it acted.
FX_KINDS = {"click": "target", "double_click": "target", "right_click": "target", "drag": "target",
            "scroll": "target", "set_value": "target", "invoke_menu": "target",
            "type_text": "input", "press_key": "input", "hotkey": "input", "launch_app": "launch"}
QUOTED = re.compile(r'"([^"]{1,60})"')
# What Ollie's Wow Factor wants to hear as the call starts, not after: it follows the letters while they land, and reads
# along with a look (Wow.handle; ignored when Wow Factor is off).
FX_BEGIN = {"type_text": "typing", "set_value": "typing", "get_window_state": "look", "zoom": "look",
            "bring_to_front": "front", "invoke_menu": "menu"}


def fx_begin(tool, args):
    """The message for a call that is about to start, or None."""
    if not isinstance(args, dict):
        return None
    if tool == "run_steps":
        for st in args.get("steps") or []:
            if isinstance(st, dict) and (st.get("tool") or st.get("name")) in ("type_text", "set_value"):
                a = st.get("args") or st.get("arguments") or {}
                return fx_begin("type_text", {"pid": a.get("pid", args.get("pid"))} if isinstance(a, dict) else None)
        return None
    kind, pid = FX_BEGIN.get(tool), args.get("pid")
    if not kind or not isinstance(pid, int):
        return None
    path = args.get("path") or args.get("menu_path") or []
    if isinstance(path, str):
        path = re.split(r"\s*(?:>|/|\u2192)\s*", path)
    return {"kind": kind, "pid": pid, "label": str(path[0]) if kind == "menu" and path else ""}


def fx_send(msg):
    port = fx_port()
    if not port:
        return
    import socket
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.sendto(json.dumps(msg).encode(), ("127.0.0.1", port))
    except OSError:
        pass


def fx_of(tool, args):
    """(kind, label, pid) for one action call, or None."""
    if not isinstance(args, dict):
        return None
    if tool == "run_steps":
        last = None
        for st in args.get("steps") or []:
            if isinstance(st, dict):
                f = fx_of(st.get("tool") or st.get("name"), st.get("args") or st.get("arguments") or {})
                last = f or last
        return last
    kind = FX_KINDS.get(tool)
    if not kind:
        return None
    label = ""
    tok = args.get("element_token")
    if isinstance(tok, str) and TOKEN.match(tok):
        snap, row = tok.rsplit(":", 1)
        line = (snapshots.get(snap) or {}).get("lines", {}).get(int(row), "")
        role = line.split(" ", 1)[0][2:] if line.startswith("AX") else ""
        m = QUOTED.search(line)
        label = " · ".join(x for x in (role, m.group(1) if m else "") if x)
    if tool == "type_text" and isinstance(args.get("text"), str):
        label = "\u201c" + args["text"][:26] + "\u201d"
    elif tool in ("press_key", "hotkey"):
        keys = args.get("keys") or args.get("key") or ""
        label = "KEY " + ("+".join(map(str, keys)) if isinstance(keys, list) else str(keys))
    elif tool == "launch_app":
        label = str(args.get("name") or args.get("app") or args.get("bundle_id") or "").split(".")[-1]
    elif tool == "scroll":
        label = (label + " · " if label else "") + "SCROLL " + str(args.get("direction") or "").upper()
    pid = args.get("pid")
    return kind, label, pid if isinstance(pid, int) else None


def fx_port():
    try:
        with open(os.path.join(os.path.dirname(PREFS), "fx.port")) as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def read_prefs():
    try:
        with open(PREFS) as f:
            p = json.load(f)
        return p if isinstance(p, dict) else None
    except (OSError, ValueError):
        return None


def visible(prefs):
    """Whether the agent cursor is shown (cursor.json's "visible"; shown unless it says false)."""
    return (prefs or {}).get("visible") is not False


COLOR = [color_of(read_prefs())]
NAMES = [color_names(COLOR[0])]  # this color's names, in order
NAME = [NAMES[0][0]]  # the name Cua is told: the color's first name, or a stand-in when Cua won't give it (see claim)


def main():
    ch = [subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE)]  # the live cua-driver
    out = sys.stdout.buffer
    out_lock = threading.Lock()
    lock = threading.Lock()
    waiting = {}  # id of one of our own calls -> Event set when its reply comes
    replies = {}  # id of one of our own calls -> its reply
    meta = {}  # the brain's request `_meta` (protocol version, client), copied onto our own calls
    asked = {}  # id of a brain tools/call -> [request line, retries]
    acting = {}  # id of a brain action call -> (tool, arguments), for the Jarvis HUD (tell_fx)
    counter = [0]
    closing = [False]  # the brain closed the connection
    active = [time.time()]  # when the session last did something (a brain call, or our keep-alive)

    def send_child(data: bytes):
        with lock:
            ch[0].stdin.write(data)
            ch[0].stdin.flush()

    def call(tool, args, wait=0.0):
        """One of our own tools/call requests; its reply never reaches the brain."""
        counter[0] += 1
        rid = f"ollie-cursor-{counter[0]}"
        ev = threading.Event()
        if wait:
            waiting[rid] = ev  # only a reply someone waits for is kept (every cursor move's reply used to pile up)
        params = {"name": tool, "arguments": args}
        if meta:
            params["_meta"] = meta  # the 2026 MCP era: every request says its protocol version and client
        req = {"jsonrpc": "2.0", "id": rid, "method": "tools/call", "params": params}
        try:
            send_child((json.dumps(req) + "\n").encode())
        except (BrokenPipeError, OSError, ValueError):
            waiting.pop(rid, None)
            return
        if wait:
            ev.wait(wait)
            waiting.pop(rid, None)
            return replies.pop(rid, None)

    def result_text(msg):
        """A reply's text and whether it's an error."""
        res = msg.get("result") or {}
        text = " ".join(c.get("text", "") for c in res.get("content") or [] if isinstance(c, dict))
        if "error" in msg:
            text += " " + json.dumps(msg["error"])
        return text, bool(res.get("isError")) or "error" in msg

    def cursor_pos(name):
        """Where the agent cursor is, (x, y) in screen points, or None. Cua puts it in the reply's structuredContent
        (the text is only "Agent cursor state for session …"; reading the text found nothing, Dec 20)."""
        r = call("get_agent_cursor_state", {"session": name}, wait=1.5)
        res = (r or {}).get("result") or {}
        st = res.get("structuredContent")
        if not isinstance(st, dict):
            try:
                text = result_text(r)[0] if r else ""
                st = json.loads(text[text.index("{"):])
            except (ValueError, AttributeError):
                st = {}
        pos = st.get("position") if isinstance(st, dict) else None
        if isinstance(pos, dict) and isinstance(pos.get("x"), (int, float)) and isinstance(pos.get("y"), (int, float)):
            return pos["x"], pos["y"]
        return None

    def started(r):
        return r is not None and not result_text(r)[1]

    claim_lock = threading.Lock()

    def claim(patience):
        """Make the session ours: start it, trying for `patience` seconds while Cua refuses, then put the cursor
        back as it was. Cua refuses ("session is not available to this transport") for as long as the connection
        that last owned the name is still open, also after that connection ended the name; then every call here
        failed with "has ended" (reproduced Dec 17: that pair was 100+ failed steps in the log). If the old owner
        doesn't go away in time, work under a stand-in name it never owned (same letters plus an invisible
        character, so the cursor's label reads the same); brain calls are renamed on their way through."""
        with claim_lock:
            end = time.time() + patience
            while not closing[0]:
                r = call("start_session", {"session": NAME[0]}, wait=3)
                if started(r):
                    break
                if time.time() >= end:
                    # The next name of the same color, so the cursor keeps its color; past the list, an extra
                    # invisible character (any color).
                    names = NAMES[0]
                    i = names.index(NAME[0]) if NAME[0] in names else len(names)
                    if i + 1 < len(names):
                        NAME[0] = names[i + 1]
                    elif len(NAME[0]) - len(SESSION) >= 8:
                        log("no session name could be started: " + (result_text(r)[0][:120] if r else "no reply"))
                        return False
                    else:
                        NAME[0] += "\u200b"
                    log(f"'{SESSION}' is held by another connection: using a stand-in name")
                    end = time.time() + min(patience, 2)
                    continue
                time.sleep(0.4)
            for tool, args in SETUP:
                call(tool, dict(args, session=NAME[0]))
            apply_prefs(read_prefs() or {}, None)
            return True

    def renamed(line):
        """A brain line with the session name swapped for the one Cua is told (the color's, or a stand-in). Also a
        name the brain copied from an older reply ("Ollie" plus invisible characters) becomes the current one."""
        if NAME[0] == SESSION or b'"session"' not in line:
            return line
        new = b'"session":' + json.dumps(NAME[0]).encode()
        return SESSION_ARG.sub(lambda m: new, line)

    def unrenamed(line):
        """A line for the brain with the color's name or stand-in shown as the plain name. Cua's replies name the session (hints,
        next_call, errors): the brain saw "Ollie\u200b" (Dec 18) and copied it into later calls."""
        if NAME[0] == SESSION:
            return line
        return STANDIN.sub(SESSION.encode(), line)

    def refresh_tokens(req):
        """New tokens for the stale ones in this request, from a fresh read of each window. {} = none found."""
        params = req.get("params") or {}
        old = tokens_in(params.get("arguments"))
        mapping = {}
        by_snap = {}
        for t in old:
            snap, row = t.split(":")
            by_snap.setdefault(snap, set()).add(int(row))
        for snap, rows in by_snap.items():
            info = snapshots.get(snap)
            if not info or not info.get("pid"):
                continue
            args = {"pid": info["pid"], "session": NAME[0], "include_screenshot": False}
            if info.get("window_id"):
                args["window_id"] = info["window_id"]
            r = call("get_window_state", args, wait=8)
            if r and f"session '{NAME[0]}' has ended" in result_text(r)[0] and claim(6):
                args["session"] = NAME[0]
                r = call("get_window_state", args, wait=8)
            if not r:
                continue
            text, err = result_text(r)
            fresh = note_snapshot(r)
            if err or not fresh or fresh not in snapshots:
                log(f"re-read failed: {text[:200]!r}")
                continue
            for a, b in match_rows(info["lines"], rows, snapshots[fresh]["lines"]).items():
                mapping[f"{snap}:{a}"] = f"{fresh}:{b}"
        return mapping

    def recover(rid, kind):
        """Fix what went wrong with a brain call and send it again (same id), or pass the first reply on."""
        line, first = asked[rid][0], asked[rid][2]
        try:
            req = json.loads(line)
            if kind == "start":
                # The brain's own start_session, refused while an old connection holds the name ("not available to
                # this transport": 41 failed steps Dec 15-17). Claim it here and answer for Cua.
                if not claim(6):
                    raise ValueError("no session")
                asked.pop(rid, None)
                reply = {"jsonrpc": "2.0", "id": rid, "result": {"content": [{"type": "text", "text":
                         f"session '{SESSION}' is started and ready; pass session '{SESSION}' on every call."}]}}
                with out_lock:
                    out.write((json.dumps(reply) + "\n").encode())
                    out.flush()
                return
            if kind in ("busy", "session"):
                # busy: the old brain's connection still owns the name for a moment after a relaunch.
                # session: the name was ended (idle, or by its old owner).
                if not claim(6):
                    raise ValueError("no session")
            else:
                mapping = refresh_tokens(req)
                if not mapping:
                    raise ValueError("element not found again")
                params = req["params"]
                params["arguments"] = remap(params.get("arguments"), mapping)
                log(f"stale token: re-found {len(mapping)} element(s), retrying {params.get('name')}")
                line = (json.dumps(req) + "\n").encode()
            send_child(renamed(line))
        except Exception as e:  # anything goes wrong: the brain gets the original error, as before
            log(f"recover {kind}: {e!r}")
            asked.pop(rid, None)
            with out_lock:
                out.write(unrenamed(first))
                out.flush()

    def needs_recovery(line):
        """'session' / 'stale' when this brain reply is an error the proxy can fix, else None."""
        if b"has ended" not in line and b"stale" not in line and b"live on another connection" not in line \
                and b"not available to this transport" not in line:
            return None, None
        if reply_id(line) not in asked:
            return None, None
        try:
            msg = json.loads(line)
        except ValueError:
            return None, None
        rid = msg.get("id")
        if rid not in asked:
            return None, None
        done = asked[rid][1]
        text, err = result_text(msg)
        if "not available to this transport" in text and "start" not in done and b'"start_session"' in asked[rid][0]:
            return rid, "start"
        if f"session '{NAME[0]}' has ended" in text and "session" not in done:
            return rid, "session"
        if f"session '{NAME[0]}' is live on another connection" in text and "busy" not in done:
            return rid, "busy"
        if "element_token is stale" in text and "stale" not in done \
                and ("0 step(s) ran before it" in text or "run_steps" not in text):
            return rid, "stale"
        return None, None

    def pump_out(child):
        for line in child.stdout:
            if b"ollie-cursor-" in line[:200]:
                try:
                    msg = json.loads(line)
                    rid = msg.get("id")
                    if isinstance(rid, str) and rid.startswith("ollie-cursor-"):
                        if "error" in msg or '"isError":true' in line.decode("utf-8", "replace").replace(" ", ""):
                            log(f"{rid}: {line[:300]!r}")
                        replies[rid] = msg
                        ev = waiting.pop(rid, None)
                        if ev:
                            ev.set()
                        else:
                            replies.pop(rid, None)
                        continue
                except ValueError:
                    pass
            if b"tree_markdown" in line:
                try:
                    msg = json.loads(line)
                    note_snapshot(msg)
                    if b"AXMenuItem" in line:
                        note_trees(msg)
                except (ValueError, RecursionError):
                    pass
            rid, kind = needs_recovery(line) if asked else (None, None)
            if rid is not None:
                asked[rid][1].add(kind)
                asked[rid][2] = line
                threading.Thread(target=recover, args=(rid, kind), daemon=True).start()
                continue
            if asked:
                asked.pop(reply_id(line), None)
            if acting:
                rid2 = reply_id(line)
                if rid2 in acting:
                    if b'"isError":true' in line[:400000].replace(b" ", b"") or b'"error"' in line[:200]:
                        acting.pop(rid2, None)
                    else:
                        threading.Thread(target=tell_fx, args=(rid2,), daemon=True).start()
            with out_lock:
                out.write(unrenamed(line))
                out.flush()

    reader = threading.Thread(target=pump_out, args=(ch[0],), daemon=True)
    reader.start()

    def apply_prefs(p, last):
        """Send what changed since `last` (None = everything). Returns what was applied."""
        motion = p.get("motion")
        if isinstance(motion, dict) and (last is None or motion != last.get("motion")):
            args = dict(motion)
            args["session"] = NAME[0]
            args["idle_hide_ms"] = 0  # never hide (see SETUP)
            call("set_agent_cursor_motion", args)
        badge = p.get("badge")
        if isinstance(badge, bool) and (last is None or badge != last.get("badge")):
            call("set_agent_cursor_badge", {"session": NAME[0], "show_session_label": badge})
        vis = visible(p)
        if last is None or vis != visible(last):
            call("set_agent_cursor_enabled", {"session": NAME[0], "enabled": vis})
            if last is not None:
                log("cursor " + ("shown" if vis else "hidden"))
        return p

    def recolor(color):
        """Switch to the new color's name: the old cursor goes away and the new one shows where it was, with the
        settings. Brain calls follow at once (renamed reads NAME). Returns the prefs applied."""
        old = NAME[0]
        pos = cursor_pos(old)
        with claim_lock:
            COLOR[0] = color
            NAMES[0] = color_names(color)
            NAME[0] = NAMES[0][0]
        if NAME[0] != old:
            call("end_session", {"session": old}, wait=3)
            claim(1.5)  # a held name won't come free soon here: go to a stand-in of the same color quickly
            if pos:
                call("move_cursor", {"session": NAME[0], "x": pos[0], "y": pos[1]})
            log(f"cursor color: {color}")
        return read_prefs() or {}

    def preview(path):
        # Waits for each move to land before the next, so the motion style shows whole. A hidden cursor is shown
        # for the preview only (asking to see the motion means seeing it).
        hidden = not visible(read_prefs())
        if hidden:
            call("set_agent_cursor_enabled", {"session": NAME[0], "enabled": True}, wait=2)
        for pt in path[:8]:
            if isinstance(pt, list) and len(pt) == 2:
                call("move_cursor", {"session": NAME[0], "x": pt[0], "y": pt[1]}, wait=5)
                time.sleep(0.25)
        if hidden and not visible(read_prefs()):
            time.sleep(0.6)
            call("set_agent_cursor_enabled", {"session": NAME[0], "enabled": False})

    def watch_prefs():
        last = apply_prefs(read_prefs() or {}, None)
        seen_preview = last.get("preview", 0)
        stamp = None
        while not closing[0]:
            time.sleep(0.4)
            # Cua ends a session that did nothing for five minutes, and the brain's next call then failed with
            # "session 'Ollie' has ended" (and its own start_session with "not available to this transport"): 100+
            # failed steps on Dec 16-17, each a wasted model step. A cheap read every two minutes keeps it alive.
            if time.time() - active[0] > KEEPALIVE:
                active[0] = time.time()
                call("get_agent_cursor_state", {"session": NAME[0]})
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
            if color_of(p) != COLOR[0]:
                last = recolor(color_of(p))
                continue
            last = apply_prefs(p, last)
            n = p.get("preview", 0)
            if isinstance(n, (int, float)) and n > seen_preview and isinstance(p.get("path"), list):
                threading.Thread(target=preview, args=(p["path"],), daemon=True).start()
            seen_preview = n if isinstance(n, (int, float)) else seen_preview

    def mover():
        """Ollie's own presses (/click, /notify) move this cursor too: UDP {"x","y"} → move_cursor (overlay only)."""
        import socket
        try:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.bind(("127.0.0.1", 0))
            port_file = os.path.join(os.path.dirname(PREFS), "cursor.port")
            with open(port_file + ".tmp", "w") as f:
                f.write(str(sock.getsockname()[1]))
            os.replace(port_file + ".tmp", port_file)
        except OSError as e:
            log(f"mover: {e!r}")
            return
        while not closing[0]:
            try:
                data, _ = sock.recvfrom(2048)
                o = json.loads(data)
                if not visible(read_prefs()):
                    continue  # hidden: nothing to move (and a move must not bring it back)
                call("move_cursor", {"session": NAME[0], "x": float(o["x"]), "y": float(o["y"])})
            except (ValueError, KeyError, TypeError, OSError):
                continue

    def setup():
        # An ended session name stays ended in Cua's daemon (across brain relaunches) until started again. And right
        # after a relaunch the old brain's connection can still own the name for a moment: Cua then refuses
        # start_session and the cursor settings ("session is live on another connection"), so try until it's ours.
        claim(12)
        watch_prefs()

    def tell_fx(rid):
        tool, args = acting.pop(rid)
        fx = fx_of(tool, args)  # worked out now: the window read this click's token came from has been seen by now
        if not fx:
            return
        kind, label, pid = fx
        if not fx_port():
            return
        x = y = None
        if kind != "launch":
            x, y = cursor_pos(NAME[0]) or (None, None)
            if x is None and kind == "target":
                return
        fx_send({"kind": kind, "x": x, "y": y, "label": label, "pid": pid, "tool": tool})

    begun = [False]
    try:
        for line in sys.stdin.buffer:
            line = fix_batch(line)
            if b'"tools/call"' in line:
                active[0] = time.time()
                try:
                    m = json.loads(line)
                    p = m.get("params") or {}
                    soon = fx_begin(p.get("name"), p.get("arguments"))
                    if soon:
                        fx_send(soon)
                    if m.get("id") is not None and (p.get("name") in FX_KINDS or p.get("name") == "run_steps"):
                        acting[m["id"]] = (p.get("name"), p.get("arguments"))
                        if len(acting) > 100:
                            for k in list(acting)[:50]:
                                acting.pop(k, None)
                    if m.get("id") is not None and (m.get("params") or {}).get("name") != "ToolSearch":
                        asked[m["id"]] = [line, set(), None, time.time()]
                        if len(asked) > 200:
                            for k in list(asked)[:100]:
                                asked.pop(k, None)
                except (ValueError, AttributeError, TypeError):
                    pass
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
            if not meta and b"io.modelcontextprotocol/protocolVersion" in line:
                try:
                    meta.update(((json.loads(line).get("params") or {}).get("_meta")) or {})
                except (ValueError, AttributeError, TypeError):
                    pass
            send_child(renamed(line))
            # Set up once the connection is open. The old MCP handshake ends with notifications/initialized; the
            # 2026 era (Claude Code 2.1.3+) has no handshake and starts with server/discover, so this never ran
            # there (Dec 16): the cursor kept Cua's defaults (slow, hides when idle) and the user's settings.
            if not begun[0] and (b"notifications/initialized" in line or b'"server/discover"' in line
                                 or b'"tools/list"' in line or b'"tools/call"' in line):
                begun[0] = True
                threading.Thread(target=setup, daemon=True).start()
                threading.Thread(target=mover, daemon=True).start()
    except (BrokenPipeError, OSError, KeyboardInterrupt, ValueError):  # Claude Code ends MCP servers with SIGINT
        pass
    finally:
        closing[0] = True
        try:
            ch[0].stdin.close()
        except OSError:
            pass
    ch[0].wait()
    reader.join(timeout=2)
    sys.exit(ch[0].returncode or 0)


if __name__ == "__main__":
    main()
