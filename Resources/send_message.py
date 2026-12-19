#!/usr/bin/python3
"""Send a text (iMessage, else SMS) to a contact, always to their phone number or email.

Sending to a bare name ("participant \"Jamal\"") makes Messages start a dead chat with no number,
so this script finds the person first: in the Contacts databases when they can be read, else by
asking the Contacts app. A group chat can be named too ("Family Chat"). A phone number or email
is sent to as is. Nothing is sent when no contact matches: it prints the closest names instead.

  send_message.py --to "Jamal" --text "hey"                  # one text
  send_message.py --to "Papa" --text "hi" --text "it's Ollie" # several texts, in order
  send_message.py --to "Jamal" --text "hi" --repeat 5          # the same text 5 times
  send_message.py --to "305-555-0144" --file /tmp/shot.png     # a picture / file
  send_message.py --to "Jamal" --stdin                         # one text per line on stdin
  send_message.py --to "Jamal" --dry-run                       # only say who it would go to
  send_message.py --to me --text "…"                            # the Mac's own user (me card / iCloud address)
"""
import argparse
import difflib
import glob
import json
import os
import re
import sqlite3
import subprocess
import sys
import unicodedata

AB_DIR = os.path.expanduser("~/Library/Application Support/AddressBook")
CHAT_DB = os.environ.get("OLLIE_MESSAGES_DB") or os.path.expanduser("~/Library/Messages/chat.db")


def norm(s):
    s = unicodedata.normalize("NFKD", s or "").encode("ascii", "ignore").decode()
    return " ".join(re.sub(r"[^a-z0-9 ]+", " ", s.lower()).split())


def handle_of(s):
    """A phone number or email typed as the recipient, normalized; else None."""
    s = s.strip()
    if re.fullmatch(r"[^@\s]+@[^@\s]+\.[a-zA-Z]{2,}", s):
        return s.lower()
    if re.fullmatch(r"\+?[\d\s().\-]{7,}", s):
        d = re.sub(r"\D", "", s)
        if s.startswith("+"):
            return "+" + d
        if len(d) == 10:
            return "+1" + d
        if len(d) == 11 and d.startswith("1"):
            return "+" + d
        return d
    return None


def phone(num):
    return handle_of(num) or num


# ---------- contacts ----------

RELATED = {}  # relation word ("father", "mother", …) → contact names, from the me card's Related Names


def contacts_sqlite():
    """[{name, nick, phones:[(label, number)], emails:[…]}] from the AddressBook databases, or None if unreadable."""
    if os.environ.get("OLLIE_CONTACTS_JSON"):  # tests: a made-up address book
        with open(os.environ["OLLIE_CONTACTS_JSON"]) as f:
            data = json.load(f)
        for rel, name in (data.get("related") or {}).items():
            RELATED.setdefault(rel, []).append(name)
        return [dict(p, phones=[tuple(x) for x in p.get("phones", [])], emails=p.get("emails", []),
                     nick=p.get("nick", "")) for p in data["people"]]
    paths = glob.glob(AB_DIR + "/Sources/*/AddressBook-v22.abcddb") + [AB_DIR + "/AddressBook-v22.abcddb"]
    people, readable = {}, False
    for p in paths:
        if not os.path.exists(p):
            continue
        try:
            c = sqlite3.connect(f"file:{p}?mode=ro", uri=True, timeout=2)
            rows = c.execute("SELECT Z_PK, ZFIRSTNAME, ZLASTNAME, ZNICKNAME, ZORGANIZATION FROM ZABCDRECORD").fetchall()
            readable = True
            local = {}
            for pk, first, last, nick, org in rows:
                name = " ".join(x.strip() for x in (first, last) if x and x.strip()) or (org or "").strip()
                if name or nick:
                    local[pk] = {"name": name or nick, "nick": (nick or "").strip(), "phones": [], "emails": []}
            for owner, num, label in c.execute("SELECT ZOWNER, ZFULLNUMBER, ZLABEL FROM ZABCDPHONENUMBER"):
                if owner in local and num:
                    local[owner]["phones"].append((label or "", num))
            for owner, addr in c.execute("SELECT ZOWNER, ZADDRESS FROM ZABCDEMAILADDRESS"):
                if owner in local and addr:
                    local[owner]["emails"].append(addr)
            try:  # Related Names on a card ("_$!<Father>!$_" → "Papa"): "dad" finds whoever the user marked as father
                for _owner, rname, label in c.execute("SELECT ZOWNER, ZNAME, ZLABEL FROM ZABCDRELATEDNAME"):
                    rel = norm(re.sub(r"[_$!<>]", " ", label or ""))
                    if rel and rname:
                        RELATED.setdefault(rel, []).append(rname)
            except sqlite3.Error:
                pass
            c.close()
            for pk, v in local.items():
                people[(p, pk)] = v
        except sqlite3.Error:
            continue
    return list(people.values()) if readable else None


