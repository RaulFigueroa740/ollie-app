#!/usr/bin/python3
"""Recent iMessages / texts for Ollie's "check my messages" report.

Reads ~/Library/Messages/chat.db (read-only) and prints each conversation that had messages in the
last --hours, newest conversation first, with its messages oldest → newest ("Me:" = the user).
Names come from Contacts when they can be read, else the phone number / email.

Needs Full Disk Access for Ollie (the agent runs as Ollie's child process). Without it, prints a line
starting with "error: Full Disk Access" so the agent can fall back to reading the Messages window.

  messages.py [--hours 24] [--chat "Mama"] [--unread] [--max 12]
"""
import argparse
import glob
import os
import re
import sqlite3
import sys
import time

DB = os.environ.get("OLLIE_MESSAGES_DB") or os.path.expanduser("~/Library/Messages/chat.db")
APPLE_EPOCH = 978307200  # 2001-01-01


def connect(path):
    return sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=2)


def digits(s):
    d = re.sub(r"\D", "", s or "")
    return d[-10:] if len(d) >= 10 else d


def contacts():
    """handle (last 10 digits of a phone, or lowercased email) → name, from the Contacts databases."""
    names = {}
    paths = glob.glob(os.path.expanduser("~/Library/Application Support/AddressBook/Sources/*/AddressBook-v22.abcddb"))
    paths.append(os.path.expanduser("~/Library/Application Support/AddressBook/AddressBook-v22.abcddb"))
    for p in paths:
        if not os.path.exists(p):
            continue
        try:
            c = connect(p)
            people = {}
            for pk, first, last, nick, org in c.execute(
                    "SELECT Z_PK, ZFIRSTNAME, ZLASTNAME, ZNICKNAME, ZORGANIZATION FROM ZABCDRECORD"):
                n = " ".join(x for x in (first, last) if x) or nick or org
                if n:
                    people[pk] = n
            for owner, num in c.execute("SELECT ZOWNER, ZFULLNUMBER FROM ZABCDPHONENUMBER"):
                if owner in people and digits(num):
                    names.setdefault(digits(num), people[owner])
            for owner, addr in c.execute("SELECT ZOWNER, ZADDRESS FROM ZABCDEMAILADDRESS"):
                if owner in people and addr:
                    names.setdefault(addr.lower(), people[owner])
            c.close()
        except sqlite3.Error:
            continue
    return names


def who(handle, names):
    if not handle:
        return "Unknown"
    return names.get(handle.lower()) or names.get(digits(handle)) or handle


def body_text(text, attributed):
    """The message text. Newer macOS leaves `text` empty and keeps it in the archived attributedBody."""
    if text:
        return text
    if not attributed:
        return ""
    b = bytes(attributed)
    i = b.find(b"NSString")
    if i < 0:
        return ""
    j = i + len(b"NSString") + 5          # class info, then the length-prefixed UTF-8 string
    if j >= len(b):
        return ""
    n = b[j]
    j += 1
    if n == 0x81:
        n = int.from_bytes(b[j:j + 2], "little"); j += 2
    elif n == 0x82:
        n = int.from_bytes(b[j:j + 3], "little"); j += 3
    elif n == 0x83:
        n = int.from_bytes(b[j:j + 4], "little"); j += 4
    return b[j:j + n].decode("utf-8", "replace")


def when(apple_ns):
    secs = apple_ns / 1e9 if apple_ns > 1e12 else apple_ns  # nanoseconds since macOS 10.13
    t = time.localtime(secs + APPLE_EPOCH)
    today = time.localtime()
    if t.tm_yday == today.tm_yday and t.tm_year == today.tm_year:
        return time.strftime("%-I:%M %p", t)
    return time.strftime("%a %-I:%M %p", t)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--hours", type=float, default=24)
    ap.add_argument("--chat", default="", help="only conversations whose name/people contain these words")
    ap.add_argument("--unread", action="store_true", help="only conversations with unread messages")
    ap.add_argument("--max", type=int, default=12, help="messages per conversation")
    a = ap.parse_args()

    try:
        db = connect(DB)
        db.execute("SELECT 1 FROM message LIMIT 1")
    except sqlite3.Error as e:
        if "authorization denied" in str(e) or "unable to open" in str(e):
            print("error: Full Disk Access is missing for Ollie, so the Messages database can't be read. "
                  "Read the Messages window instead (open -g -a Messages, get_window_state).")
        else:
            print(f"error: {e}")
        return 1

    names = contacts()
    since = (time.time() - APPLE_EPOCH - a.hours * 3600) * 1e9
    rows = db.execute("""
        SELECT c.ROWID, c.display_name, c.chat_identifier, m.is_from_me, m.is_read, m.date, h.id,
               m.text, m.attributedBody, m.associated_message_type, m.cache_has_attachments
        FROM message m
        JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        JOIN chat c ON c.ROWID = cmj.chat_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE m.date > ?
        ORDER BY m.date
    """, (since,)).fetchall()

    members = {}
    for chat_id, hid in db.execute(
            "SELECT chj.chat_id, h.id FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id"):
        members.setdefault(chat_id, []).append(who(hid, names))

    chats = {}
    for chat_id, display, ident, mine, read, date, hid, text, attr, assoc, attach in rows:
        if assoc and assoc != 0:          # tapbacks ("Loved …") and other reactions
            continue
        t = body_text(text, attr).replace("￼", "").strip()
        if not t and attach:
            t = "[attachment]"
        if not t:
            continue
        c = chats.setdefault(chat_id, {"name": display or "", "ident": ident, "msgs": [], "unread": 0, "last": 0})
        sender = "Me" if mine else who(hid, names)
        c["msgs"].append(f"{when(date)} {sender}: {t[:300]}")
        if not mine and not read:
            c["unread"] += 1
        c["last"] = max(c["last"], date)

    out = []
    want = a.chat.lower().split()
    for chat_id, c in sorted(chats.items(), key=lambda kv: -kv[1]["last"]):
        people = members.get(chat_id, [])
        name = c["name"] or (", ".join(people) if people else who(c["ident"], names))
        hay = (name + " " + " ".join(people)).lower()
        if want and not all(w in hay for w in want):
            continue
        if a.unread and not c["unread"]:
            continue
        group = len(people) > 1
        head = f"== {name}" + (f" (group: {', '.join(people[:6])})" if group and c["name"] else "") \
            + (f" · {c['unread']} unread" if c["unread"] else "")
        out.append(head)
        out.extend("  " + m for m in c["msgs"][-a.max:])
    if not out:
        print(f"No messages in the last {a.hours:g} hours" + (f" matching '{a.chat}'" if a.chat else "") + ".")
    else:
        print("\n".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
