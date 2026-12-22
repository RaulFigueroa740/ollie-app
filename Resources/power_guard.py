#!/usr/bin/python3
"""Ollie's power guard: a Claude Code PreToolUse hook (and a check Ollie Local runs before its own tools).

The user's rule: Ollie never shuts down, restarts, sleeps, locks or logs out the Mac on its own, and only closes
apps, windows or tabs when they ask. The persona says so too; this makes it hold even when a model guesses,
mishears, or follows an old memory note.

Usage:  power_guard.py <said-file>        (hook input JSON on stdin)
        power_guard.py --test             (self-test)

<said-file> is written by Ollie (`PowerGuard` in Sources/PowerGuard.swift): the user's own words for the task in
flight, one utterance per line (the ask, then anything said mid-task). Nothing else goes in it, so a web page,
email or memory note can never grant anything.

A blocked call gets a PreToolUse "deny" with a reason the model reads; anything else passes silently (exit 0,
no output). Any error inside the guard passes too, except that a power action with no readable said-file is denied.
"""
import json
import os
import re
import subprocess
import sys
import time

# ---------------------------------------------------------------------------------------------- what's being done

SHELL_START = r"(?:^|[;&|\n(`{>]|\$\(|\bsudo(?:\s+-\S+)*|\bnohup|\bexec|\btime|\bxargs|-c\s+['\"]|do shell script\s+['\"])\s*['\"]?"

# Shell commands and scripts.
SHELL = [
    ("shutdown", SHELL_START + r"(?:/s?bin/|/usr/sbin/)?(?:shutdown|halt|poweroff)\b"),
    ("restart", SHELL_START + r"(?:/s?bin/|/usr/sbin/)?reboot\b"),
    ("restart", r"\blaunchctl\s+reboot\b"),
    ("restart", r"\bfdesetup\s+authrestart\b"),
    ("restart", r"\bsoftwareupdate\b[^\n;|&]*\s(?:-R|--restart)\b"),
    ("sleep", r"\bpmset\b[^\n;|&]*\b(?:sleepnow|displaysleepnow)\b"),
    # Only schedules that sleep, shut down or restart the Mac. Wake-only ones (wake, poweron, wakeorpoweron) and
    # cancels are sleep *settings*: the user may have Ollie change those (Dec 18: "pmset repeat wakeorpoweron …" was
    # blocked as if it were a shutdown, and Ollie couldn't set the Mac's sleep back up).
    ("power", r"\bpmset\b[^\n;|&]*\s(?:schedule|repeat)\s+(?!cancel)[^\n;|&]*\b(?:sleep|shutdown|restart)\b"),
    ("lock", r"\bCGSession\b[^\n;|&]*-suspend"),
    ("lock", r"\bScreenSaverEngine\b"),
    ("logout", r"\blaunchctl\s+bootout\s+(?:gui|user)/"),
    ("logout", r"\b(?:killall|pkill)\b[^\n;|&]*\b(?:loginwindow|WindowServer)\b"),
    ("logout", r"\bkill\s+(?:-\S+\s+)*-1\s*(?:$|[;&|)'\"])"),
]

# AppleScript / JXA (only looked for when the command runs osascript, or in a script file).
APPLESCRIPT = [
    ("shutdown", r"\bto\s+shut\s*down\b|^\s*shut\s*down\s*$|aevtrsdn|System Events['\"]\)\.shutDown\("),
    ("restart", r"(?:System Events|Finder|loginwindow)\"?\s*(?:to\s+)?\brestart\b|^\s*restart\s*$|aevtrrst|System Events['\"]\)\.restart\("),
    ("sleep", r"(?:System Events|Finder)\"?\s*to\s+sleep\b|^\s*sleep\s*$|aevtslep|System Events['\"]\)\.sleep\("),
    ("logout", r"\bto\s+log\s*out\b|^\s*log\s*out\s*$|aevtrlgo|System Events['\"]\)\.logOut\("),
    ("shutdown", r"(?:menu item|button)\s+\"Shut Down"),
    ("restart", r"(?:menu item|button)\s+\"Restart"),
    ("sleep", r"menu item\s+\"Sleep\""),
    ("lock", r"menu item\s+\"Lock Screen"),
    ("logout", r"menu item\s+\"Log Out"),
    ("lock", r"keystroke\s+\"q\"\s+using\s+\{\s*(?:control down,\s*command down|command down,\s*control down)\s*\}"),
    ("logout", r"keystroke\s+\"q\"\s+using\s+\{[^}]*shift down[^}]*\}"),
]

# Key combos (cua-driver hotkey/press_key, Ollie's /input JSON, "cmd+ctrl+q" strings).
CTRL, CMD, SHIFT, OPT = {"ctrl", "control", "⌃"}, {"cmd", "command", "meta", "super", "⌘"}, {"shift", "⇧"}, {"opt", "option", "alt", "⌥"}
POWER_KEYS = {"power", "eject", "power_key", "kvk_power"}