def osa(script, *args, lang="JavaScript", timeout=30):
    cmd = ["osascript"] + (["-l", "JavaScript"] if lang == "JavaScript" else []) + ["-e", script] + list(args)
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout).strip())
    return r.stdout.strip()


def app_running(name):
    return subprocess.run(["pgrep", "-xq", name]).returncode == 0


def contacts_app():
    """Same shape, read through the Contacts app (needs only Automation permission). Quits it again if it was closed."""
    was_open = app_running("Contacts")
    js = """
    const C = Application("Contacts");
    const ps = C.people;
    const names = ps.name(), nicks = ps.nickname(), phones = ps.phones.value(),
          labels = ps.phones.label(), emails = ps.emails.value();
    JSON.stringify(names.map((n, i) => ({name: n || "", nick: nicks[i] || "",
        phones: (phones[i] || []).map((v, j) => [(labels[i] || [])[j] || "", v]),
        emails: emails[i] || []})));
    """
    try:
        return json.loads(osa(js, timeout=60))
    finally:
        if not was_open:
            subprocess.run(["osascript", "-e", 'tell application "Contacts" to quit'], capture_output=True)


# "Text my dad" with the contact saved as "Papa❤️" failed 3 times (Dec 17-18: "no contact matches "Dad". Closest: david
# baker"). Each group: the words one person can be called. A word only matches a whole word of a contact's name.
RELATIONS = [
    ("father", ["dad", "daddy", "father", "papa", "papi", "pops", "pop", "pa", "padre", "papito", "dada", "pai"]),
    ("mother", ["mom", "mommy", "mother", "mama", "mami", "mum", "mummy", "ma", "madre", "mamita", "mamma", "mae"]),
    ("brother", ["bro", "brother", "hermano", "bruh", "bubba"]),
    ("sister", ["sis", "sister", "hermana", "sissy"]),
    ("grandmother", ["grandma", "granny", "nana", "abuela", "abuelita", "grandmother", "gma", "nonna", "oma", "buela"]),
    ("grandfather", ["grandpa", "grandpapa", "abuelo", "abuelito", "grandfather", "gpa", "nonno", "opa", "buelo"]),
    ("aunt", ["aunt", "auntie", "aunty", "tia", "titi"]),
    ("uncle", ["uncle", "tio"]),
    ("spouse", ["wife", "husband", "hubby", "wifey"]),
    ("partner", ["girlfriend", "boyfriend", "gf", "bf", "babe", "partner"]),
]
LEAD = re.compile(r"^(?:to\s+)?(?:my|the|our|mi)\s+|'s$")


def relation(query):
    """('father', its words) when the query is a relationship word ("my dad", "Mom"), else (None, [])."""
    q = LEAD.sub("", norm(query)).strip()
    for rel, words in RELATIONS:
        if q in words:
            return rel, words
    return None, []


