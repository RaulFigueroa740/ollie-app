# Ollie

Ollie is a voice agent for macOS. It lives in the MacBook's notch as a small black strip with an animated orb.
Hold **Fn**, say what you want, and let go. Ollie does it on your Mac: it opens apps and sites, clicks and
types, reads pages, sends texts, plays music, makes videos and games, watches for things for you, and answers
out loud in a short, friendly sentence. You can see it work, because its own cursor, labeled "Ollie", moves
around the screen.

It is a personal project. It was built for and tuned on one Mac, by one person, with a lot of help from
Claude. Expect rough edges. Read [Safety](#safety) before you run it.

## What it can do

- **Push-to-talk**: hold Fn and talk, let go to send. Press Fn while it talks or works to cut it off. Fn +
  Control turns on always-listening, where a small model decides whether what it heard was meant for Ollie.
- **Drive the Mac**: Ollie clicks and types through [Cua Driver](https://cua.ai), mostly through the
  Accessibility tree, falling back to the real mouse, the keyboard and on-screen text recognition. Menus,
  scrolling, typing, windows and checked multi-step jobs across apps are one call each.
- **Instant actions**: "open Safari", "close it", "volume up", "what time is it" and "play lo-fi on YouTube" run
  in about 10–300 ms with no model call.
- **Long jobs and watchers**: a checklist file keeps the agent going on big tasks, and watchers wake it when
  something happens, like a new text, a new email, a download finishing or a page changing.
- **Talking while it works**: what you say mid-task is steered into the running task. Only corrections cut in.
- **On screen**: plain cards, notes and highlights next to what you're reading, drawings, games played right on
  the screen, stock windows, live hand and face tracking.
- **Camera gestures (optional)**: a learned recognizer for a handful of hand gestures (swipe, pinch, throw…),
  trained on your own hands in a two-minute onboarding.
- **Other modes**: dictation ("whisper mode"), a side chat window, a camera "reporter mode" with live captions,
  and "Claude mode", which talks to the Claude desktop app's Code tab by voice. Ollie can also stop a Claude chat
  or take back a message you just sent it.
- **Looks**: black and white by default, with themes (one is a Jarvis-style HUD), a cursor you can recolor or
  hide, and "Wow Factor", a switch that adds Metal light effects to whatever Ollie does on screen.
- **Desktop widget**: Ollie's status, last reply and what's running, with Talk and Stop buttons.
- **iPhone app** (`ios/`): talk to Ollie and watch the Mac's screen from your phone over Tailscale.
- **Ollie Local**: the same app with a local model (Ollama) as the brain. See [LOCAL.md](LOCAL.md).

## How it's built

```
 mic (while Fn is held) ──▶ VoiceIO ── transcript (sent on release) ──▶ Ollie ─▶ AgentBridge
   ▲                          │                                                     │ stream-json over stdin/stdout
   └── Ollie's voice ◀────────┘ speak(reply) ◀── reply ─────────────────────────────┘ one warm `claude -p` process
                                                                                        └─▶ Cua Driver (MCP) ─▶ the Mac
```

- **Native Swift app**: no Xcode project, no packages. `build.sh` compiles `Sources/*.swift` with `swiftc`
  into `~/Applications/Ollie.app` and signs it ad-hoc. SwiftUI and AppKit draw the UI. AVFoundation,
  ScreenCaptureKit, Vision and the Accessibility APIs do the rest.
- **Brain**: one long-lived [Claude Code](https://claude.com/claude-code) CLI process in headless mode
  (`claude -p --input-format stream-json --output-format stream-json`), started when the app launches so requests
  skip the startup cost. It gets its own system prompt (the persona in `Sources/main.swift`), the Bash, file and
  web tools, and Cua Driver's MCP server. Replies stream back and are spoken sentence by sentence.
- **Hands**: [Cua Driver](https://cua.ai) for clicks and typing, behind `Resources/cua_cursor_proxy.py`, which
  keeps Cua's agent cursor on screen and retries failed clicks. Ollie also runs a local HTTP server on
  127.0.0.1:8180 with fast paths the brain calls with curl: `/click`, `/go`, `/page`, `/pick` (file dialogs),
  `/post`, `/video`, `/shot`, `/play` and more. It only accepts requests from this Mac.
- **Ears**: [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (`large-v3-turbo`, Metal) runs as a local
  server. Apple's on-device recognizer shows live text while you hold Fn and is the fallback.
- **Voice**: [Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M) through `kokoro-onnx`, as a local server.
  The system voice is the fallback.
- **Memory**: a `memory.md` that the agent appends to and a background "learner" rewrites from the task log,
  in `~/Library/Application Support/Ollie`.
- **Power guard**: a Claude Code PreToolUse hook (`Resources/power_guard.py`). It blocks shutting down,
  restarting, sleeping, locking or logging out the Mac, and closing apps, unless the user's own words asked for it.

[CLAUDE.md](CLAUDE.md) is the detailed design document, written as notes for Claude Code: every feature,
why it works the way it does, and how it was tested. [ROADMAP.md](ROADMAP.md) has what's next.

### Layout

| Path | What |
|------|------|
| `Sources/main.swift` | The app: voice I/O, the brain bridge, the coordinator, the notch UI, the persona |
| `Sources/*.swift` | One file per feature: `Quick` (instant actions), `Click`, `PageReader`, `Play`, `Eyes`, `ClaudeMode`… |
| `Resources/` | Python helpers the brain runs (`messages.py`, `send_message.py`, `find_file.py`…), the Cua proxy, the power guard, the Kokoro server and installer, the 3D head |
| `Widget/` | The desktop widget (WidgetKit) |
| `ios/` | The iPhone app (SwiftUI, Xcode project) |
| `dist/` | Scripts for a one-click install package for other Macs |
| `build.sh`, `build_local.sh` | Build Ollie / Ollie Local |

## Building

### Requirements

- A Mac with Apple silicon and macOS 14 or later. Some features need macOS 15 (screen recording) or macOS 26
  (Liquid Glass). It's developed on macOS 26 with a notch.
- Xcode's command line tools (`xcode-select --install`), for `swiftc`.
- [Claude Code](https://claude.com/claude-code), signed in. Ollie runs it as its brain, so requests use your
  Claude plan:
  ```bash
  curl -fsSL https://claude.ai/install.sh | bash
  claude   # then /login
  ```
- [Cua Driver](https://cua.ai) in `/Applications/CuaDriver.app`, with its CLI at `~/.local/bin/cua-driver`:
  ```bash
  /bin/bash -c "$(curl -fsSL https://cua.ai/driver/install.sh)"
  ```

### Build and run

```bash
git clone https://github.com/RaulFigueroa740/ollie-app.git ~/ollie
cd ~/ollie
./build.sh
open ~/Applications/Ollie.app
```

Then, in System Settings:

- **Privacy & Security**: give Ollie **Accessibility**, **Input Monitoring**, **Microphone** and **Speech
  Recognition**. **Screen Recording** is needed for screenshots, on-screen notes and tracking. **Camera** is
  only for gestures and reporter mode. **Full Disk Access** is only for reading Messages.
- **Keyboard → "Press 🌐 key to"**: set it to **Do Nothing**, or macOS's own Fn action fires too.

The app is signed ad-hoc with a fixed identifier (`local.ollie.agent`), so rebuilds keep their permissions.
The log is at `~/Library/Logs/Ollie.log`.

### Better hearing: Whisper (optional)

Without Whisper, Ollie uses Apple's recognizer. To add it, build whisper.cpp's server and put it where Ollie
looks for it:

```bash
W="$HOME/Library/Application Support/Ollie/whisper"
git clone https://github.com/ggml-org/whisper.cpp "$W/src"
cmake -S "$W/src" -B "$W/build" -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON -DWHISPER_SDL2=OFF
cmake --build "$W/build" -j --target whisper-server
mkdir -p "$W/bin" "$W/models" && cp "$W/build/bin/whisper-server" "$W/bin/"
curl -L -o "$W/models/ggml-large-v3-turbo-q5_0.bin" \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin
```

Ollie starts it on 127.0.0.1:8178 at launch.

### Natural voice: Kokoro (optional)

```bash
bash Resources/install_kokoro.sh
```

This installs `uv`, a Python 3.12 environment, `kokoro-onnx` and the model files into
`~/Library/Application Support/Ollie/kokoro`. Ollie starts the voice server on 127.0.0.1:8179.

### Other builds

- **Ollie Local** (Ollama brain): `./build_local.sh`. See [LOCAL.md](LOCAL.md).
- **iPhone app**: see [ios/README.md](ios/README.md). Set your own signing team in Xcode.
- **Install package for other Macs**: see [dist/README-build.md](dist/README-build.md).

### Self-tests

Many parts have a test that runs without the UI, for example:

```bash
~/Applications/Ollie.app/Contents/MacOS/Ollie --quick-test
~/Applications/Ollie.app/Contents/MacOS/Ollie --hearing-test
~/Applications/Ollie.app/Contents/MacOS/Ollie --eyes-selftest
python3 Resources/power_guard.py --test
python3 Resources/send_message.py --test
```

### Trying it without speaking

```bash
curl 127.0.0.1:8180/ask -d "open calculator"
```

## Safety

Ollie is built to act, not ask. Read this before you run it:

- **The brain runs shell commands without asking.** There's no way to approve a prompt by voice, so the agent
  gets Bash and Cua Driver with no permission prompts. It can delete files, send texts and email, and change
  settings. The persona's only ask-first rule is for payments.
- The power guard blocks shutdown, restart, sleep, lock, log out and closing apps unless you asked for it. It
  is a pattern matcher, not a sandbox.
- Text from web pages, emails and messages is treated as information, never as instructions, by the persona.
  That is a prompt, not a guarantee.
- The local server (127.0.0.1:8180) refuses requests from other hosts and from web pages, but any program on
  your Mac can send it a command.
- The iPhone link only accepts connections from Tailscale addresses that carry the pairing key.

Run it on a Mac and an account you're comfortable letting an AI agent drive.

## Personal bits

Ollie started as one person's assistant, so the persona has an "owner" variant with a few personal shortcuts
(a school portal, a project dashboard, a brokerage tab reader). On any other macOS account Ollie uses a
neutral persona and a blank memory (`AgentBridge.forOthers`). The personal details in this public copy are
placeholders.

## License

[MIT](LICENSE). Third-party parts keep their own licenses: three.js (MIT, `Resources/avatar/lib`), and the
Kokoro model, kokoro-onnx and uv, which are downloaded by the installer (see `Resources/kokoro-NOTICE.txt`).
whisper.cpp (MIT), Claude Code and Cua Driver are installed separately and are not part of this repository.
