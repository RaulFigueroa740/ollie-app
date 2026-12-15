#!/usr/bin/env python3
"""Read a Claude Code chat (from the Claude desktop app's Code tab or the CLI) for Ollie.

  claude_chat.py              the most recently active chat
  claude_chat.py WORDS...     the chat whose title (or a prompt) best matches WORDS
  claude_chat.py --list       the 8 most recent chats

Prints the chat's title, its project folder (cwd), its last messages, and the shell
commands from Claude's latest reply, numbered, in order. Ollie's own sessions are skipped.
"""
import glob
import json
import os
import re
import sys
import time

ROOT = os.path.expanduser("~/.claude/projects")
SKIP_DIRS = ("-Library-Application-Support-Ollie",)   # Ollie's brain and learner
SHELL_LANGS = {"", "bash", "sh", "shell", "zsh", "console", "terminal", "command", "cmd"}


def sessions():
    files = [f for f in glob.glob(os.path.join(ROOT, "*", "*.jsonl"))
             if not os.path.basename(os.path.dirname(f)).endswith(SKIP_DIRS)]
    return sorted(files, key=os.path.getmtime, reverse=True)


def entries(path):
    """Conversation entries only: skips the huge api-request dumps."""
    out, title, cwd = [], None, None
    with open(path, "rb") as fh:
        for raw in fh:
            head = raw[:300]
            if head.startswith(b'{"type":"api-request'):
                continue
            if b'"custom-title"' in head:
                try:
                    title = json.loads(raw).get("customTitle") or title
                except ValueError:
                    pass
                continue
            if b'"role":"user"' not in raw[:4000] and b'"role":"assistant"' not in raw[:4000]:
                continue
            try:
                e = json.loads(raw)
            except ValueError:
                continue
            if e.get("type") in ("user", "assistant") and isinstance(e.get("message"), dict):
                cwd = e.get("cwd") or cwd
                out.append(e)
    return out, title, cwd


def prompt_text(e):
    if e.get("type") != "user" or e.get("isMeta"):
        return None
    c = e["message"].get("content")
    if isinstance(c, str):
        return c
    if not isinstance(c, list) or any(b.get("type") == "tool_result" for b in c):
        return None
    t = "\n".join(b.get("text", "") for b in c if b.get("type") == "text")
    return t or None


def assistant_text(e):
    if e.get("type") != "assistant":
        return ""
    c = e["message"].get("content")
    if isinstance(c, str):
        return c
    return "\n".join(b.get("text", "") for b in (c or []) if b.get("type") == "text")


def turns(es):
    """[(prompt, reply)] for each real prompt, reply = Claude's text for that turn."""
    out = []
    for e in es:
        p = prompt_text(e)
        if p is not None:
            if (p.startswith("<") and ">" in p[:40]) or p.startswith("[Request interrupted"):
                continue
            out.append([p, []])
        elif out:
            t = assistant_text(e).strip()
            if t:
                out[-1][1].append(t)
    return [(p, "\n\n".join(r)) for p, r in out]


FENCE = re.compile(r"```([\w+-]*)[^\n]*\n(.*?)```", re.S)


def commands(text):
    cmds = []
    for lang, body in FENCE.findall(text):
        if lang.lower() not in SHELL_LANGS:
            continue
        body = body.strip("\n")
        lines = body.splitlines()
        if not lines:
            continue
        # A "$ cmd" transcript: keep only the command lines, drop shown output.
        if any(l.lstrip().startswith("$ ") for l in lines):
            lines = [l.lstrip()[2:] for l in lines if l.lstrip().startswith("$ ")]
            cmds.extend(l for l in lines if l.strip())
            continue
        if lang == "" and not looks_like_shell(lines[0]):
            continue
        cmds.append("\n".join(lines))   # keep multi-line commands (heredocs, \ continuations) whole
    return cmds


def looks_like_shell(line):
    w = line.strip().split(" ")[0]
    return bool(w) and (w in {"cd", "npm", "npx", "pnpm", "yarn", "bun", "pip", "pip3", "python", "python3",
                              "brew", "git", "curl", "mkdir", "cp", "mv", "export", "source", "make", "cargo",
                              "go", "docker", "uv", "chmod", "open", "echo", "touch", "ln", "sudo", "swift",
                              "xcodebuild", "claude", "node", "deno", "rustup", "gh", "vercel", "./build.sh"}
                        or w.startswith("./"))


def pick(words):
    files = sessions()
    if not words:
        return files[0] if files else None
    want = [w.lower() for w in words]
    best, best_score = None, 0
    for f in files[:60]:
        es, title, _ = entries(f)
        hay = ((title or "") + " " + " ".join(p for p, _ in turns(es)[:3])).lower()
        score = sum(w in hay for w in want) + (2 * sum(w in (title or "").lower() for w in want))
        if score > best_score:
            best, best_score = f, score
    return best


def ago(path):
    s = int(time.time() - os.path.getmtime(path))
    return f"{s // 60} min ago" if s < 3600 else f"{s // 3600} h ago" if s < 86400 else f"{s // 86400} d ago"


def clip(s, n):
    s = s.strip()
    return s if len(s) <= n else s[:n] + " …[cut]"


def main():
    args = sys.argv[1:]
    if args[:1] == ["--list"]:
        for f in sessions()[:8]:
            _, title, cwd = entries(f)
            print(f"- {title or '(untitled)'}  ·  {cwd or '?'}  ·  {ago(f)}")
        return
    f = pick(args)
    if not f:
        print("error: no Claude chat found")
        return
    es, title, cwd = entries(f)
    ts = turns(es)
    print(f"CHAT: {title or '(untitled)'}  ({ago(f)})")
    print(f"PROJECT FOLDER (cwd): {cwd or '?'}")
    print()
    for p, r in ts[-3:-1]:
        print("USER:", clip(p, 600))
        print("CLAUDE:", clip(r, 1500))
        print()
    if ts:
        p, r = ts[-1]
        print("USER:", clip(p, 1500))
        print("CLAUDE (latest reply):", clip(r, 8000))
        print()
    # Commands from the latest reply that has any.
    cmds = []
    for _, r in reversed(ts):
        cmds = commands(r)
        if cmds:
            break
    if cmds:
        print("COMMANDS (in order):")
        for i, c in enumerate(cmds, 1):
            print(f"[{i}] {c}")
    else:
        print("COMMANDS: none in code blocks; read the reply above for steps.")


if __name__ == "__main__":
    main()