def relation_score(query, person):
    """98 for the person the me card names as this relation, 90 for a name like "Papa❤️" or "Mom Cell", else 0."""
    rel, words = relation(query)
    if not rel:
        return 0
    names = [norm(person["name"]), norm(person["nick"])]
    for k, related in RELATED.items():
        if rel in k.split() or k in words:
            if any(norm(r) and norm(r) in names for r in related):
                return 98
    for n in names:
        ws = n.split()
        if n in words or (ws and any(w in words and len(w) >= 3 for w in ws)):
            return 90
    return 0


def score(query, *names):
    """How well `query` names this contact: 100 exact … ~40 a likely mishearing, 0 no match."""
    q = norm(query)
    best = 0.0
    for n in names:
        n = norm(n)
        if not n or not q:
            continue
        words = n.split()
        if q == n:
            s = 100
        elif q in words or q == words[0]:
            s = 92
        elif " ".join(q.split()) in n and all(w in words for w in q.split()):
            s = 88
        elif any(w.startswith(q) for w in words) and len(q) >= 3:
            s = 75
        elif q in n and len(q) >= 3:
            s = 65
        else:
            r = max([difflib.SequenceMatcher(None, q, n).ratio()] +
                    [difflib.SequenceMatcher(None, q, w).ratio() for w in words])
            s = 55 * r if r >= 0.7 else 0
        best = max(best, s)
    return best


def best_number(person):
    phones = person["phones"]
    for want in ("iphone", "mobile", "cell"):
        for label, num in phones:
            if want in (label or "").lower():
                return phone(num)
    if phones:
        return phone(phones[0][1])
    if person["emails"]:
        return person["emails"][0].lower()
    return None


# ---------- group chats ----------

def group_chats():
    """([(name, chat id)] of named chats, why it couldn't read them or ""), from chat.db or the Messages app.

    Without Full Disk Access chat.db can't be read, and the old one-shot `M.chats().map(c => c.name())` threw on the
    first chat with no name, so "Family Chat" was never found (4 failed texts, Dec 16-17). Names and ids are now read
    as two lists in one call, chat by chat only if that fails."""
    try:
        db = sqlite3.connect(f"file:{CHAT_DB}?mode=ro", uri=True, timeout=2)
        rows = db.execute("SELECT display_name, guid FROM chat WHERE display_name IS NOT NULL AND display_name != ''").fetchall()
        db.close()
        return rows, ""
    except sqlite3.Error:
        pass
    if os.environ.get("OLLIE_MESSAGES_DB"):
        return [], "test database unreadable"
    js = """
    const M = Application("Messages");
    let out = [];
    try {
        const n = M.chats.name(), i = M.chats.id();
        out = n.map((x, k) => [x || "", i[k] || ""]);
    } catch (e) {
        const cs = M.chats();
        for (const c of cs) { try { out.push([c.name() || "", c.id()]); } catch (e2) {} }
    }
    JSON.stringify(out.filter(r => r[0] && r[1]));
    """
    try:
        return [(n, i) for n, i in json.loads(osa(js, timeout=20))], ""
    except Exception as e:
        return [], str(e)[:160] or "Messages didn't answer"


def last_texted(handles):
    """handle → how recently it was texted (bigger = more recent), when chat.db can be read."""
    try:
        db = sqlite3.connect(f"file:{CHAT_DB}?mode=ro", uri=True, timeout=2)
        out = {}
        for h in handles:
            d = re.sub(r"\D", "", h)[-10:] if "@" not in h else h
            row = db.execute("SELECT MAX(m.date) FROM message m JOIN handle h ON h.ROWID = m.handle_id "
                             "WHERE h.id LIKE ?", (f"%{d}",)).fetchone()
            out[h] = row[0] or 0
        db.close()
        return out
    except sqlite3.Error:
        return {}


# ---------- resolve ----------

ME_WORDS = {"me", "myself", "self", "my phone", "my iphone", "the user", "owner"}


