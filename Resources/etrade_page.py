#!/usr/bin/env python3
"""Read the user's E*TRADE page from Safari, for "how much did I make today" / "what's my portfolio at".

Ollie never signs in: the user signs in to E*TRADE in Safari himself. This only reads the text of the
E*TRADE tab(s) already open, through Safari's own AppleScript `text` property (no page JavaScript, no
clicks, no typing), and says whether the page looks signed in.

Output, first lines:
  STATE: signed-in | signed-out | not-loaded | unknown | no-tab | safari-closed
  URL: …   TITLE: …   (then a blank line and the page text)

  --show     make the chosen tab the current tab of its window first (a tab Safari unloaded reads empty)
  --all      print every E*TRADE tab, not just the best one
  --max N    cap the page text at N characters (default 16000)
  --fresh N  reload the tab first (Safari reload, no clicks) if the page's own "Refresh …"/"as of …" time is more
             than N minutes old while the US market is open; prints AS OF: <that time>
  --reload   reload the tab first, always
  --test     check the signed-in guess on sample text, then exit
"""
import re
import subprocess
import sys
import time
from datetime import datetime
from zoneinfo import ZoneInfo

ET = ZoneInfo("America/New_York")

SEP_TAB = "\u001e"    # between tabs
SEP_FIELD = "\u001f"  # between fields of a tab

LIST_SCRIPT = f'''
if application "Safari" is not running then return "SAFARI-CLOSED"
tell application "Safari"
  set out to ""
  set wi to 0
  repeat with w in windows
    set wi to wi + 1
    set ti to 0
    try
      set cur to index of current tab of w
    on error
      set cur to 0
    end try
    repeat with t in tabs of w
      set ti to ti + 1
      set u to ""
      try
        set u to URL of t
      end try
      if u contains "etrade.com" then
        set n to ""
        set x to ""
        try
          set n to name of t
        end try
        try
          set x to text of t
        end try
        if x is missing value then set x to ""
        set out to out & wi & "{SEP_FIELD}" & ti & "{SEP_FIELD}" & (ti = cur) & "{SEP_FIELD}" & u & "{SEP_FIELD}" & n & "{SEP_FIELD}" & x & "{SEP_TAB}"
      end if
    end repeat
  end repeat
  return out
end tell
'''


def osa(script: str) -> str:
    r = subprocess.run(["/usr/bin/osascript", "-e", script], capture_output=True, text=True, timeout=20)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip() or "osascript failed")
    return r.stdout.rstrip("\n")


def state_of(text: str, url: str = "") -> str:
    """A guess from the page's own words: signed in pages have "Log Off"; the log-on page asks for a user ID."""
    t = " ".join(text.lower().split())
    if not t:
        return "not-loaded"
    if any(p in t for p in ("log off", "logoff", "log out", "sign out")):
        return "signed-in"
    if any(p in t for p in ("session has expired", "session expired", "timed out", "you have been logged off",
                            "you've been logged off", "have been logged out")):
        return "signed-out"
    if ("log on" in t or "log in" in t or "sign in" in t) and ("user id" in t or "password" in t):
        return "signed-out"
    if "/login" in url.lower() or "/logon" in url.lower():
        return "signed-out"
    return "unknown"


def tabs():
    raw = osa(LIST_SCRIPT)
    if raw == "SAFARI-CLOSED":
        return None
    out = []
    for chunk in raw.split(SEP_TAB):
        if not chunk.strip():
            continue
        f = chunk.split(SEP_FIELD)
        if len(f) < 6:
            continue
        w, t, cur, url, name, text = f[0], f[1], f[2], f[3], f[4], SEP_FIELD.join(f[5:])
        out.append({"w": int(w), "t": int(t), "current": cur.strip() == "true", "url": url, "title": name,
                    "text": text, "state": state_of(text, url)})
    return out


def score(tab) -> tuple:
    rank = {"signed-in": 3, "unknown": 2, "signed-out": 1, "not-loaded": 0}[tab["state"]]
    u = tab["url"].lower()
    money = any(k in u for k in ("portfolio", "position", "complete", "account", "balance", "overview"))
    return (rank, money, tab["current"])


def clean(text: str, cap: int) -> str:
    lines, blank = [], False
    for line in text.splitlines():
        line = line.strip()
        if not line:
            if not blank and lines:
                lines.append("")
            blank = True
            continue
        blank = False
        lines.append(line)
    s = "\n".join(lines).strip()
    return s if len(s) <= cap else s[:cap] + "\n[… cut at %d characters]" % cap


AS_OF = re.compile(r"(?:Refresh|as of)\s+([A-Z][a-z]{2} \d{1,2}, \d{4}, \d{1,2}:\d{2} [AP]M) ET")