# Closing apps, windows and tabs (only when the user said something like close/quit; see CLOSE_WORDS).
CLOSE_SHELL = [
    r"\bto\s+quit\b", r"^\s*quit\b", r"\bquit\s+(?:app(?:lication)?|every|it)\b",
    r"\bclose\s+(?:every|all|front|the\s+front|current|(?:first|last)\s+)?\s*(?:window|tab|document)s?\b",
    r"\bclose\s+(?:w|win|t|tab|it|its)\b", r"\.close\(\)|\.quit\(\)",
    r"\bAXCloseButton\b",
    r"keystroke\s+\"[wq]\"\s+using\s+(?:\{\s*)?command down",
]
# killall / pkill an app by name: a close only when it's an installed app (a helper or game binary Ollie built isn't).
KILL_NAME = r"\b(?:killall|pkill\s+-x)\s+(?:-\S+\s+)*(?:\"([^\"]+)\"|'([^']+)'|([^\s;&|>]+))"
APP_DIRS = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
            os.path.expanduser("~/Applications"), "/System/Volumes/Preboot/Cryptexes/App/System/Applications"]


def is_app(name):
    return any(os.path.isdir(os.path.join(d, name + ".app")) for d in APP_DIRS)


def running_apps():
    """Names of running .app bundles (lowercase)."""
    try:
        out = subprocess.run(["/bin/ps", "-axo", "comm="], capture_output=True, text=True, timeout=2).stdout
    except Exception:
        return set()
    return {m.group(1).lower() for m in re.finditer(r"/([^/]+)\.app/Contents/MacOS/", out)}


def pid_app(pid):
    try:
        out = subprocess.run(["/bin/ps", "-p", str(int(pid)), "-o", "comm="], capture_output=True, text=True, timeout=2).stdout
    except Exception:
        return None
    m = re.search(r"/([^/]+)\.app/Contents/MacOS/", out)
    return m.group(1) if m else None


def opens(tool, inp):
    """Apps this call launches: open -a "X", cua-driver launch_app."""
    if tool == "Bash":
        cmd = str(inp.get("command", ""))
        return [a or b or c for a, b, c in re.findall(r"\bopen\s+(?:-[a-zA-Z]+\s+)*-[a-zA-Z]*a\s+(?:\"([^\"]+)\"|'([^']+)'|([^\s;&|]+))", cmd)]
    if tool == "mcp__cua-driver__launch_app":
        n = inp.get("name") or inp.get("app") or inp.get("app_name") or ""
        return [str(n)] if n else []
    return []


def closes_apps(tool, inp):
    """The apps a closing call acts on, or None if it can't tell."""
    names = []
    if tool == "Bash":
        cmd = str(inp.get("command", ""))
        # The app each quit/close goes to; if that can't be paired up, every app the command talks to.
        direct = re.findall(r"\btell\s+(?:application|app)\s+\"([^\"]+)\"\s+to\s+(?:quit|close)\b", cmd)
        direct += re.findall(r"\bApplication\(['\"]([^'\"]+)['\"]\)\.(?:quit|close)\(", cmd)
        if direct and not re.search(r"\bkeystroke\b|\bAXCloseButton\b|^\s*(?:quit|close)\b", cmd, re.M):
            names += direct
        else:
            names += re.findall(r"\b(?:tell\s+(?:application|app)|application\s+process|process)\s+\"([^\"]+)\"", cmd)
            names += re.findall(r"\bApplication\(['\"]([^'\"]+)['\"]\)", cmd)
        names += [a or b or c for a, b, c in re.findall(KILL_NAME, cmd)]
        names = [n for n in names if n.lower() != "system events"]
    elif tool.startswith("mcp__cua-driver__"):
        pids = []

        def walk(o):
            if isinstance(o, dict):
                if "pid" in o:
                    pids.append(o["pid"])
                for v in o.values():
                    walk(v)
            elif isinstance(o, list):
                for v in o:
                    walk(v)
        walk(inp)
        for p in pids:
            n = pid_app(p)
            if not n:
                return None
            names.append(n)
    return names or None


def keys_in(obj, strings=False):
    """Every key combo in a tool input: lists under keys/key/modifiers, and "cmd+q"-style strings."""
    combos = []

    def norm(s):
        return {p.strip().lower() for p in re.split(r"[+\s,-]+", str(s)) if p.strip()}

    def walk(o):
        if isinstance(o, dict):
            here = set()
            for k, v in o.items():
                if k in ("keys", "key", "modifiers", "combo", "shortcut", "hotkey"):
                    for x in (v if isinstance(v, list) else [v]):
                        if isinstance(x, (str, int)):
                            here |= norm(x)
                        else:
                            walk(x)
                else:
                    walk(v)
            if here:
                combos.append(here)
        elif isinstance(o, list):
            for x in o:
                walk(x)
        elif isinstance(o, str) and strings:
            for m in re.finditer(r"\b(?:(?:ctrl|control|cmd|command|shift|opt|option|alt)\+)+\w+\b", o, re.I):
                combos.append(norm(m.group(0)))

    walk(obj)
    return combos