def own_handle():
    """The Mac user's own number or iMessage address, for texting the user themselves ("--to me": Ollie's questions).
    The me card's mobile number, else any number on it, else its email, else the Mac's iCloud account address."""
    if os.environ.get("OLLIE_OWNER"):
        return handle_of(os.environ["OLLIE_OWNER"]) or os.environ["OLLIE_OWNER"]
    phones, emails = [], []
    paths = glob.glob(AB_DIR + "/Sources/*/AddressBook-v22.abcddb") + [AB_DIR + "/AddressBook-v22.abcddb"]
    for p in paths:
        if not os.path.exists(p):
            continue
        try:
            c = sqlite3.connect(f"file:{p}?mode=ro", uri=True, timeout=2)
            mine = [r[0] for r in c.execute("SELECT Z_PK FROM ZABCDRECORD WHERE ZCONTAINERWHERECONTACTISME IS NOT NULL")]
            for pk in mine:
                for num, label in c.execute("SELECT ZFULLNUMBER, ZLABEL FROM ZABCDPHONENUMBER WHERE ZOWNER = ?", (pk,)):
                    if num:
                        phones.append((0 if "mobile" in (label or "").lower() or "iphone" in (label or "").lower() else 1, num))
                emails += [a for (a,) in c.execute("SELECT ZADDRESS FROM ZABCDEMAILADDRESS WHERE ZOWNER = ?", (pk,)) if a]
            c.close()
        except sqlite3.Error:
            continue
    if phones:
        return handle_of(sorted(phones)[0][1]) or sorted(phones)[0][1]
    try:   # the Apple ID this Mac's iMessage uses is almost always its iCloud account
        r = subprocess.run(["defaults", "read", "MobileMeAccounts", "Accounts"], capture_output=True, text=True, timeout=5)
        m = re.search(r'AccountID\s*=\s*"?([^";\s]+@[^";\s]+)"?', r.stdout)
        if m:
            return m.group(1).lower()
    except Exception:
        pass
    if emails:
        return emails[0].lower()
    return None


