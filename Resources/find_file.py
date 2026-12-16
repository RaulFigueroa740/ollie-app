#!/usr/bin/python3
"""Find a file from spoken words, fast, newest first.

  find_file.py math homework                 # files whose name has both words (close spellings count)
  find_file.py resume --kind pdf             # kinds: image video audio pdf doc sheet slides zip folder app code text
  find_file.py --in downloads --recent 5     # the newest files there, whatever they're called
  find_file.py vacation --kind image --in desktop --limit 20
  find_file.py lease --content               # also look inside documents (Spotlight)

Each line: path <tab> when it was changed <tab> size. Nothing found prints "none" and the nearest names.
Spotlight (mdfind) does the search; if it comes back empty, Desktop, Downloads and Documents are walked directly.
Voice requests come through speech-to-text, so filler words are dropped and a near-miss spelling still matches.
"""
import argparse
import difflib
import os
import re
import subprocess
import sys
import time

HOME = os.path.expanduser("~")
PLACES = {
    "downloads": "~/Downloads", "download": "~/Downloads", "desktop": "~/Desktop", "documents": "~/Documents",
    "docs": "~/Documents", "pictures": "~/Pictures", "photos": "~/Pictures", "movies": "~/Movies",
    "videos": "~/Movies", "music": "~/Music", "home": "~", "icloud": "~/Library/Mobile Documents/com~apple~CloudDocs",
    "applications": "/Applications", "apps": "/Applications", "ollie": "~/Documents/Ollie",
}
KINDS = {
    "image": "png jpg jpeg heic gif webp tiff tif bmp svg avif".split(),
    "video": "mp4 mov m4v mkv avi webm".split(),
    "audio": "mp3 m4a wav aiff aif flac aac ogg".split(),
    "pdf": ["pdf"],
    "doc": "doc docx pages rtf txt md odt pdf".split(),
    "sheet": "xls xlsx numbers csv tsv".split(),
    "slides": "ppt pptx key".split(),
    "zip": "zip tar gz tgz rar 7z dmg pkg".split(),
    "code": "py js ts swift html css json sh c cpp h java rb go rs".split(),
    "text": "txt md rtf".split(),
    "app": ["app"],
}
KIND_WORDS = {
    "picture": "image", "pictures": "image", "photo": "image", "photos": "image", "image": "image", "images": "image",
    "screenshot": "image", "screenshots": "image", "pic": "image", "png": "image", "jpeg": "image",
    "video": "video", "videos": "video", "movie": "video", "clip": "video", "recording": "video",
    "song": "audio", "audio": "audio", "pdf": "pdf", "pdfs": "pdf", "document": "doc", "doc": "doc", "essay": "doc",
    "spreadsheet": "sheet", "excel": "sheet", "presentation": "slides", "slideshow": "slides", "powerpoint": "slides",
    "zip": "zip", "folder": "folder", "app": "app",
}
FILLER = set("a an the my your our this that these those file files of for from in on to and or it me i please "
             "called named titled one some find open show get where is are was latest newest recent last new".split())
SKIP_DIRS = ("/Library/", "/node_modules/", "/.git/", "/.Trash/", "/venv/", "/site-packages/", "/DerivedData/", "/Caches/")


def norm(s):
    return re.sub(r"[^a-z0-9]+", " ", s.lower()).strip()


def human(n):
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f} {unit}" if unit in ("B", "KB") else f"{n:.1f} {unit}"
        n /= 1024


def when(ts):
    d = time.time() - ts
    if d < 90:
        return "just now"
    if d < 3600:
        return f"{int(d / 60)} min ago"
    if d < 86400:
        return f"{int(d / 3600)} h ago"
    if d < 86400 * 14:
        return f"{int(d / 86400)} d ago"
    return time.strftime("%b %d %Y", time.localtime(ts))


def mdfind(query, where):
    cmd = ["/usr/bin/mdfind"]
    for w in where:
        cmd += ["-onlyin", w]
    try:
        out = subprocess.run(cmd + [query], capture_output=True, text=True, timeout=8).stdout
    except (subprocess.SubprocessError, OSError):
        return []
    return [p for p in out.splitlines() if p]


def walk(where, depth=4, cap=40000):
    seen = 0
    for root in where:
        base = root.rstrip("/").count("/")
        for d, dirs, files in os.walk(root):
            dirs[:] = [x for x in dirs if not x.startswith(".") and x not in ("node_modules", "venv", "Library")]
            if d.count("/") - base >= depth:
                dirs[:] = []
            for name in files + [x for x in dirs if x.endswith(".app")]:
                if name.startswith("."):
                    continue
                seen += 1
                if seen > cap:
                    return
                yield os.path.join(d, name)
            for name in dirs:
                yield os.path.join(d, name)