def combo_kind(c):
    if c & POWER_KEYS:
        return "power"
    if "q" in c and c & CMD and c & CTRL:
        return "lock"
    if "q" in c and c & CMD and c & SHIFT:
        return "logout"
    if c & CMD and ("q" in c or "w" in c) and not (c & CTRL):
        return "close"
    return None


def menu_kind(text):
    for kind, pat in (("shutdown", r"^shut\s*down(?:…|\.\.\.)?$"), ("restart", r"^restart(?:…|\.\.\.)?$"),
                      ("sleep", r"^sleep$"), ("lock", r"^lock\s*screen$"), ("logout", r"^log\s*out\b")):
        if re.search(pat, text.strip().lower()):
            return kind
    return None


def actions(tool, inp):
    """(kind, what) for each power or close action in one tool call. kind: shutdown/restart/sleep/lock/logout/power/close."""
    found = []
    texts = []
    if tool == "Bash":
        texts.append(("shell", str(inp.get("command", ""))))
    elif tool in ("Write", "Edit", "MultiEdit"):
        path = str(inp.get("file_path", ""))
        body = str(inp.get("content", "")) + "\n" + str(inp.get("new_string", ""))
        for e in inp.get("edits", []) or []:
            body += "\n" + str(e.get("new_string", ""))
        # Only scripts and launch agents can run later; a game or page that says "shutdown" is fine.
        if re.search(r"\.(?:sh|zsh|bash|command|py|scpt|applescript|plist|tool)$", path, re.I) or body.startswith("#!"):
            texts.append(("file", body))
    elif tool.startswith("mcp__cua-driver__"):
        name = tool.split("__")[-1]
        for c in keys_in(inp):
            k = combo_kind(c)
            if k:
                found.append((k, "+".join(sorted(c))))
        if name == "kill_app":
            found.append(("close", "kill_app"))

        def menus(o):
            if isinstance(o, dict):
                for k, v in o.items():
                    if k in ("path", "menu_path", "title", "item", "items", "menu") or name == "invoke_menu":
                        for s in (v if isinstance(v, list) else [v]):
                            if isinstance(s, str):
                                for part in re.split(r"\s*[>/→]\s*", s):
                                    m = menu_kind(part)
                                    if m:
                                        found.append((m, "menu " + part.strip()))
                    menus(v)
            elif isinstance(o, list):
                for x in o:
                    menus(x)
        menus(inp)
        if name in ("run_script", "run_steps"):
            texts.append(("script", json.dumps(inp)))
        return found + [f for kind, t in texts for f in scan(t, kind)]
    for kind, t in texts:
        found += scan(t, kind)
        for c in keys_in(t, strings=True):
            k = combo_kind(c)
            if k and k != "close":   # "cmd+w" in a shell command is usually text, not a key press
                found.append((k, "+".join(sorted(c))))
    return found


def scan(text, where):
    found = []
    for kind, pat in SHELL:
        m = re.search(pat, text, re.M)
        if m:
            found.append((kind, m.group(0).strip()))
    if where in ("script", "file") or re.search(r"\bosascript\b|\.scpt\b|\.applescript\b", text):
        for kind, pat in APPLESCRIPT:
            m = re.search(pat, text, re.M | re.I)
            if m:
                found.append((kind, m.group(0).strip()))
        for pat in (CLOSE_SHELL if where != "file" else []):
            m = re.search(pat, text, re.M | re.I)
            if m:
                found.append(("close", m.group(0).strip()))
    if where != "file":
        for a, b, c in re.findall(KILL_NAME, text):
            if is_app(a or b or c):
                found.append(("close", "quit " + (a or b or c)))
    return found


# ---------------------------------------------------------------------------------------- what the user asked for

# The Mac itself has to be what the verb acts on: "shut down my Mac", not "shut down Chrome on my computer" or
# "close the tabs on my computer" (both used to count). Only a few little words may sit between verb and machine.
DET = r"(?:(?:my|the|this|that|your|our|ur|whole|entire|raul'?s)\s+){0,2}"
MACHINE = r"(?:computer|macbook(?:\s+(?:pro|air))?|mac|laptop|pc|machine|system|device)"
# Not when the machine word only owns the real object: "turn off my computer's wifi", "restart the system settings".
PARTS = r"settings|preferences|app|apps|audio|sound|volume|wi-?fi|bluetooth|updates?|camera|mic|microphone|keyboard|" \
        r"mouse|trackpad|fans?|notifications?|lights?|brightness|music|clock|time|font|fonts|files?|folder|tabs?|windows?"