def resolve(to):
    """('person'|'chat', handle or chat id, shown name). Raises LookupError with a helpful message."""
    h = handle_of(to)
    if h:
        return "person", h, h
    if norm(to) in ME_WORDS:
        me = own_handle()
        if not me:
            raise LookupError("error: can't find your own number (no number on your card in Contacts and no iCloud "
                              "account). Set it once: curl -s 'localhost:8180/question?me=<your number>'")
        return "person", me, "you"

    people = contacts_sqlite()
    if people is None:
        try:
            people = contacts_app()
        except Exception as e:
            raise LookupError(f"error: can't read Contacts ({e}). Let Ollie control Contacts in System Settings → "
                              "Privacy & Security → Automation, or text by number.")

    # One person saved twice (an entry with the email, another with the number) was "several contacts match
    # "Jamie"" (Dec 18): entries with the same name are one person, with all their numbers and emails.
    merged = {}
    for p in people:
        key = norm(p["name"]) or norm(p["nick"])
        if not key:
            continue
        m = merged.setdefault(key, {"name": p["name"], "nick": p["nick"], "phones": [], "emails": []})
        m["nick"] = m["nick"] or p["nick"]
        m["phones"] += [x for x in p["phones"] if x not in m["phones"]]
        m["emails"] += [x for x in p["emails"] if x not in m["emails"]]
    people = list(merged.values())

    scored = []
    for p in people:
        s = max(score(LEAD.sub("", norm(to)).strip() or to, p["name"], p["nick"]), relation_score(to, p))
        if s and best_number(p):
            scored.append((s, p))
    scored.sort(key=lambda x: -x[0])

    found, why = group_chats()
    bare = LEAD.sub("", norm(to)).strip() or to
    chats = [(max(score(to, n), score(bare, n)), n, cid) for n, cid in found]
    chats = sorted([c for c in chats if c[0] >= 88], key=lambda c: -c[0])
    if chats and (not scored or chats[0][0] > scored[0][0]):
        return "chat", chats[0][2], chats[0][1]

    # A lone near-miss is the mishearing it looks like ("Jamayo" for jamal): same first letter, nobody else close.
    if scored and scored[0][0] < 60 and scored[0][0] >= 38 and (len(scored) == 1 or scored[1][0] < 25) \
            and not relation(to)[0]:
        q = norm(to)
        p = scored[0][1]
        if q[:1] and any(w.startswith(q[:1]) for w in (norm(p["name"]) + " " + norm(p["nick"])).split()):
            return "person", best_number(p), p["name"]

    if not scored or scored[0][0] < 60:
        close = ", ".join(p["name"] for _, p in scored[:5]) or "none"
        more = ""
        if relation(to)[0]:
            more = (" Nobody is saved under a word like that or marked as the user's "
                    f"{relation(to)[0]} on their contact card; if WHAT YOU'VE LEARNED names them, use that name.")
        if why:
            more += f" Group chats couldn't be checked ({why})."
        raise LookupError(f"error: no contact or group chat matches \"{to}\". Closest: {close}. Nothing was sent. "
                          "Run again with --to set to one of these names if one is clearly what was said, "
                          "or with a phone number." + more)

    top = scored[0][0]
    tied = [p for s, p in scored if s >= top - 2]
    # Same person saved twice with the same number isn't a real tie.
    uniq = {}
    for p in tied:
        uniq.setdefault(best_number(p), p)
    tied = list(uniq.values())
    if len(tied) > 1:
        recent = last_texted([best_number(p) for p in tied])
        if recent and any(recent.values()):
            tied.sort(key=lambda p: -recent.get(best_number(p), 0))
            return "person", best_number(tied[0]), tied[0]["name"]
        listing = "; ".join(f"{p['name']} ({best_number(p)})" for p in tied[:6])
        raise LookupError(f"error: several contacts match \"{to}\": {listing}. Nothing was sent. "
                          "Run again with --to set to the full name or the number of the right one.")
    p = tied[0]
    return "person", best_number(p), p["name"]


# ---------- send ----------

SEND = """
on run argv
    set sendKind to item 1 of argv
    set sendTo to item 2 of argv
    set sendFile to item 3 of argv
    set sendMsgs to {}
    if (count of argv) > 3 then set sendMsgs to items 4 thru -1 of argv
    tell application "Messages"
        if sendKind is "chat" then
            set sendDest to chat id sendTo
            repeat with m in sendMsgs
                send (m as text) to sendDest
            end repeat
            if sendFile is not "" then send (POSIX file sendFile) to sendDest
            return "sent"
        end if
        try
            set sendDest to participant sendTo of (1st account whose service type = iMessage)
            repeat with m in sendMsgs
                send (m as text) to sendDest
            end repeat
            if sendFile is not "" then send (POSIX file sendFile) to sendDest
            return "sent"
        on error e1
            set sendDest to participant sendTo of (1st account whose service type = SMS)
            repeat with m in sendMsgs
                send (m as text) to sendDest
            end repeat
            if sendFile is not "" then send (POSIX file sendFile) to sendDest
            return "sent by SMS"
        end try
    end tell
end run
"""