def kind_ok(path, kind):
    if not kind:
        return True
    if kind == "folder":
        return os.path.isdir(path) and not path.endswith(".app")
    ext = os.path.splitext(path)[1].lower().lstrip(".")
    return ext in KINDS.get(kind, [kind])


def score(path, words):
    """0 = no match. Every word must be in the name (or nearly: a speech-to-text slip)."""
    if not words:
        return 1.0
    name = norm(os.path.splitext(os.path.basename(path))[0])
    tokens = name.split()
    joined = name.replace(" ", "")
    total = 0.0
    for w in words:
        if w in tokens:
            total += 1.0
        elif w in joined:
            total += 0.85
        else:
            close = max((difflib.SequenceMatcher(None, w, t).ratio() for t in tokens), default=0)
            if close < 0.78:
                return 0.0
            total += close * 0.8
    return total / len(words)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("words", nargs="*")
    ap.add_argument("--kind", default="")
    ap.add_argument("--in", dest="where", action="append", default=[])
    ap.add_argument("--recent", type=int, default=0, help="just the N newest files in the place")
    ap.add_argument("--limit", type=int, default=8)
    ap.add_argument("--content", action="store_true", help="also match words inside documents")
    a = ap.parse_args()

    kind = KIND_WORDS.get(a.kind.lower(), a.kind.lower())
    words = []
    for w in norm(" ".join(a.words)).split():
        if w in PLACES and not a.where and w not in ("home", "ollie", "music", "photos", "videos"):
            a.where.append(w)
        elif w in KIND_WORDS and not kind:
            kind = KIND_WORDS[w]
        elif w not in FILLER:
            words.append(w)

    where = []
    for w in a.where:
        p = os.path.expanduser(PLACES.get(w.lower(), w))
        if os.path.isdir(p):
            where.append(p)
        else:
            print(f"error: no folder {p}")
            return 2
    default_places = [os.path.expanduser(p) for p in ("~/Desktop", "~/Downloads", "~/Documents")]

    paths = set()
    if a.recent and not words:
        for root in where or [os.path.expanduser("~/Downloads")]:
            try:
                paths.update(os.path.join(root, n) for n in os.listdir(root) if not n.startswith("."))
            except OSError:
                pass
    else:
        if words:
            name_q = " && ".join(f'kMDItemFSName == "*{w}*"cd' for w in words)
            paths.update(mdfind(name_q, where or [HOME]))
            if a.content:
                paths.update(mdfind(" ".join(words), where or [HOME]))
        elif kind:
            exts = KINDS.get(kind, [kind])
            q = "kMDItemContentType == public.folder" if kind == "folder" else \
                " || ".join(f'kMDItemFSName == "*.{e}"c' for e in exts)
            paths.update(mdfind(q, where or default_places))
        # Spotlight lags behind files made a minute ago and can't match a near-miss spelling, so the usual
        # folders are also looked through directly (a few thousand names: ~50 ms).
        paths.update(walk(where or default_places))

    rows = []
    for p in paths:
        if any(s in p for s in SKIP_DIRS) and not any(p.startswith(w) for w in where):
            continue
        if not kind_ok(p, kind):
            continue
        s = score(p, words)
        if s <= 0 and not (a.content and words):
            continue
        try:
            st = os.stat(p)
        except OSError:
            continue
        rows.append((s, st.st_mtime, st.st_size, p))

    if not rows:
        print("none")
        if words:
            names = {os.path.basename(p): p for p in walk(where or default_places, depth=3, cap=15000)}
            near = difflib.get_close_matches(" ".join(words), [norm(os.path.splitext(n)[0]) for n in names], n=5, cutoff=0.5)
            shown = [p for n, p in names.items() if norm(os.path.splitext(n)[0]) in near][:5]
            if shown:
                print("closest names:")
                for p in shown:
                    print("  " + p)
        return 1

    # Best name match first; among equals, the most recently changed.
    limit = a.recent or a.limit
    if a.recent and not words:
        rows.sort(key=lambda r: -r[1])
    else:
        rows.sort(key=lambda r: (-round(r[0], 1), -r[1]))
    for s, mtime, size, p in rows[:limit]:
        tail = "folder" if os.path.isdir(p) and not p.endswith(".app") else human(size)
        print(f"{p}\t{when(mtime)}\t{tail}")
    if len(rows) > limit:
        print(f"(+{len(rows) - limit} more; add --limit {min(len(rows), 40)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