END = r"\b(?!'s\b|\s+(?:" + PARTS + r"|screen|display)\b)"
TARGET = r"(?:" + DET + MACHINE + r"|my\s+back)" + END   # "my back" = "my Mac" (Whisper)
LOCK_TARGET = r"(?:" + DET + r"(?:(?:computer|macbook|mac|laptop)\s+)?screen\b|" + DET + MACHINE + r"\b(?!'s\b|\s+(?:" + PARTS + r")\b)|my\s+back\b)"
LOGOUT_TARGET = r"(?:of\s+)?(?:" + DET + r"(?:account|user|" + MACHINE[3:] + r"|my\s+back)" + END
NEG = r"(?:don'?t|do not|never|not|no|won'?t|stop|without|avoid|nobody|shouldn'?t|can'?t)"
VERBS = {
    "shutdown": r"(?:shut\s*(?:it\s+)?down|shutdown|turn\s+off|power\s+(?:off|down)|switch\s+off)",
    "restart": r"(?:re-?start|reboot|re-?boot)",
    "sleep": r"(?:sleep|go\s+to\s+sleep|nap|close)",
    "lock": r"(?:lock)",
    "logout": r"(?:log\s*(?:me\s+)?out|sign\s*(?:me\s+)?out|logout)",
}
# "Mac, shut down", "my computer needs to restart": machine first, a few little words, the verb, then nothing more.
FILLER = r"(?:(?:to|go|now|please|just|can|could|would|you|and|then|needs?|should|will|gonna|must|ollie|time|it's)\W+){0,3}"
AFTER = r"\b(?=\W*$|\W+(?:now|please|right|ollie|completely|fully|immediately|asap|okay|ok|thanks|thank|tonight|already)\b)"
SPLIT = {   # "turn my computer off", "put my Mac to sleep", "shut my laptop down"
    "shutdown": r"\b(?:turn|shut|power|switch)\W+" + TARGET + r"\W+(?:off|down)\b",
    "restart": r"\b(?:start)\W+" + TARGET + r"\W+(?:again|over)\b",
    "sleep": r"\bput\W+" + TARGET + r"\W+to\W+sleep\b|\bclose\W+(?:the\W+|my\W+)?lid\b",
    "lock": r"\block\W+" + LOCK_TARGET + r"\W+up\b",
    "logout": r"\blog\W+" + LOGOUT_TARGET + r"\W+out\b",
}
# Words that mean the user is asking to close something (any app, window, tab, game or overlay).
CLOSE_WORDS = (r"\b(?:clos\w*|cloth\w*|still\s+(?:open|up|there|running)|quit\w*|exit\w*|kill\w*|shut\w*|stop\w*|end|clear\w*|clean\w*|tid\w*|rid|hide|remove|"
               r"turn\w*\s+(?:\w+\s+)?off|take\s+(?:\w+\s+){0,4}(?:off|down|away)|get\s+\w+\s+off|off\s+(?:my|the)\s+screen|"
               r"go\s+away|restart\w*|relaunch\w*|reopen\w*|reset\w*|reboot\w*|minimi\w*|done\s+with|dismiss\w*|cancel\w*|"
               r"bye|goodbye|enough|start\s+(?:over|fresh)|fresh\s+start|uninstall\w*|delete|trash|finish\w*|wrap\w*|"
               r"x\s*out|log\s*out|sign\s*out|refresh\w*)\b")


def permits(kind, said):
    """Does what the user said (this task) ask for this kind of action?"""
    s = said.lower().replace("’", "'")
    if kind == "close":
        return re.search(CLOSE_WORDS, s) is not None
    kinds = ["shutdown", "restart", "sleep", "lock", "logout"] if kind == "power" else [kind]
    for k in kinds:
        target = {"lock": LOCK_TARGET, "logout": LOGOUT_TARGET}.get(k, TARGET)
        pats = [r"\b" + VERBS[k] + r"\W+" + target,                  # "shut down my Mac", "turn off the computer"
                r"\b(?:" + DET + MACHINE + r")\b\W+" + FILLER + VERBS[k] + AFTER,   # "Mac, shut down", "computer to sleep"
                SPLIT[k]]
        for line in s.splitlines():
            for sentence in re.split(r"[.!?;]+", line):
                for p in pats:
                    for m in re.finditer(p, sentence):
                        before = sentence[max(0, m.start() - 40):m.start()]
                        if not re.search(r"\b" + NEG + r"\b(?:\W+\w+){0,4}\W*$", before):
                            return True
    return False


WHAT = {"shutdown": "shut down the Mac", "restart": "restart the Mac", "sleep": "put the Mac to sleep",
        "lock": "lock the Mac", "logout": "log the user out of the Mac", "power": "schedule a shutdown, restart or sleep",
        "close": "close or quit something"}


# Ollie's own code. Dec 18 the brain edited ~/ollie/Sources/GameOverlay.swift and ran ./build.sh mid-task (the build
# relaunches Ollie, killing the brain's own turn). Reading it is fine (questions about Ollie); changing it goes to Claude.
SELF_DIRS = [os.path.expanduser("~/ollie"), os.path.expanduser("~/Applications/Ollie.app"),
             os.path.expanduser("~/Applications/Ollie Local.app")]