def self_test():
    """--test: resolve names against a made-up address book and chat.db (nothing is sent, nothing real is read)."""
    import tempfile
    d = tempfile.mkdtemp()
    book = {"people": [
        {"name": "Papa\u2764\ufe0f", "phones": [["iPhone", "+1 305 555 0111"]]},
        {"name": "David Baker", "phones": [["mobile", "+1 305 111 2222"]]},
        {"name": "Mama", "phones": [["mobile", "(305) 333-4444"]]},
        {"name": "Jamie Lee", "emails": ["jamie@example.com"]},
        {"name": "Jamie Lee", "phones": [["mobile", "+13055550133"]]},
        {"name": "jamal", "phones": [["mobile", "+13055550122"]]},
        {"name": "Jordan Smith", "phones": [["mobile", "+13055550000"]]},
        {"name": "Lena Smith", "phones": [["mobile", "+13055550001"]]},
        {"name": "Ma Long", "phones": [["mobile", "+13055550002"]]},
    ], "related": {}}
    with open(os.path.join(d, "book.json"), "w") as f:
        json.dump(book, f)
    db = sqlite3.connect(os.path.join(d, "chat.db"))
    db.execute("CREATE TABLE chat (display_name TEXT, guid TEXT)")
    db.execute("INSERT INTO chat VALUES ('Da Family Chat', 'iMessage;+;chat111'), ('', 'iMessage;-;+1305')")
    db.commit(); db.close()
    os.environ["OLLIE_CONTACTS_JSON"] = os.path.join(d, "book.json")
    global CHAT_DB
    CHAT_DB = os.path.join(d, "chat.db")
    os.environ["OLLIE_MESSAGES_DB"] = CHAT_DB
    cases = [("Dad", "+13055550111"), ("my dad", "+13055550111"), ("daddy", "+13055550111"),
             ("Mom", "+13053334444"), ("my mom", "+13053334444"), ("Jamie", "+13055550133"),
             ("Jamal", "+13055550122"), ("Jamayo", "+13055550122"), ("Family Chat", "iMessage;+;chat111"),
             ("the Family Chat", "iMessage;+;chat111"), ("305-555-0144", "+13055550144"),
             ("David", "+13051112222"), ("Jordan", "+13055550000"),
             ("grandma", None), ("Zed", None), ("Lo", None)]
    bad = 0
    for to, want in cases:
        try:
            got = resolve(to)[1]
        except LookupError as e:
            got = None
            msg = str(e)
        ok = got == want
        bad += not ok
        print(("ok  " if ok else "FAIL") + f" {to!r} → {got}" + ("" if ok else f" (want {want})")
              + ("" if got or ok else f": {msg[:120]}"))
    print(f"{len(cases) - bad}/{len(cases)} passed")
    return 1 if bad else 0


def main():
    if "--test" in sys.argv:
        return self_test()
    ap = argparse.ArgumentParser()
    ap.add_argument("--to", required=True, help="contact name, group chat name, phone number or email")
    ap.add_argument("--text", action="append", default=[], help="a text to send (repeat for several)")
    ap.add_argument("--stdin", action="store_true", help="also send each non-empty stdin line as its own text")
    ap.add_argument("--repeat", type=int, default=1, help="send the texts this many times")
    ap.add_argument("--file", default="", help="a picture or file to send after the texts")
    ap.add_argument("--dry-run", action="store_true", help="only print who it would go to")
    a = ap.parse_args()

    texts = [t for t in a.text if t.strip()]
    if a.stdin:
        texts += [l.rstrip("\n") for l in sys.stdin if l.strip()]
    texts = texts * max(1, a.repeat)
    if a.file:
        a.file = os.path.abspath(os.path.expanduser(a.file))
        if not os.path.exists(a.file):
            print(f"error: no file at {a.file}. Nothing was sent.")
            return 1
    if not texts and not a.file and not a.dry_run:
        print("error: nothing to send (give --text, --stdin or --file).")
        return 1

    try:
        kind, target, shown = resolve(a.to)
    except LookupError as e:
        print(e)
        return 1

    where = f"{shown} ({target})" if shown != target else target
    if kind == "chat":
        where = f"group chat \"{shown}\""
    if a.dry_run:
        print(f"would send to {where}")
        return 0

    try:
        how = osa(SEND, kind, target, a.file, *texts, lang="AppleScript", timeout=max(30, 2 * len(texts) + 10))
    except Exception as e:
        print(f"error: Messages couldn't send to {where}: {e}")
        return 1
    n = len(texts) + (1 if a.file else 0)
    print(f"{how} to {where}: {n} message{'s' if n != 1 else ''}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