def as_of(text: str):
    """The page's own timestamp for its numbers ("Refresh Dec 18, 2026, 3:01 PM ET"), newest one found."""
    best = None
    for m in AS_OF.finditer(text):
        try:
            t = datetime.strptime(m.group(1), "%b %d, %Y, %I:%M %p").replace(tzinfo=ET)
        except ValueError:
            continue
        best = t if best is None or t > best else best
    return best


def market_open(now: datetime) -> bool:
    now = now.astimezone(ET)
    if now.weekday() >= 5:
        return False
    minutes = now.hour * 60 + now.minute
    return 9 * 60 + 30 <= minutes <= 16 * 60 + 5


def reload(tab) -> None:
    """Load the tab's own URL again (like ⌘R) and wait for its numbers to come back."""
    url = tab["url"].replace('"', '%22')
    osa(f'tell application "Safari" to set URL of tab {tab["t"]} of window {tab["w"]} to "{url}"')
    time.sleep(1.2)
    deadline = time.time() + 12
    last = None
    while time.time() < deadline:
        try:
            x = osa(f'tell application "Safari" to get text of tab {tab["t"]} of window {tab["w"]}')
        except Exception:
            x = ""
        st = state_of(x, tab["url"])
        if st == "signed-out" or (st == "signed-in" and x == last and ("Gain" in x or "Value" in x)):
            return
        last = x
        time.sleep(0.6)


def show(tab):
    osa(f'tell application "Safari" to set current tab of window {tab["w"]} to tab {tab["t"]} of window {tab["w"]}')


def selftest() -> bool:
    cases = [
        ("Accounts Trading Portfolios Log Off Net Account Value $10,250.00 Day's Gain $123.40", "signed-in"),
        ("Log On to E*TRADE User ID Password Forgot User ID?", "signed-out"),
        ("Your session has expired. Please log on again.", "signed-out"),
        ("", "not-loaded"),
        ("E*TRADE from Morgan Stanley Open an account Pricing", "unknown"),
    ]
    ok = True
    for text, want in cases:
        got = state_of(text)
        if got != want:
            ok = False
            print(f"FAIL {want!r} got {got!r}: {text[:50]}")
    t = as_of("refreshRefresh Dec 18, 2026, 3:01 PM ETsettings … Real-time quotes as of Dec 18, 2026, 3:05 PM ET")
    if not t or (t.hour, t.minute) != (15, 5):
        ok = False
        print(f"FAIL as_of got {t}")
    if market_open(datetime(2026, 12, 19, 11, 0, tzinfo=ET)) or not market_open(datetime(2026, 12, 18, 11, 0, tzinfo=ET)):
        ok = False
        print("FAIL market_open")
    print("ok" if ok else "failed")
    return ok


def main():
    args = sys.argv[1:]
    if "--test" in args:
        sys.exit(0 if selftest() else 1)
    cap = 16000
    if "--max" in args:
        cap = int(args[args.index("--max") + 1])
    try:
        found = tabs()
    except Exception as e:  # Automation permission, Safari busy…
        print(f"STATE: error\nOllie couldn't read Safari's tabs (not a sign-in problem; he may still be signed in): {e}")
        sys.exit(1)
    if found is None:
        print("STATE: safari-closed")
        return
    if not found:
        print("STATE: no-tab")
        return
    found.sort(key=score, reverse=True)
    if "--show" in args and not found[0]["current"]:
        show(found[0])
        found = sorted(tabs() or [], key=score, reverse=True) or found
    fresh = int(args[args.index("--fresh") + 1]) if "--fresh" in args else None
    top = found[0]
    stamp = as_of(top["text"])
    now = datetime.now(ET)
    stale = fresh is not None and top["state"] == "signed-in" and market_open(now) and \
        (stamp is None or (now - stamp).total_seconds() > fresh * 60)
    if "--reload" in args or stale:
        reload(top)
        found = sorted(tabs() or [], key=score, reverse=True) or found
    for tab in (found if "--all" in args else found[:1]):
        print(f"STATE: {tab['state']}")
        print(f"URL: {tab['url']}")
        print(f"TITLE: {tab['title']}")
        stamp = as_of(tab["text"])
        if stamp:
            print(f"AS OF: {stamp.strftime('%a %b %-d, %-I:%M %p')} ET")
        if len(found) > 1 and "--all" not in args:
            print(f"(also open: {len(found) - 1} more E*TRADE tab(s); --all prints them)")
        print()
        if tab["state"] == "signed-out":
            print("(The log-on page. Ollie never signs in: the user does.)")
        else:
            print(clean(tab["text"], cap))
        print()


if __name__ == "__main__":
    main()