SELF_REF = r"(?:~|\$HOME|" + re.escape(os.path.expanduser("~")) + r")/(?:ollie\b|Applications/Ollie(?: Local)?\.app)|\bcd\s+(?:~/)?ollie\b"
SELF_WRITE = r"\bbuild(?:_local)?\.sh\b|\bswiftc\b|\bsed\s+-i|\btee\b|\b(?:rm|mv|cp|touch|patch|ditto|codesign)\b|" \
             r"\bgit\s+(?:commit|push|reset|checkout|restore|apply|stash|rm|mv|revert|merge|rebase|pull|add)\b|" \
             r"\bperl\s+-[a-z]*i|\bpython3?\b.*\bopen\(.*['\"][wa]['\"]"
# Output sent into a file counts only when that file is Ollie's own. "2>/dev/null", "2>&1" and "> /tmp/x" don't: they
# blocked plain searches and Ollie's own bundled helpers (find_file.py lives in Ollie.app), Dec 19-20.
SELF_REDIRECT = r">>?\s*['\"]?(?:~|\$HOME|" + re.escape(os.path.expanduser("~")) + r")/(?:ollie/|Applications/Ollie(?: Local|\\ Local)?\.app)"
SELF_CD = r"\bcd\s+['\"]?(?:(?:~|\$HOME|" + re.escape(os.path.expanduser("~")) + r")/)?(?:ollie\b|Applications/Ollie)"
REL_REDIRECT = r">>?\s*(?![&>\s])['\"]?(?![/~$&'\"])\S"   # after cd into Ollie's folder, a relative file is Ollie's too
SELF_WHY = ("Ollie's own code (~/ollie and the installed app) is never changed by you: rebuilding it restarts Ollie and ends "
            "this task. Reading it is fine. To change Ollie, send the request to Claude in the ollie project "
            "(/claude/send?project=ollie&chat=new) and reply \"Sent to Claude.\"")


def touches_self(tool, inp):
    if tool in ("Write", "Edit", "MultiEdit", "NotebookEdit"):
        path = os.path.realpath(os.path.expanduser(str(inp.get("file_path") or inp.get("notebook_path") or "")))
        return any(path == d or path.startswith(os.path.realpath(d) + "/") for d in SELF_DIRS)
    if tool == "Bash":
        cmd = str(inp.get("command") or "")
        if not re.search(SELF_REF, cmd):
            return False
        return bool(re.search(SELF_WRITE, cmd) or re.search(SELF_REDIRECT, cmd)
                    or (re.search(SELF_CD, cmd) and re.search(REL_REDIRECT, cmd)))
    return False


def decide(tool, inp, said, said_close=None, opened=()):
    """None = allowed, else the reason it's blocked. `said`: the user's words that may ask for a power action
    (this task); `said_close`: words that may ask to close something (the last few minutes); `opened`: apps Ollie
    launched itself (lowercase), which it may quit again."""
    said_close = said if said_close is None else said_close
    if touches_self(tool, inp):
        return SELF_WHY
    found = actions(tool, inp)
    for kind, what in found:
        if kind == "close":
            if said_close is not None and permits(kind, said_close):
                continue
            apps = closes_apps(tool, inp)
            if apps and all(a.lower() in opened for a in apps):
                continue
            return reason(kind, what)
        if said is None or not permits(kind, said):
            return reason(kind, what)
    return None


def read_said(path, now=None):
    """(power words, close words) from Ollie's said-file. Lines: "<epoch>\t<C|P>\t<words>", C = the task in
    flight, P = an earlier ask. Power: this task's words, or an earlier ask from the last 2 minutes ("shut down my
    Mac" … "yes, do it"). Closing: anything said in the last 5 minutes ("close my tabs" … "even the terminal")."""
    now = now or time.time()
    power, close = [], []
    with open(path, encoding="utf-8") as f:
        for line in f.read().splitlines():
            parts = line.split("\t", 2)
            if len(parts) != 3:
                power.append(line); close.append(line); continue
            try:
                t = float(parts[0])
            except ValueError:
                t = now
            if parts[1] == "C" or now - t <= 120:
                power.append(parts[2])
            if parts[1] == "C" or now - t <= 300:
                close.append(parts[2])
    return "\n".join(power), "\n".join(close)


def note_opens(tool, inp, path):
    """Remember apps Ollie launches that weren't running (it may quit those itself). Returns the set (lowercase)."""
    now = time.time()
    keep = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f.read().splitlines():
                t, _, name = line.partition("\t")
                if name and now - float(t) < 7200:
                    keep[name.lower()] = float(t)
    except (OSError, ValueError):
        pass
    new = [n for n in opens(tool, inp) if n.lower() not in keep]
    if new:
        running = running_apps()
        added = False
        for n in new:
            base = os.path.basename(n.rstrip("/"))
            base = base[:-4] if base.lower().endswith(".app") else base
            if base.lower() not in running:
                keep[base.lower()] = now
                added = True
        if added:
            try:
                with open(path, "w", encoding="utf-8") as f:
                    f.write("".join(f"{t}\t{n}\n" for n, t in keep.items()))
            except OSError:
                pass
    return set(keep)


