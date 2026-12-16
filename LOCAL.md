# Ollie Local: Ollie on a local model (Ollama)

Ollie Local is a second app built from the same code as Ollie. Its brain is a model running on your Mac
through [Ollama](https://ollama.com), not Claude. It installs next to Ollie and doesn't change it:

|                   | Ollie                                   | Ollie Local                                  |
|-------------------|-----------------------------------------|----------------------------------------------|
| App               | `~/Applications/Ollie.app`              | `~/Applications/Ollie Local.app` (green icon) |
| Build             | `./build.sh`                            | `./build_local.sh`                           |
| Bundle id         | `local.ollie.agent`                     | `local.ollie.local`                          |
| Brain             | Claude Code (`claude -p`)               | Ollama at 127.0.0.1:11434                    |
| Data (memory etc.)| `~/Library/Application Support/Ollie`   | `~/Library/Application Support/Ollie Local`  |
| Screen server     | 127.0.0.1:8180                          | 127.0.0.1:8190                               |
| Log               | `~/Library/Logs/Ollie.log`              | `~/Library/Logs/Ollie Local.log`             |

## Setup

1. **Install Ollama**: download it from https://ollama.com/download (or `brew install ollama`), then open it
   once so it runs in the menu bar.
2. **Pull a model that can use tools**:
   ```bash
   ollama pull qwen3:8b
   ```
   `qwen3:8b` (~5 GB) is the default: dependable tool calling, and its thinking can be turned off, so replies
   come fast. Other good picks:
   - `qwen3:4b-instruct` (2.5 GB): Macs with 8–16 GB of memory. Fast, a bit less careful.
   - `qwen3:30b-instruct` (19 GB): Macs with 32 GB+. Smarter and still quick (only 3B parameters active).
   - Any model tagged **tools** on https://ollama.com/search?c=tools works. Models tagged **vision** can also
     answer "what's in this box?" (Become Ollie) and look at windows.
   - Avoid always-thinking models (plain `qwen3:4b` is `4b-thinking-2507`) for daily use: they work, but each
     answer takes 30–60 s.
3. **Build and open Ollie Local**:
   ```bash
   ./build_local.sh && open ~/Applications/Ollie\ Local.app
   ```
4. **Give it the same permissions as Ollie** (it's a separate app to macOS, so it asks again): Accessibility,
   Input Monitoring, Microphone, Speech Recognition; Screen Recording for answers on screen, tracking and
   Become Ollie; Full Disk Access for reading Messages.

If Ollama isn't installed, isn't running, or has no tool-calling model, Ollie Local shows a card with these
steps. If Ollama is installed but asleep, Ollie Local starts it.

## Using it

- Same as Ollie: hold Fn and talk, let go to send.
- **Model menu** (menu bar → Ollie Local → Model): pick any installed tool-calling model, download the
  recommended one (opens Terminal running `ollama pull`), or open Ollama's model list. The chip in the open
  notch panel shows the model; tap it to switch to the next one.
- **Run one at a time.** Both apps listen to the same talk key. If you keep both open, pick a different Talk Key
  in one of them (menu → Talk Key).
- Whisper (speech-to-text), the Kokoro voice and the 3D head are shared with Ollie's install, so nothing big
  downloads twice.
- Its memory, task history and Eyes gestures are its own (Eyes runs its short gesture onboarding once).
- Context size: 16k tokens by default. Change it with
  `defaults write local.ollie.local ollie.localContext -int 32768` (more memory, longer conversations).

## What works, what doesn't

Works the same: voice in and out, the notch, streamed spoken replies, check-ins ("how's it going?") and
follow-ups, cards and drawings, answers on screen, stocks, eyes, Become Ollie (vision models only), side chat,
reminders and "let me know when", the to-do list, messages, memory and learning (the Learner runs on the
local model too), Claude mode (it drives the Claude app by voice, with no model in between).

Different:
- **Controlling the Mac** goes through `bash` plus six small tools that wrap Cua Driver (`list_windows`,
  `read_window`, `click`, `type_text`, `press_keys`, `scroll`). Cua's full tool list is far too big for a small
  model, so `run_steps`, menus and the browser tools aren't offered; the model uses shell commands, AppleScript
  and keyboard shortcuts instead. `read_window` finds the window itself (the front one, or a named app's), and
  the acting tools default to the window read last, so the model never handles window ids.
- **Act, don't promise**: small models sometimes answer "I'll pull up X!" without doing anything. For a
  "do something" ask, Ollie Local holds a reply that used no tool (it isn't spoken) and nudges the model once
  to really do it.
- **Handing work to the Claude app** ("have Claude…", "read this Claude chat and set it up") is turned off in
  the local brain, since it's a Claude feature.
- **Quality**: a local model is less reliable than Claude on long multi-step jobs. Bigger models do better.

## Testing without the UI

```bash
~/Applications/Ollie\ Local.app/Contents/MacOS/OllieLocal --local-ask "how much free disk space do I have"
```
Runs asks through the local brain (add more `--local-ask "…"` for a conversation) and prints each step, each
tool's result and per-round timings. Test runs aren't saved to the task history (so the Learner never learns
their answers). `--persona-local` prints the system prompt the model gets. With the app open,
`curl 127.0.0.1:8190/ask -d "open calculator"` works like Ollie's 8180 one.
