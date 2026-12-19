#!/usr/bin/python3
"""Follow notification banners as they appear (for Ollie's watchers; no Full Disk Access needed).

Every new banner on screen (Messages, Mail, Gmail in Chrome, Slack…) becomes one stdout line, so a watcher's
"follow" command can wake Ollie's brain when a text or an email arrives:

  notifications.py --follow [--match "Jamie"] [--reply-only] [--poll 1]
  notifications.py --once                      # print what's on screen now and exit

It asks Ollie's own server for the banners (GET 127.0.0.1:<port>/notify?json=1, read over Accessibility), once a
second. Banners stay on screen ~5 s, so one a second catches each. A banner isn't shown when its chat is already open
in front, the screen is locked, or a Focus mode hides it. Ends when Ollie (the parent) is gone.

--match: all these words must be in the banner (a sender's name, an app). --reply-only: only banners with a Reply
button (texts, and Mail), the way messages.py uses it. Status goes to stderr; stdout lines are events.
"""
import argparse
import json
import os
import sys
import time
import urllib.request

PORT = os.environ.get("OLLIE_PORT", "8180")


def banners():
    with urllib.request.urlopen(f"http://127.0.0.1:{PORT}/notify?json=1", timeout=4) as r:
        raw = r.read().decode("utf-8", "replace").strip()
    if not raw.startswith("["):   # an older Ollie answers in plain text ("no notifications on screen")
        if raw.startswith("no notifications"):
            return []
        raise RuntimeError("this Ollie can't list banners as JSON yet (rebuild it): " + raw[:80])
    data = json.loads(raw)
    return data if isinstance(data, list) else []


def follow(match, reply_only, poll, fmt):
    seen = {}   # banner text → when first seen (kept 15 min, so a banner that stays isn't new each second)
    errors = 0
    print("following notification banners" + (f" mentioning '{' '.join(match)}'" if match else ""), file=sys.stderr, flush=True)
    while True:
        if os.getppid() == 1:
            return 0
        try:
            now_list = banners()
            errors = 0
        except Exception as e:
            errors += 1
            if errors in (1, 30):
                print(f"can't reach Ollie's server on {PORT}: {e}", file=sys.stderr, flush=True)
            time.sleep(min(10, poll * errors))
            continue
        now = time.time()
        for k in [k for k, t in seen.items() if now - t > 900]:
            del seen[k]
        for b in now_list:
            text = " ".join(str(b.get("text", "")).split())
            if not text or text in seen:
                continue
            seen[text] = now
            low = text.lower()
            if match and not all(w in low for w in match):
                continue
            acts = [str(a).lower() for a in b.get("actions", [])]
            if reply_only and not any("reply" in a for a in acts):
                continue
            print(fmt(text), flush=True)
        time.sleep(poll)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--follow", action="store_true")
    ap.add_argument("--once", action="store_true")
    ap.add_argument("--match", default="", help="words that must all be in the banner")
    ap.add_argument("--reply-only", action="store_true", help="only banners with a Reply button (texts)")
    ap.add_argument("--poll", type=float, default=1.0)
    a = ap.parse_args()
    if a.once or not a.follow:
        for b in banners():
            print(f"{b.get('text', '')} [{', '.join(b.get('actions', []))}]")
        return 0
    return follow(a.match.lower().split(), a.reply_only, max(0.4, a.poll), lambda t: f"Notification: {t}")


if __name__ == "__main__":
    sys.exit(main())