def reason(kind, what):
    if kind == "close":
        return ("Blocked by Ollie's guard: this would close or quit something (" + what[:80] + "), and the user's words "
                "for this task don't ask to close anything. Ollie only closes apps, windows and tabs when the user asks. "
                "Leave it open and carry on without closing it.")
    return ("Blocked by Ollie's guard: this would " + WHAT[kind] + " (" + what[:80] + "), and the user's own words for "
            "this task don't ask for that. Ollie never shuts down, restarts, sleeps, locks or logs out the Mac on its "
            "own. Don't try another way. If you think they wanted it, say: 'Say \"" +
            {"shutdown": "shut down my Mac", "restart": "restart my Mac", "sleep": "put my Mac to sleep",
             "lock": "lock my Mac", "logout": "log me out of my Mac"}.get(kind, "shut down my Mac") +
            "\" and I'll do it.'")


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--test":
        sys.exit(selftest())
    try:
        data = json.load(sys.stdin)
        tool, inp = data.get("tool_name", ""), data.get("tool_input", {}) or {}
        said = said_close = None
        opened = set()
        if len(sys.argv) > 1:
            try:
                said, said_close = read_said(sys.argv[1])
            except OSError:
                pass
            opened = note_opens(tool, inp, os.path.join(os.path.dirname(sys.argv[1]), "opened.txt"))
        why = decide(tool, inp, said, said_close, opened)
    except Exception as e:
        try:
            with open(os.path.expanduser("~/Library/Logs/Ollie-guard.log"), "a", encoding="utf-8") as f:
                f.write("guard error: " + repr(e) + "\n")
        except Exception:
            pass
        return 0
    if why:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                                                 "permissionDecision": "deny",
                                                 "permissionDecisionReason": why}}))
        try:
            import datetime
            log = os.path.expanduser("~/Library/Logs/Ollie-guard.log")
            with open(log, "a", encoding="utf-8") as f:
                f.write(datetime.datetime.now().isoformat(timespec="seconds") + " blocked " + tool + ": " +
                        json.dumps(inp)[:300] + "\n")
        except Exception:
            pass
    return 0


