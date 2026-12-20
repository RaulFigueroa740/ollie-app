#!/usr/bin/python3
"""Which cursor color Cua Driver gives each "Ollie" + invisible-characters name (for cua_cursor_proxy.py's COLORS).

Cua has no color setting: it colors a session's cursor from its name, from a fixed palette. This tries names on
screen: starts each as a session, moves its cursor (the overlay only, never the real pointer) to one spot, captures
that spot and reads the arrow's color. Prints a COLORS table to paste into the proxy.

Run it over its own short MCP connection, never `cua-driver call`: the CLI keeps one connection to Cua open for as
long as Cua runs, and Cua then refuses every name the CLI touched to any other connection (the proxy got "session is
not available to this transport" for all of them, Dec 20). A name this script used comes free when it exits.

Needs Screen Recording for the terminal. Usage: cursor_color_probe.py [--per 5] [--x 600 --y 300]
"""
import argparse
import colorsys
import itertools
import json
import os
import struct
import subprocess
import tempfile
import time

CUA = os.path.expanduser("~/.local/bin/cua-driver")
# Palette seen on Cua 0.73.7 (Dec 20); a color not listed is printed as its hex.
PALETTE = {"jarvis": 0x4BCCE0, "blue": 0x4F7EEC, "pink": 0xF784AA, "purple": 0xB284FF, "teal": 0x60DAAE,
           "lime": 0xB8DC35, "orange": 0xF4B242, "red": 0xE85261, "magenta": 0xDD71EC}
# The only characters Cua's cursor label draws as nothing (Dec 20): U+200C/200D, U+2060, variation selectors, tags
# and the invisible math operators all showed up as boxes ("Ollie▯▯▯") in the label.
CHARS = ["\u200b", "\ufeff", "\u034f"]


class Cua:
    def __init__(self):
        self.p = subprocess.Popen([CUA, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.n = 0
        self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "probe", "version": "1"}})
        self.p.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
        self.p.stdin.flush()

    def rpc(self, method, params):
        self.n += 1
        self.p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params}) + "\n").encode())
        self.p.stdin.flush()
        while True:
            m = json.loads(self.p.stdout.readline())
            if m.get("id") == self.n:
                return m

    def call(self, tool, args):
        r = self.rpc("tools/call", {"name": tool, "arguments": args})
        return not (r.get("result") or {}).get("isError") and "error" not in r

    def close(self):
        self.p.stdin.close()
        self.p.wait()


def arrow_color(path):
    """The middle hue of the bright, saturated pixels in a BMP capture (the arrow's fill and halo)."""
    d = open(path, "rb").read()
    off = struct.unpack_from("<I", d, 10)[0]
    w, h = struct.unpack_from("<ii", d, 18)
    bp = struct.unpack_from("<H", d, 28)[0] // 8
    row = (w * bp + 3) & ~3
    px = []
    for y in range(abs(h)):
        for x in range(w):
            i = off + y * row + x * bp
            r, g, b = d[i + 2] / 255, d[i + 1] / 255, d[i] / 255
            hue, s, v = colorsys.rgb_to_hsv(r, g, b)
            if s > 0.45 and v > 0.45:
                px.append((hue, d[i + 2], d[i + 1], d[i]))
    if len(px) < 100:
        return None
    px.sort()
    _, r, g, b = px[len(px) // 2]
    return (r << 16) | (g << 8) | b


def nearest(rgb):
    def dist(a, b):
        return sum(abs(((a >> s) & 255) - ((b >> s) & 255)) for s in (16, 8, 0))
    name, hexv = min(PALETTE.items(), key=lambda kv: dist(kv[1], rgb))
    return name if dist(hexv, rgb) < 30 else "#%06X" % rgb


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--per", type=int, default=5, help="names wanted per color")
    ap.add_argument("--len", type=int, default=5, help="at most this many invisible characters per name")
    ap.add_argument("--x", type=int, default=600)
    ap.add_argument("--y", type=int, default=300)
    a = ap.parse_args()
    found = {k: [] for k in PALETTE}
    cua = Cua()
    shot = os.path.join(tempfile.mkdtemp(), "c.bmp")
    try:
        for combo in (c for n in range(2, a.len + 1) for c in itertools.product(CHARS, repeat=n)):
            if all(len(v) >= a.per for v in found.values()):
                break
            name = "Ollie" + "".join(combo)
            if not cua.call("start_session", {"session": name}):
                continue  # held by another connection (the CLI's, or a running Ollie)
            cua.call("move_cursor", {"session": name, "x": a.x, "y": a.y})
            time.sleep(0.9)
            subprocess.run(["screencapture", "-x", "-t", "bmp", "-R", f"{a.x - 4},{a.y - 4},30,30", shot])
            cua.call("end_session", {"session": name})
            rgb = arrow_color(shot)
            if rgb is None:
                continue
            c = nearest(rgb)
            print(repr(name), c, flush=True)
            if c in found and len(found[c]) < a.per:
                found[c].append("".join(combo))
    finally:
        cua.close()
    print("\nCOLORS = {")
    for c, v in found.items():
        print(f'    "{c}": [' + ", ".join('"' + "".join("\\u%04x" % ord(ch) for ch in s) + '"' for s in v) + f"],  # #{PALETTE[c]:06X}")
    print("}")


if __name__ == "__main__":
    main()
