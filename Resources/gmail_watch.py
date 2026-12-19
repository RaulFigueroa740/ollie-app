#!/usr/bin/python3
"""Watch Gmail for new mail without a password, an API key or page JavaScript (for Ollie's watchers).

Gmail puts the unread count in its tab's title ("Inbox (12) - you@gmail.com - Gmail"). This reads the titles of the
Gmail tabs in Chrome (and Safari) with plain AppleScript every --every seconds, and prints ONE line each time the
count goes up, so a watcher's "follow" wakes Ollie, which then reads the inbox (/page) and does what the user asked
("tell me when a Gmail comes in", "tell me if it's from school").

  gmail_watch.py --follow [--every 30] [--account 0]
  gmail_watch.py --once                        # print the count now and exit

No Gmail tab open: it opens one in Chrome in the background once (through Ollie's /page, nothing comes forward), and
says so on stderr. Chrome must be signed in to Gmail. A count that drops (mail read) is not an event.
Ends when Ollie (the parent) is gone.
"""
import argparse
import os
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request

PORT = os.environ.get("OLLIE_PORT", "8180")

TITLES = {
    "Google Chrome": '''
        set out to ""
        tell application "Google Chrome"
            repeat with w in windows
                repeat with t in tabs of w
                    if (URL of t) contains "mail.google.com" then set out to out & (title of t) & linefeed
                end repeat
            end repeat
        end tell
        return out''',
    "Safari": '''
        set out to ""
        tell application "Safari"
            repeat with w in windows
                repeat with t in tabs of w
                    if (URL of t) contains "mail.google.com" then set out to out & (name of t) & linefeed
                end repeat
            end repeat
        end tell
        return out''',
}


def running(app):
    r = subprocess.run(["pgrep", "-xq", "Google Chrome" if app == "Google Chrome" else app])
    return r.returncode == 0


def titles():
    """(titles of every Gmail tab, a problem or None)"""
    out, problem = [], None
    for app, script in TITLES.items():
        if not running(app):
            continue
        r = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=20)
        if r.returncode != 0:
            err = r.stderr.strip()
            if "-1743" in err or "not allowed" in err.lower() or "not authorized" in err.lower():
                problem = f"error: not authorized to read {app}'s tabs: allow Ollie to control {app} (System Settings → Privacy & Security → Automation)"
            continue
        out += [l.strip() for l in r.stdout.splitlines() if l.strip()]
    return out, problem


def unread(ts):
    """The inbox count from the titles (the largest, if several Gmail tabs), or None when no tab shows one."""
    counts = []
    for t in ts:
        m = re.search(r"\((\d[\d,]*)\)", t)
        if m:
            counts.append(int(m.group(1).replace(",", "")))
        elif re.search(r"\binbox\b", t, re.I):
            counts.append(0)   # "Inbox - you@gmail.com - Gmail": nothing unread
    return max(counts) if counts else None


def open_tab(account):
    url = f"https://mail.google.com/mail/u/{account}/#inbox"
    q = urllib.parse.urlencode({"app": "Chrome", "url": url, "max": "200", "wait": "15"})
    try:
        urllib.request.urlopen(f"http://127.0.0.1:{PORT}/page?{q}", timeout=40).read()
    except Exception as e:
        print(f"couldn't open a Gmail tab: {e}", file=sys.stderr, flush=True)


def follow(every, account):
    last = None
    opened = False
    quiet_since = 0
    print("following Gmail's unread count", file=sys.stderr, flush=True)
    while True:
        if os.getppid() == 1:
            return 0
        try:
            ts, problem = titles()
        except subprocess.TimeoutExpired:
            ts, problem = [], None
        if problem and not ts:
            print(problem, file=sys.stderr, flush=True)
            return 4
        n = unread(ts)
        if n is None:
            if not opened:
                opened = True
                print("no Gmail tab open: opening one in Chrome in the background", file=sys.stderr, flush=True)
                open_tab(account)
                continue
            if time.time() - quiet_since > 1800:
                quiet_since = time.time()
                print("no Gmail tab with a count (closed, or signed out); waiting for one", file=sys.stderr, flush=True)
        else:
            if last is not None and n > last:
                print(f"New Gmail: unread went {last} → {n} (tab: {ts[0][:120]}). Read the newest with "
                      f"/page (REPORTS → Gmail) to see what came in.", flush=True)
            last = n
        time.sleep(every)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--follow", action="store_true")
    ap.add_argument("--once", action="store_true")
    ap.add_argument("--every", type=float, default=30)
    ap.add_argument("--account", default="0", help="Gmail's /mail/u/<n>/ account number")
    a = ap.parse_args()
    if a.follow:
        return follow(max(10.0, a.every), a.account)
    ts, problem = titles()
    if problem and not ts:
        print(problem)
        return 1
    n = unread(ts)
    print("no Gmail tab open" if n is None else f"unread: {n} ({len(ts)} Gmail tab(s))")
    return 0


if __name__ == "__main__":
    sys.exit(main())