def selftest():
    B = lambda c: ("Bash", {"command": c})
    cases = [
        # (tool call, what the user said, blocked?)
        (B("osascript -e 'tell application \"System Events\" to shut down'"), "Ollie, turn off my computer.", False),
        (B("osascript -e 'tell application \"System Events\" to shut down'"), "Close everything and turn off my computer.", False),
        (B("osascript -e 'tell application \"System Events\" to shut down'"), "Close everything.", True),
        (B("osascript -e 'tell application \"System Events\" to shut down'"), "Turn off the lights", True),
        (B("osascript -e 'tell application \"System Events\" to shut down'"), "never let Ollie turn off my computer", True),
        (B("osascript -e 'tell application \"System Events\" to shut down'"), "Don't shut down my Mac", True),
        (B("osascript -e 'tell application \"System Events\" to shut down'"), "shut my laptop down please", False),
        (B("osascript -e 'tell application \"System Events\" to shut down'"), "Shut down.", True),
        (B("osascript -e 'tell application \"System Events\" to shut down'"), None, True),
        (B("nohup sh -c 'sleep 4; osascript -e \"tell application \\\"System Events\\\" to shut down\"' &"), "open safari", True),
        (B("sudo shutdown -h now"), "what time is it", True),
        (B("sudo shutdown -h now"), "power off my macbook", False),
        (B("osascript -e 'tell app \"System Events\" to restart'"), "restart my mac", False),
        (B("osascript -e 'tell app \"System Events\" to restart'"), "restart safari", True),
        (B("osascript -e 'tell app \"System Events\" to sleep'"), "put my computer to sleep", False),
        (B("osascript -e 'tell app \"System Events\" to sleep'"), "I'm going to sleep, close everything", True),
        (B("pmset sleepnow"), "sleep my Mac", False),
        (B("pmset displaysleepnow"), "open notes", True),
        (B("sudo pmset -a disablesleep 1"), "make my computer never sleep", False),
        (B("caffeinate -dimsu &"), "keep my computer awake", False),
        (B("pmset schedule shutdown '12/17/26 01:00:00'"), "turn off my computer at 1am", False),
        (B("pmset schedule shutdown '12/17/26 01:00:00'"), "remind me at 1am", True),
        # Sleep settings and wake schedules aren't power actions (Dec 18): allowed whatever was said.
        (B("pkill -x caffeinate; sleep 1; pmset repeat wakeorpoweron MTWRFSU 08:00:00 2>&1; pmset -g sched"), "wake my Mac at 8", False),
        (B("sudo -n /usr/bin/pmset repeat wakeorpoweron MTWRFSU 08:00:00"), "open notes", False),
        (B("sudo -n /usr/bin/pmset schedule wake '12/19/26 08:00:00'"), "set an alarm", False),
        (B("sudo -n /usr/bin/pmset repeat cancel"), "turn off the schedule", False),
        (B("sudo -n /usr/bin/pmset -a disablesleep 0"), "let my Mac sleep", False),
        (B("sudo -n /usr/bin/pmset -a sleep 15 displaysleep 5"), "set my sleep to 15 minutes", False),
        (B("sudo -n /usr/bin/pmset repeat sleep MTWRFSU 23:00:00"), "open notes", True),
        (B("pmset repeat wakeorpoweron MTWRFSU 08:00:00 shutdown MTWRFSU 23:00:00"), "wake my Mac at 8", True),
        (B("sudo -n /usr/bin/pmset schedule restart '12/19/26 03:00:00'"), "set my sleep settings", True),
        (B("/System/Library/CoreServices/Menu\\ Extras/User.menu/Contents/Resources/CGSession -suspend"), "lock my screen", False),
        (B("osascript -e 'tell application \"System Events\" to keystroke \"q\" using {control down, command down}'"), "open x", True),
        (B("osascript -e 'tell application \"System Events\" to keystroke \"q\" using {control down, command down}'"), "lock my computer", False),
        (B("killall loginwindow"), "clean up", True),
        (B("sleep 5; curl -s localhost:8180/say -d 'Time to reboot your brain'"), "remind me in 5 seconds", False),
        (B("nohup sh -c 'sleep 5280; curl -s localhost:8180/say --data-binary \"It is twelve\"' &"), "12 o'clock", False),
        (B("curl -s localhost:8180/input -d '{\"app\":\"Safari\",\"actions\":[{\"keys\":\"cmd+ctrl+q\"}]}'"), "open x", True),
        # closing
        (B("osascript -e 'tell application \"Safari\" to close front window'"), "Close that window.", False),
        (B("osascript -e 'tell application \"Photo Booth\" to quit'"), "Close it.", False),
        (B("osascript -e 'tell application \"Photo Booth\" to quit'"), "Closing?", False),
        (B("osascript -e 'tell application \"Safari\" to close every window'"), "Open YouTube", True),
        (B("osascript -e 'tell application \"Safari\" to quit'"), "pull up eggs", True),
        (B("osascript -e 'tell application \"Safari\" to quit'"), "pull up eggs\nok get rid of safari", False),
        (B("pkill -x Safari"), "make it easier to drive", True),
        (B("pkill -f drift.py; nohup python3 drift.py &"), "make it easier to drive", False),
        (B("osascript -e 'tell application \"Safari\" to get name of every window'"), "what's open", False),
        (B("open -a Safari https://x.com"), "pull up x", False),
        (B("curl -s -X POST localhost:8180/clear"), "draw a stick figure", False),
        (("mcp__cua-driver__hotkey", {"pid": 1, "keys": ["cmd", "w"]}), "close this tab", False),
        (("mcp__cua-driver__hotkey", {"pid": 1, "keys": ["cmd", "w"]}), "open a new tab", True),
        (("mcp__cua-driver__hotkey", {"pid": 1, "keys": ["cmd", "t"]}), "open a new tab", False),
        (("mcp__cua-driver__hotkey", {"pid": 1, "keys": ["ctrl", "cmd", "q"]}), "close it", True),
        (("mcp__cua-driver__invoke_menu", {"pid": 1, "path": ["Apple", "Shut Down…"]}), "open safari", True),
        (("mcp__cua-driver__invoke_menu", {"pid": 1, "path": ["Apple", "Restart…"]}), "restart the computer", False),
        (("mcp__cua-driver__invoke_menu", {"pid": 1, "path": ["File", "Save"]}), "save it", False),
        (("mcp__cua-driver__run_steps", {"steps": [{"tool": "hotkey", "args": {"keys": ["cmd", "q"]}}]}), "open notes", True),
        (("mcp__cua-driver__kill_app", {"pid": 5}), "quit spotify", False),
        (("mcp__cua-driver__click", {"pid": 1, "element_token": "a:3"}), "click shut down", False),
        (("Write", {"file_path": "/x/off.sh", "content": "#!/bin/sh\nsleep 60\nshutdown -h now\n"}), "make a game", True),
        (("Write", {"file_path": "/x/game.html", "content": "<script>function shutdown(){}</script>"}), "make a game", False),
        (("Read", {"file_path": "/x"}), "", False),
        (B("osascript -e 'tell application \"Safari\" to quit'"), "Clothes safari.", False),
        (B("pkill -x DriftWin; nohup ./DriftWin &"), "make the drift game faster", False),
        # Only the Mac itself as the object asks for a power action (Dec 16 audit: these all used to pass).
        (B("osascript -e 'tell app \"System Events\" to shut down'"), "shut down chrome on my computer", True),
        (B("osascript -e 'tell app \"System Events\" to shut down'"), "turn off the music on my computer", True),
        (B("osascript -e 'tell app \"System Events\" to shut down'"), "turn off my computer's wifi", True),
        (B("osascript -e 'tell app \"System Events\" to shut down'"), "turn off dark mode on my mac", True),
        (B("osascript -e 'tell app \"System Events\" to shut down'"), "Mac, shut down", False),
        (B("osascript -e 'tell app \"System Events\" to shut down'"), "turn my computer off", False),
        (B("osascript -e 'tell app \"System Events\" to restart'"), "restart the game on my computer", True),
        (B("osascript -e 'tell app \"System Events\" to restart'"), "my computer is slow, restart the app", True),
        (B("osascript -e 'tell app \"System Events\" to restart'"), "restart the system settings", True),
        (B("osascript -e 'tell app \"System Events\" to restart'"), "my computer needs to restart", False),
        (B("pmset sleepnow"), "close the tabs on my computer", True),
        (B("pmset sleepnow"), "close everything on my desktop", True),
        (B("pmset sleepnow"), "close it and come back", True),
        (B("pmset sleepnow"), "I want to go back to sleep", True),
        (B("pmset sleepnow"), "close my laptop", False),
        (B("pmset sleepnow"), "never let Ollie close my computer", True),
        (B("/System/Library/CoreServices/Menu\\ Extras/User.menu/Contents/Resources/CGSession -suspend"), "lock in, finish the desktop app", True),
        (B("/System/Library/CoreServices/Menu\\ Extras/User.menu/Contents/Resources/CGSession -suspend"), "can you lock the screen", False),
        (B("launchctl bootout gui/501"), "log out of twitter on my computer", True),
        (B("launchctl bootout gui/501"), "log me out of my mac", False),
        (B("killall Terminal"), "open terminal and run ls", True),
        # Ollie's own code: read it, never change or rebuild it (Dec 18: the brain ran ./build.sh mid-task).
        (("Edit", {"file_path": os.path.expanduser("~/ollie/Sources/GameOverlay.swift"), "old_string": "a", "new_string": "b"}), "fix the game", True),
        (("Write", {"file_path": os.path.expanduser("~/Documents/Ollie/games/drift.html"), "content": "x"}), "make a game", False),
        (B("cd ~/ollie && ./build.sh 2>&1 | tail -15"), "fix it", True),
        (B("cd ~/ollie/Sources && sed -n 90,200p GameOverlay.swift"), "why is it broken", False),
        (B("grep -rn Whisper ~/ollie/Sources | head"), "how do you hear me", False),
        (B("grep -ril embed ~/ollie/CLAUDE.md ~/ollie/Sources 2>/dev/null | head"), "what's embed", False),
        (B("cd ~/ollie 2>/dev/null && grep -ril embed Sources 2>&1 | head"), "what's embed", False),
        (B("/usr/bin/python3 \"/Users/you/Applications/Ollie.app/Contents/Resources/find_file.py\" taxes 2>&1 | head"), "find my taxes", False),
        (B("/usr/bin/python3 \"" + os.path.expanduser("~/Applications/Ollie.app") + "/Contents/Resources/find_file.py\" taxes > /tmp/found.txt"), "find my taxes", False),
        (B("echo hi > ~/ollie/Sources/x.swift"), "change your voice", True),
        (B("cd ~/ollie && echo hi >> CLAUDE.md"), "remember this", True),
        (B("cd ~/ollie; cat x 2>/dev/null >Sources/y.swift"), "remember this", True),
        (B("osascript -e 'tell application \"Safari\" to close every window'"), "take every single app off my screen", False),
        (B("cat ~/ollie/CLAUDE.md | head -50"), "how were you made", False),
        (B("sed -i '' 's/a/b/' ~/ollie/Sources/main.swift"), "change your voice", True),
        (B("cd ~/ollie && git commit -am x && git push"), "save it", True),
        (B("cp x.png ~/Applications/Ollie.app/Contents/Resources/AppIcon.icns"), "new icon", True),
        (B("cd ~/Documents/Ollie/games && sed -i '' 's/a/b/' drift-core.html"), "fix it", False),
    ]
    bad = 0
    for (tool, inp), said, blocked in cases:
        got = decide(tool, inp, said) is not None
        if got != blocked:
            bad += 1
            print("FAIL", tool, json.dumps(inp)[:110], "| said:", repr(said), "| blocked:", got, "want", blocked,
                  "|", actions(tool, inp))
    # Apps Ollie opened itself may be quit; ones that were already open may not.
    q = B("osascript -e 'tell application \"Photo Booth\" to quit'")
    for opened, blocked in (({"photo booth"}, False), (set(), True)):
        if (decide(*q, "use atlas", opened=opened) is not None) != blocked:
            bad += 1
            print("FAIL opened", opened)
    # Said-file windows.
    import tempfile
    now = time.time()
    with tempfile.NamedTemporaryFile("w", delete=False, suffix=".txt") as f:
        f.write(f"{now - 200}\tP\tshut down my Mac\n{now - 100}\tP\tclose all my tabs\n{now}\tC\tdo it\n")
    power, close = read_said(f.name, now)
    os.unlink(f.name)
    if permits("shutdown", power) or not permits("close", close):
        bad += 1
        print("FAIL said windows", repr(power), repr(close))
    cases += [0, 0]
    print("power_guard self-test:", len(cases) - bad, "of", len(cases), "ok")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
