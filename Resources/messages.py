#!/usr/bin/python3
"""Recent iMessages / texts for Ollie's "check my messages" report.

Reads ~/Library/Messages/chat.db (read-only) and prints each conversation that had messages in the
last --hours, newest conversation first, with its messages oldest → newest ("Me:" = the user).
Names come from Contacts when they can be read, else the phone number / email.

Needs Full Disk Access for Ollie (the agent runs as Ollie's child process). Without it, prints a line
starting with "error: Full Disk Access" so the agent can fall back to reading the Messages window.

  messages.py [--hours 24] [--chat "Mama"] [--unread] [--max 12]
  messages.py --follow [--chat "Mama"] [--context 4]   (for Ollie's watchers: runs until stopped and prints ONE line
      per new incoming message as it arrives, with the last few messages of that chat for context; without Full Disk
      Access it follows the Messages notification banners instead, via notifications.py)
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


def chat_names(db, names):
    """chat ROWID → (shown name, people)"""
    members = {}
    for chat_id, hid in db.execute(
            "SELECT chj.chat_id, h.id FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id"):
        members.setdefault(chat_id, []).append(who(hid, names))
    out = {}
    for chat_id, display, ident in db.execute("SELECT ROWID, display_name, chat_identifier FROM chat"):
        people = members.get(chat_id, [])
        out[chat_id] = (display or (", ".join(people) if people else who(ident, names)), people)
    return out


def follow(db, names, want, context, poll):
    """Print one line per new message someone else sends (in chats matching `want`), as it arrives. Stdout lines are
    events for Ollie's watcher, so status goes to stderr. Ends when Ollie (the parent) is gone."""
    last = db.execute("SELECT MAX(ROWID) FROM message").fetchone()[0] or 0
    chats = chat_names(db, names)
    print(f"following new messages (after row {last})" + (f" in chats matching '{' '.join(want)}'" if want else ""),
          file=sys.stderr, flush=True)
    while True:
        if os.getppid() == 1:
            return 0
        time.sleep(poll)
        try:
            rows = db.execute("""
                SELECT m.ROWID, cmj.chat_id, m.is_from_me, h.id, m.text, m.attributedBody,
                       m.associated_message_type, m.cache_has_attachments
                FROM message m
                JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                LEFT JOIN handle h ON h.ROWID = m.handle_id
                WHERE m.ROWID > ? ORDER BY m.ROWID
            """, (last,)).fetchall()
        except sqlite3.Error as e:
            print(f"read failed: {e}", file=sys.stderr, flush=True)
            time.sleep(3)
            continue
        for rowid, chat_id, mine, hid, text, attr, assoc, attach in rows:
            last = max(last, rowid)
            if mine or (assoc and assoc != 0):
                continue
            if chat_id not in chats:
                chats = chat_names(db, names)
            name, people = chats.get(chat_id, ("?", []))
            hay = (name + " " + " ".join(people)).lower()
            if want and not all(w in hay for w in want):
                continue
            t = body_text(text, attr).replace("\ufffc", "").strip() or ("[attachment]" if attach else "")
            if not t:
                continue
            earlier = []
            if context > 0:
                for m2, h2, tx2, at2, as2 in db.execute("""
                        SELECT m.is_from_me, h.id, m.text, m.attributedBody, m.associated_message_type
                        FROM message m JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                        LEFT JOIN handle h ON h.ROWID = m.handle_id
                        WHERE cmj.chat_id = ? AND m.ROWID < ? ORDER BY m.ROWID DESC LIMIT ?""",
                        (chat_id, rowid, context * 2)):
                    if as2 and as2 != 0:
                        continue
                    b = body_text(tx2, at2).replace("\ufffc", "").strip()
                    if b:
                        earlier.append(f'{"Me" if m2 else who(h2, names)}: "{b[:160]}"')
                    if len(earlier) >= context:
                        break
            sender = who(hid, names)
            group = f" in {name}" if len(people) > 1 else ""
            line = f'New text from {sender}{group}: "{t[:400]}"'
            if earlier:
                line += " | earlier, oldest first: " + " / ".join(reversed(earlier))
            print(line.replace("\n", " "), flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--hours", type=float, default=24)
    ap.add_argument("--chat", default="", help="only conversations whose name/people contain these words")
    ap.add_argument("--unread", action="store_true", help="only conversations with unread messages")
    ap.add_argument("--max", type=int, default=12, help="messages per conversation")
    ap.add_argument("--follow", action="store_true", help="keep running; one line per new incoming message")
    ap.add_argument("--context", type=int, default=4, help="with --follow: earlier messages shown with each new one")
    ap.add_argument("--poll", type=float, default=1.0, help="with --follow: seconds between checks")
    a = ap.parse_args()

    try:
        db = connect(DB)
        db.execute("SELECT 1 FROM message LIMIT 1")
    except sqlite3.Error as e:
        if "authorization denied" in str(e) or "unable to open" in str(e):
            # The brain then said "the chat won't open from here" (Dec 17): give it the one command that opens it.
            how = "open -g -a Messages"
            if a.chat and not a.follow:
                try:
                    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
                    from send_message import resolve
                    kind, target, _ = resolve(a.chat)
                    if kind == "person":
                        how = f'open -g "sms:{target}" (opens that chat)'
                except Exception:
                    pass
            msg = ("error: Full Disk Access is missing for Ollie, so the Messages database can't be read. "
                   f"Read the Messages window instead: {how}, then get_window_state on Messages "
                   "(query the names, previews and times). Sending still works (send_message.py).")
        else:
            msg = f"error: {e}"
        if a.follow and ("authorization denied" in str(e) or "unable to open" in str(e)):
            # No Full Disk Access: follow the texts' notification banners instead (Dec 18: the Jamie auto-reply
            # died here at once, so his "should we get dinner tonight?" was never seen). Only what the banner shows
            # (sender + text), no earlier messages; nothing when the chat is already open in front on the Mac.
            print("no Full Disk Access: following Messages notification banners instead", file=sys.stderr, flush=True)
            sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
            import notifications
            return notifications.follow(a.chat.lower().split(), True, max(0.4, a.poll), lambda t: (
                f'New text (from a notification banner: sender and text only, no earlier messages; read the chat with '
                f'messages.py --chat or the Messages window if you need more): "{t[:400]}"'))
        # --follow runs under a watcher, where every stdout line is a new text: an error there goes to stderr.
        print(msg, file=sys.stderr if a.follow else sys.stdout)
        return 3 if a.follow else 1

    names = contacts()
    if a.follow:
        return follow(db, names, a.chat.lower().split(), a.context, max(0.3, a.poll))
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
