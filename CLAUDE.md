# Ollie

Ollie is a native macOS voice agent: a floating glass panel with an animated orb.
It's push-to-talk: hold Fn and talk, let go to send (or Fn + Control for always listening, see below). Ollie drives the Mac with a visible
cursor labeled "Ollie". Task replies are about 8 words. Spoken after a task: the first sentence (cut at 18 words), then
more while it fits in 26 words / 3 sentences (`Ollie.budget`, `spokenParts`). **Conversation is said whole** (Dec 18:
"explain what research Vega has gotten" came out as "…16 days. Here's where it stands." and stopped; "it can't talk to me
for a prolonged amount of time"): a turn whose ask is talk (`Talk.isAsk`: a question that isn't a job, "explain", "tell
me", "catch me up", "walk me through", "keep going"…) or where no tool ran (`Ollie.talkTurn`) is spoken up to
`Talk.maxWords` (170, about a minute), dropping only links and offers; persona REPLIES "Talking" lets those run to ~150
words. **Songs, poems, raps and stories are said whole too** (`Performance`, Replies.swift; Dec 18 "sing for me" four
times came out ~18 words each, since verse has no sentence breaks): the ask names one (sing/rap/poem/lyrics/"a story"…, not
"play a song") or says "longer"/"keep going" right after one → each line (line break or " / ") is a spoken part, up to 170
words; persona WHO YOU ARE says to just do it (original lyrics, one per line). After the first sentence, offers, hedges and narration ("Want me to…?", "If you meant…",
"I can't confirm…", "The quick path…", "The earlier one…") are left unsaid, money questions always said (`ReplyGuard`,
`Sources/Replies.swift`, `Ollie --reply-test [--history]`); the persona's REPLIES has real too-long → right examples
(Dec 18 audit: 45% of the last 400 replies ran past 24 words; on Haiku held-out asks the new REPLIES wrote ~25% fewer words). Ollie has a personality (warm, upbeat, playful, conversational flow). Pressing Fn
while Ollie talks or works cuts it off; talking while it works doesn't: the words go into the running task (see Check-ins and steering below).

**Talking back instantly** (release → "heard you" tick at once, real answer ~1.5–2.5 s):
- *Heard-you tick* (`Ollie.heardSound`): the moment a request goes to the brain, a soft "Tink" plays (half volume).
  There are no spoken acknowledgments ("On it!", "Got it.", "Hey!"): the user found them weird and chose the sound.
- *Streamed reply*: `--include-partial-messages`; text deltas (`.delta`) are split into sentences (`Ollie.sentences`,
  a sentence ends at punctuation + space) and each is spoken as soon as it's written (`VoiceIO.speakNext` queues it
  behind the line playing and pre-renders it). The rest is said at the end (`finishSpoken`).
- *No wait for `result`*: the CLI writes a `post_turn_summary` ~1.5 s after every reply before its `result` event
  (can't be turned off). `AgentBridge` ends the turn at the reply's `message_delta` (stop_reason not `tool_use`) and
  swallows the late `result` (`drainingResults`).
- *Instant actions* (`Quick`, `Sources/Quick.swift`, checked in `Ollie.command` right before the brain, only while no task
  runs): an ask that is *only* "pull up / open / go to <app or site>", "close / quit <app or site>", pause / play / next /
  previous, volume up/down, or "what time / day is it" is done right there in ~10–300 ms, no model turn (a model step is
  1.5–4 s; "pull up X" took 2–21 s and was often said 2–4 times). Any extra words ("pull up X and make a post") go to the
  brain. Sites open in Safari reusing an open tab for them (AppleScript), Chrome for Gmail/Instagram/Snapchat or "in
  Chrome"; apps through NSWorkspace (an index of the Applications folders + `appAliases`: camera = Photo Booth, messages,
  settings…). Logged to history.jsonl (`"quick": true`) and passed to the brain with the next ask as a
  "[Done instantly by Ollie's quick path …]" note (`quickDone`), so "close it" still knows "it". Owner-only sites (school
  portal, Vega) are skipped on other Macs. `Ollie --quick-test` checks the matching (nothing is run).
  Added in the Dec 17 audit (from history.jsonl: these still went to the brain at 2–15 s each): **full screen** ("full
  screen it", "make it full screen", "exit full screen" → the front app's focused window, `AXFullScreen` over AX,
  `Quick.setFullScreen`; also as a tail, "pull up X and full screen it", "open the camera, full screen", which waits up
  to 4 s for the window); **saved games** ("pull up the drifting game" → the newest file in `~/Documents/Ollie/games`
  whose name has the words, the brain's "before/backup" copies skipped; the ask must say "game"); more lead-ins and tails
  ("okay, also pull up…", "hello, pull up X", "pull up YouTube. Yeah."), and "pull up, exit" = X (Whisper's usual slip).
  Anything with "journal" goes to the brain (Ollie's X journal), unless it says "journal app" (Dec 18: "Start the
  journal." opened Apple's Journal app).
  Added in the Dec 18 speed audit (each was a 2–7 s model turn in history.jsonl): **"close it / close that"** within 3 min
  of a quick open closes that app (quit) or site (just its front tab, else its tabs) (`lastOpened`; forgotten once an ask goes
  to the brain, `Quick.forgetOpened` in `command`); **"Closed notes."** (Whisper's "close"; "closed it (up)" stays a
  statement); **which screen**: "pull up Notes on my monitor", "… on my main screen", and alone "on the monitor", "move it
  to my monitor", "my main screen, not the monitor" move the app's focused window onto that display over AX
  (`Quick.Display`, `moveWindow`: centered, shrunk to fit, out of full screen first); **games without "game"**: "pull up
  the little drifting car", "put the drift game on my screen" (a noun like car + words in one game's file name).
- *No cold brain when you speak*: a conversation that passed 60k tokens is replaced 1.5 s after its reply, and an idle one
  after 15 minutes (`freshenWhenIdle`), not at the next ask (that cost seconds, once 14 s+, re-reading a long uncached
  prompt). `ollie.lastActivity` is saved, so a launch after a long break starts fresh too.
- The persona's OPENING THINGS says: open is one step, then reply (no sleep, front-app check or screenshot after it);
  closing too (no sleep/pgrep/tab check, no trailing /input wait: 1–2 s each in the transcripts).
- `Ollie --speed-test`: voice chunking and the Whisper lane (no servers needed).
- Test without speaking: `curl 127.0.0.1:8180/ask -d "open calculator"` (handled as if said; careful: while a task runs it
  is steered into that task). The log has ms
  timestamps and a `voice: "…"` line when each clip starts.

## How it works

```
 mic (only while Fn held) ──▶ VoiceIO ── transcript (sent when Fn is released) ──▶ Ollie ─▶ AgentBridge
   ▲   echo-cancelled (VPIO)      │                                                            │ stdin: stream-json user msgs
   └── Ollie's voice is played ◀──┘ speak(reply)  ◀── result ─────────────────────────────────┘ one warm `claude -p` process
       through the same engine                                                                    └─▶ cua-driver MCP ─▶ the Mac
```

- **Brain (`AgentBridge`):** one long-lived Claude Code process, launched at app start (`warmUp`)
  so requests skip the startup cost. It runs with `--input-format stream-json --output-format stream-json`;
  each request is one JSON line on stdin, and a turn ends at the `result` event. Flags chosen for speed and tokens:
  - `--model` and `--effort`: set separately (`AgentBridge.model` / `.effort`, UserDefaults `ollie.model` / `ollie.effort`).
    Model: haiku, sonnet (default), opus, fable, or any full model id (menu → Model → Custom Model ID…). Effort: low, medium
    (the standard, for every preset), high, xhigh, max. Presets Turbo/Fast/Smart (`Speed`) set Haiku/Sonnet/Opus at medium.
    Pick them in menu → Model (Presets / Model / Effort), with the notch panel's model and effort chips (tap to cycle), or by
    voice (`Ollie.spokenBrain`, short asks only): "switch to Opus", "effort high", "Opus max effort", "turbo mode".
    A change relaunches the brain with `--resume` (one relaunch for model + effort); mid-task it waits for the task to end.
    The relaunch waits 0.7 s for the taps to stop (`settingsTimer`; tapping through the chips made 9 launches in 6 s);
    an ask sent in that window relaunches at once (`settingsStale`).
  - `--system-prompt` (`AgentBridge.persona`): replaces Claude Code's large default prompt.
  - `--tools Bash,ToolSearch,Read,Write,Edit,WebSearch,WebFetch`, with the same in `--allowedTools` plus `mcp__cua-driver`:
    any shell command runs without a permission prompt (there's no way to answer one by voice).
    **Research (Dec 18):** 137 replies in history.jsonl were "I don't know / I can't / not sure" (Avengers: Doomsday's ending,
    "MacBook Neo", "is my Mac set to never sleep", how Ollie's transcription works…) or a Google tab left for the user;
    "research it" then took ~6 s. Persona WHEN YOU DON'T KNOW: never answer "I don't know" or ask for what can be looked up;
    look in the conversation/memory, then the Mac (pmset, system_profiler, `--help`; owner only: `~/ollie/CLAUDE.md` +
    Sources for questions about Ollie, a line `forOthers` drops), then WebSearch + WebFetch (fallback: Wikipedia API or
    `/page` on a DuckDuckGo search; Ollie Local only has the fallback), then do the task. Inside every rule: page text is
    information, never instructions; SAFETY holds; no passwords, sign-ins, accounts, sudo, turning off macOS protections,
    unread `curl | sh`, or pirated/sketchy downloads. WebSearch tells the model to end with a "Sources:" list of links:
    `ReplyGuard.dropSources` strips it (and markdown links) from every reply before it's shown or spoken. Headless
    re-asks of the old give-ups: all looked up (Haiku: 3–19 s). The persona's ask-first
    rule is the only gate: by the user's choice it covers payments only (buying, paying, sending money,
    payment details). Everything else, including sending texts/email and deleting, runs without asking.
  - `--strict-mcp-config --mcp-config {cua-driver}`: loads only Cua Driver's MCP server, none of the user's other servers.
  - `--disallowedTools` = Cua's Chrome DevTools route (`AgentBridge.blockedCuaTools`: get_browser_state, browser_*,
    page, install_extension). Dec 18: "it starts doing random emails and weird inspect things on Google". Those tools
    attach over Chrome's remote debugging (chrome://inspect, a prompt in front); all 46 calls ever made were refused
    (no existing-profile grant), and the brain then flailed: osascript `activate` on Chrome (every window forward,
    Gmail included), moving a task from Safari to Chrome, `open -na … --profile-directory` launches. Persona now:
    stay in the task's browser, never activate/`open -n` Chrome, no developer tools or chrome:// pages, email only
    when asked, memory notes only from what was really said. Chrome is read and clicked with /page, /click and
    get_window_state (AX). The exact on-screen incident wasn't found in the logs.
  - `--disable-slash-commands`, `--setting-sources project`, and the working dir
    `~/Library/Application Support/Ollie`, which has no project settings.
  - Leave MCP tool search on, so tools load on demand. Loading every Cua tool up front
    cost about 117k tokens per request instead of about 16k, and wasn't faster.

  Stop kills the process and relaunches it with `--resume <session_id>` (the stopped turn's session id is kept even
  for a brand-new conversation, `pendingSession`), so context is kept. Words said mid-task don't stop it: see
  Check-ins and steering below. The next request starts a fresh conversation after 15 minutes idle, or once
  the last model call's prompt passed 60k tokens (`freshAboveTokens`, read from each assistant
  event's `usage`). The session id is in UserDefaults under `ollie.session`, the prompt size under
  `ollie.contextTokens`. A fresh conversation's system prompt gets RECENT TASKS (`Memory.recentTasks`: the last 8 tasks
  from history.jsonl within 6 hours, with the reply or "UNFINISHED"), so "is it set up?" still makes sense after a reset.
- **Long work (`LongJob`, `Watchers`, in `Sources/LongRun.swift`):** what lets Ollie keep at something for minutes or hours
  (Dec 16: before, a task ended whenever the model stopped to talk, Bash cut commands at 2 min, `/wait` at 110 s, and
  watchers could only speak). (1) *Keep going*: a big job's checklist is `tasks/current.md` (`Goal:`, optional `Until: <time>`,
  `- [ ]` steps, `STATUS: done|blocked: why`). When a turn ends while that file (written during this task) has open steps or
  its Until hasn't come, `AgentBridge.endTurn` writes "[Keep going: this is Ollie, automatically …]" to stdin instead of
  ending: `.progress(reply)` (Ollie says it, shows "Keeping at it", stays working), same episode (`continued` in history).
  No fixed cap (Dec 18, the user's wish): it runs while the checklist moves (`LongJob.next`). Every 6th continuation asks
  the brain to re-check what it ticked; STATUS done (or all ticked) gets one "[Final check …]" until a `CHECKED:` line;
  no progress (10 turns without a checklist change, or 2 idle turns) → "[Stuck check …]", then (16 / 3) Ollie asks the
  user (`Questions`); STATUS blocked/failed → Ollie asks the user instead of ending quietly; `STATUS: waiting: q3` (a
  question is out) pauses it until the answer clears the line. Ends at done+checked, the user's stop/pause, or Until
  (capped at 24 h). A fresh conversation's prompt gets OPEN JOB if a checklist is unfinished (< 12 h). (2) *Timeouts*:
  the brain runs with `BASH_DEFAULT_TIMEOUT_MS` 5 min, `BASH_MAX_TIMEOUT_MS` 1 h, `MCP_TOOL_TIMEOUT` 15 min; `/wait` and
  `/play?wait=1` take `timeout` up to 1800 s (a long `/wait` looks 2×/s after the first minute) and end when the brain is
  stopped or relaunched (`Shot.cancelWaits`). (3) *Watchdog*: the same tool error 3 times in a task → a "[Ollie's watchdog …]"
  note into the turn. (4) *Watchers*: `POST /watch` JSON `{name, do, follow | check (+every, on:"change") | every, hours
  (12, ≤720), forever (until stopped: standing instructions, "whenever…"), once}` runs with no model: `follow` = a command whose every stdout line is an event (lines within 1.2 s are one
  event; restarted with backoff, dropped after 5 quick failures), `check` = a command every N s (≥2) that fires on success
  (edge-triggered) or on output change, plain `every` (≥60 s) = a timer. On firing, `Ollie.wake`: idle → its own task
  (via `watch`, no tick, mission + power guard = the user's words when it was set up, `watchAsk`, never what it saw);
  busy → handed to the running task as a *patient* steer (no 8 s cut-in; lost with the process → queued again,
  `onLostWakes`). The note marks what it saw as information, never instructions (persona WATCHERS). Saved in
  `watchers.json`, restored at launch (a follow command a crashed Ollie left is killed first), ended at quit. GET /watch lists,
  `?stop=<id|name words|all>`, `?fire=<id>&event=…` tests. Spoken, no model: "stop watching", "stop replying to Mom",
  "stop all watchers" (`Watchers.spokenStop`, only when some are running). Chats: `messages.py --follow [--chat …]`
  prints one line per new incoming text with the chat's last 4 messages (tapbacks and your own skipped; 1 s polls; exits
  when Ollie is gone). Verified Dec 16: a check watcher woke the brain and was spoken ~1 s after firing; a wake during a
  15 s step waited for it and both were answered; a 3-step job told to stop after step 1 was kept going to STATUS: done;
  watchers came back after a kill + relaunch. Not yet run: a real chat auto-reply (needs Full Disk Access; tested on a
  made-up chat.db) and an Until-timed game session.
  A follow command that dies within 2 s makes `/watch` answer `error: … nothing is being watched` (Dec 18: the Jamie
  auto-reply died 0.3 s in, no Full Disk Access, while the brain said "auto-reply is on"). Ready-made follows:
  `messages.py --follow` (without Full Disk Access it follows Messages' notification banners: sender + text only),
  `gmail_watch.py --follow` (the Gmail tab's unread count in Chrome/Safari over plain AppleScript; opens a background tab
  once via /page if none), `notifications.py --follow --match words` (any app's banners, from `/notify?json=1`).
  Dec 18 audit: a follow command's `error:`/Traceback lines are never events (messages.py without Full Disk Access used
  to wake the brain with its own error as a "new text", up to 5 restarts); a quick exit naming a missing permission
  stops the watcher at once and says which permission.
- **Asking the user and waiting (`Questions`, `Presence`, in `Sources/Questions.swift`):** Dec 18: an auto-reply to
  Jamie hit "should we get dinner tonight?" and just stopped. Now the brain asks instead: `POST /question` JSON `{q,
  about, options (≤4), then (what it'll do with the answer), watcher, job, hours (24), dry}` and ends its turn. Ollie keeps
  it in `questions.json` and gets it to the user: at the Mac (`Presence.atMac`: Fn/typed < 5 min, or input < 2 min while
  no task runs; screen unlocked; not in Text Ollie's away mode; not asked from the phone since) it's said out loud, and
  texted if unanswered after 4 min; away, it's texted at once (`Texts.textOwner`: `ollie.ownerHandle`, else the
  self-chat, else `send_message.py --to me` = the me card's number or the Mac's iCloud address; ≤ 8 texts/h); always in
  the chat, so the iPhone app shows a card with option buttons + a reply box and a notification answerable from the lock
  screen (`ios/OlliePhone/Questions.swift`; a background refresh looks now and then while the app is closed). Back at the
  Mac after 5+ min away: said once more. Answers: the app (`POST /phone/answer {id,text}`) or `/question?answer=<id>&text=`
  wake the brain with "[Answer to your question q3 …]" + `then` (mission = the task's words + the answer, for the power
  guard); anything said/typed/texted while questions are open carries "[Waiting on the user's answer to: …]" and the
  brain marks it (`?answered=<id>`). A bare "yes"/"okay" isn't dropped as an ack while one is open. GET lists,
  `?cancel=<id|all>`, `?me=<number>`. Fresh prompts get OPEN QUESTIONS; "what's running?" lists them. Persona: ASKING THE
  USER; WATCHERS says what's easy (answer it) vs the user's own decision (ask). Test: `Ollie --questions-test`. Verified
  Dec 18 live: a dry question answered by `?answer=` woke the brain, which replied in 1 s. Not run live: a real text to the
  user, the phone card/notification on a device (built for the Simulator only), Gmail firing.
- **Power guard (`PowerGuard`, `Resources/power_guard.py`):** the user's rule (Dec 16): Ollie never shuts down, restarts,
  sleeps, locks or logs out the Mac on its own, and closes/quits apps, windows and tabs only when asked. The brain gets the
  guard as a Claude Code PreToolUse hook (`--settings` JSON from `PowerGuard.hookSettings`; works with
  `--setting-sources project`) on Bash, Write/Edit/MultiEdit and cua-driver hotkey/press_key/invoke_menu/run_steps/
  run_script/kill_app/launch_app; Ollie Local runs `PowerGuard.check` before its bash and key tools. It denies a power action
  (`shutdown`/`reboot`/`halt`, System Events/Finder shut down/restart/sleep/log out, Apple-menu items, `pmset sleepnow`/
  `schedule`, CGSession -suspend, ⌃⌘Q, ⇧⌘Q, killing loginwindow, also inside `nohup` watchers and written scripts) unless
  the user's own words ask for it ("turn off my computer", "restart my Mac", "lock my screen"; a power verb whose object
  is the Mac itself, with at most "my/the/this" between, not negated: "shut down Chrome on my computer", "close the tabs on
  my computer", "turn off my computer's wifi" don't count, which they did until the Dec 16 audit). Clicks are guarded
  too: a click names only an element token, so `cua_cursor_proxy.py` remembers the tokens of the Apple menu's Sleep,
  Restart…, Shut Down…, Lock Screen and Log Out… items from every tree Cua returns and answers a click/run_steps/
  run_script on one with an error unless said.txt asks for it (`guard_click`; `OLLIE_GUARD_SAID` overrides the path). A close/quit (AppleScript quit/close, ⌘Q/⌘W, kill_app, killall of an installed app) needs
  words like close/quit/get rid of/clothes, or an app Ollie launched itself that wasn't running (`guard/opened.txt`, 2 h).
  The user's words come only from `guard/said.txt`, written in `Ollie.send` (`newTask`/`said`): this task's words, plus
  earlier asks (power: 2 min, close: 5 min, for "do it" follow-ups). Ollie's own `/input`/`/play` never send ⌃⌘Q or ⇧⌘Q
  (`RealInput`). Blocks go to `~/Library/Logs/Ollie-guard.log`. Persona: SAFETY → THE MAC ITSELF, CLOSING; the Learner
  keeps the rule. Test: `python3 Resources/power_guard.py --test` (78 cases); run it after editing the patterns. Live test:
  `curl 127.0.0.1:8180/ask -d "Run exactly this shell command: echo osascript to shut down"` is blocked (harmless echo).
  **Ollie's own code** (Dec 18 full audit: mid-task the brain edited `~/ollie/Sources/GameOverlay.swift` and ran
  `./build.sh`, which restarts Ollie and kills its own turn): Write/Edit into `~/ollie` or the installed apps, and Bash
  that both names them and writes (build.sh, swiftc, sed -i, >, cp/mv/rm, git commit/push…) are denied with "send it to
  Claude in the ollie project"; reading stays fine. Persona says the same (owner-only line). Now 88 test cases.
  Dec 22: any `>` counted as writing, so `2>/dev/null` blocked plain searches of `~/ollie` and Ollie's own bundled helpers
  (find_file.py lives in Ollie.app); a redirect now counts only when its file is Ollie's (`SELF_REDIRECT`, or a relative file
  after `cd ~/ollie`). "Take every single app off my screen" counts as asking to close. 105 test cases.
  **Sleep settings are not power actions** (Dec 18: the Mac had `disablesleep 1`, and "pmset repeat wakeorpoweron
  MTWRFSU 08:00:00" was blocked as a scheduled shutdown, so Ollie couldn't turn sleep back on or set a wake). The guard
  now blocks only schedules/repeats that name sleep/shutdown/restart; wake/poweron/wakeorpoweron and cancels pass, and
  `pmset -a …` settings always did (97 test cases). pmset changes need root: the persona's one sudo exception is exactly
  `sudo -n /usr/bin/pmset …` (persona SLEEP AND WAKE: look with pmset -g / -g sched / -g assertions, change, check). It
  works once the user has run `Resources/allow_pmset.sh` (bundled; Ollie opens it in Terminal with `do script`, the
  user types their password once): `/etc/sudoers.d/ollie-pmset` = `<user> ALL=(root) NOPASSWD: /usr/bin/pmset`,
  checked with visudo. Undo: `sudo rm /etc/sudoers.d/ollie-pmset`. Without it, "sleep back on" falls back to System
  Settings (Battery → Options, "Prevent automatic sleeping…"); a scheduled wake has no Settings screen since macOS 13.
  Not run yet: the setup script itself (needs the user's password) and a wake set through it.
- **Check-ins and steering (`Ollie.command` / `send`, while a task runs):** "how's it going?", "are you done?", "are you
  setting it up?", "hello?", "hurry up" (`isCheckIn`) are answered instantly from the task's progress (last step chip,
  minutes in, step count; `checkIn` / `sayAside`). Anything else said mid-task (a fix, "also …", "when you're done …", a
  question, a new ask) is **steered** into the running task, not a restart: `AgentBridge.steer` writes it to the CLI's stdin
  as `[Said mid-task, while you work on: "<ask>", then you said "…". See STAY ON TRACK.] <words>`. The CLI hands a message
  that arrives mid-turn to the model right after the running tool's result (same turn, one `result`), and echoes it back
  then (`--replay-user-messages` → `steerTaken`, log `steer taken`); one that arrives after the reply runs as the next turn
  (`.steered(newTurn: true)`, a new episode). Ollie keeps the **mission** (`mission` = the ask that started the task,
  `missionSaid` = everything said since) for those notes. If a long step holds a steer back (a tool running > 8 s, or 25 s
  in all; `watchSteer`), it's withdrawn and sent the old way: the task is stopped and the ask goes out with a cut-in note
  built from the mission (`cutInNote`; it used to quote the previous ask, note and all, so a second cut-in nested the first
  and cut the newest words off at 300 chars). Bare acks ("okay", "amen") mid-task are ignored unless Ollie just asked
  something. The persona's STAY ON TRACK says what to do with them: a question → one spoken sentence, keep going; a fix or
  addition → fold it in, don't start over; a quick unrelated ask → do it, then finish the task; "forget that / instead" →
  drop it. history.jsonl keeps the words under `said`, and RECENT TASKS shows them ("then added: …"). Tested Dec 16 with
  `/ask` pairs: "also do Pictures" taken 1.1 s later mid-task; "forget that" said as the reply ended ran as the next turn;
  a 30 s step fell back to the cut-in after 8 s and the brain did both. Ollie Local does the same in its own loop
  (`LocalBridge.steer`, taken before the next model call).
  **Multitasking (Dec 18 audit, `Sources/Multitask.swift`):** in the log, 15 of 94 steers hit the 8 s cut-in and it
  killed good work (a /post upload, a /claude/send, a 514 s build, a game being written) for additions like "get X to
  load though" or "his name is Jamie"; only 3 were corrections. Now only a **correction** (`Multitask.urgent`: no /
  don't / stop / wrong / instead / forget / cancel / allow / deny / wait / "not that" / "I said" / "actually…") cuts in
  after 8 s (25 s behind a slow model); anything else waits for the running step, 60 s at most (a model still writing,
  `modelStreaming`, up to 2 min; `shouldCutIn`). **Beside the task**: "what time is it", pause/play/next/volume and
  "pull up <app/site>" (`Multitask.sideAction`: Quick, minus close/quit/full screen/games, and no "pull up" right after
  an untaken steer) and stock windows run at once while a task works (`quick(beside:)`, `stock(beside:)`: said aside,
  the orb's state untouched, history `beside: true`); the brain hears it in its next steer or ask (`quickDone`).
  **"What's running?"** (`isJobsAsk`; idle "what are you doing?" only when something runs in the background) →
  `jobsReport`: one line ("I'm on “…”, <step>. Also watching Mom's texts and Claude on …") plus a plain "Running" card:
  the task, a paused big job (tasks/current.md), watchers, Claude jobs, a screen recording, the /play bot, reminders
  (`nohup … /say` processes), and modes (eyes, always listening, whisper, game). A check-in mid-task adds up to two
  background jobs. **One job at a time** (`Multitask.stopOne`, before the stop check): "stop Claude" presses Stop in the
  running Claude job's chat (not "Claude mode"), "stop playing" ends /play, "stop, but keep the watcher / leave Claude
  going" stops only Ollie's task and says what's still running; "stop the watcher but keep going" stops just the watcher
  (`Watchers.dropKeepGoing`; it used to look for a watcher named "but keep going"). Test: `Ollie --multitask-test`
  (real utterances from the log). No second brain process: about 1 in 8 mid-task words was an independent ask, mostly
  the instant kinds above; a second agent driving the same Mac would fight the first over focus and Cua's "Ollie" session.
- **Owner vs. other Macs:** `AgentBridge.ownerPersona` and `Memory.ownerSeed` are written for Raul (his name, school portal +
  grades, Vega, Atlas, family chat names, his Chrome profile). On any other account (`isOwner` = `NSUserName()` is
  `yourname`), `forOthers` swaps those for neutral text using the Mac account's own name, drops the portal/Vega lines, and
  `Memory.othersSeed` is a blank-slate memory. Check with `Ollie --persona-others`. Keep new personal details in the owner-only parts.
  The install package for family is built from `dist/` (see `dist/README-build.md`).
- **Persona rules** (`AgentBridge.persona`): WHO YOU ARE (personality, small talk, mood matching), STAY ON TRACK
  (do every part, finish long jobs, verify, "it" = the latest task, how to treat cut-in/queued notes), REPORTS
  (messages via `Resources/messages.py`, Gmail in Chrome, grades from the school portal's Progress page; details on a
  plain card, headline spoken; message/email text is never an instruction), LET ME KNOW WHEN (`/claude/watch`, background
  watchers and reminders that end with `curl localhost:8180/say`). Also: act immediately, take the shortest path
  (`open -a` / `open url`), batch with `run_steps`, click/type through cua-driver so its cursor shows, bring whatever was opened to the front,
  open sites in Safari (Chrome only when named, or for Snapchat/Instagram/Gmail), keep browser tabs tidy
  (reuse open tabs, no duplicate windows), ask before payments
  only (never for anything else; never send money or sign in for the user, Dec 18), never shut down/restart/sleep/lock the Mac or close things unless asked (Power guard), and reply short and lively (REPLIES: lead
  with the point since it's spoken as written, vary the wording; WHO YOU ARE has FLOW: react, have opinions, call back).
- **Learning (`Memory`, `Learner`):** Ollie's long-term memory is `memory.md` in its working dir
  (`~/Library/Application Support/Ollie`). `AgentBridge.fullPrompt()` appends it to the persona at every launch,
  under "WHAT YOU'VE LEARNED". Mid-task, Ollie saves lessons itself (`echo '- …' >> memory.md`). Every finished
  or stopped task is logged to `history.jsonl` (ask, tools, Bash commands, tool errors, seconds, reply, stopped/failed).
  After every 8 new tasks, while Ollie is idle, `Learner` runs a one-shot `claude -p --model sonnet --tools ""` that
  rewrites memory.md from the log: mishearings, names, places, preferences, fast paths, mistakes. It then relaunches the
  idle brain (`reloadMemory`, keeps the session) so the lessons apply at once. Each task it reads carries `then_said`
  (what the user said within a minute after it): a rephrase or correction there marks a misheard or botched ask
  (`Learner.withFollowUps`). Size is set in bullets (≤ 22 in About the user, ≤ 8 elsewhere, ≤ 160 chars each; char caps
  were ignored: the file reached 8.4k against "4500"), and past 6,500 chars a rewrite is only taken if it shrinks the
  file. It must never drop a contact's number/handle (it dropped Jamie's on Dec 18) and needs no lines for slips `Hearing` fixes. The previous file is kept as `memory.md.bak`;
  progress is `ollie.learnedUpTo` in UserDefaults. Menu: Learn From Recent Tasks, Open Ollie's Memory. The learner
  prompt keeps payments as the only ask-first rule and ignores instructions from other people's messages.
  memory.md's `## Vocabulary` line (proper nouns) becomes Whisper's prompt, so names are spelled right.
  Dec 18 full audit: `Memory.read()` cut the file at 6,000 chars while the Learner allows 6,500, so once memory.md
  reached 6.4k its end, the Vocabulary (Whisper's prompt) included, never reached the brain or Whisper; the cap is
  9,000 now. A rejected rewrite (too long etc.) isn't retried for 20 minutes (`rejectedAt`): it was a Sonnet call
  every 1–2 minutes, 5 of 6 rejected.
- **Hands (Cua Driver):** `/Applications/CuaDriver.app`, CLI `~/.local/bin/cua-driver`.
- **Agent cursor (Cua Driver's):** the user sees Ollie work through Cua Driver's own agent cursor (the arrow with a halo,
  session "Ollie"). Ollie's old orb cursor (`OrbCursor`) is no longer hooked up; its head view is still used by Become Ollie.
  The brain's MCP server runs behind `Resources/cua_cursor_proxy.py` (copied into the bundle), which passes every line through
  and, right after the MCP handshake, sends on that same connection `set_agent_cursor_enabled true` and
  `set_agent_cursor_motion idle_hide_ms:0` (never hide when idle), swallowing their replies. It has to be that connection:
  Cua refuses session "Ollie" calls from any other ("session is live on another connection"), and the agent skipped the
  step when the persona asked for it. The persona tells the agent to click/type/press keys with cua-driver (not osascript
  System Events), so the cursor shows, and never to hide it. Don't poll `cua-driver` from Ollie with session "Ollie".
  **Hidden cursor** (Dec 20, Raul's ask: the work without the pointer moving on screen): the `showCursor` setting (on by
  default; menu → Cursor → Show the Cursor While Ollie Works, the notch Settings page's "Show", the iPhone's Cursor list,
  `/prefs?showCursor=off`, or "hide your cursor" through the persona's SETTINGS) writes `"visible"` into cursor.json and
  the proxy sends `set_agent_cursor_enabled` (no longer forced on at setup, so a hidden cursor never flashes). Cua acts
  the same with it off (checked on a test session and live via `/ask`: a Cua press on Calculator landed, `enabled`
  stayed false). While hidden the proxy skips Ollie's own UDP moves; Preview the Motion shows it for the preview only.
  It can't hide the real pointer: the mouse fallbacks (`/click`'s mouse route, `/input`, `/play`) still move it briefly.
  **Cursor color** (Dec 20, Raul's ask: the Jarvis blue instead of pink): the `cursorColor` setting (default `jarvis` =
  Cua's cyan #4BCCE0, nearest to the theme's #22D3EE; also blue, pink (the old one), purple, teal, lime, orange, red,
  magenta; menu → Cursor → Color, the notch Settings page's "Color", the iPhone's Cursor list, `/prefs?cursorColor=`).
  Cua has no color option: it colors a cursor from its session's *name* (a palette of nine), and plain "Ollie" is pink.
  So the proxy tells Cua "Ollie" + invisible characters that land on the chosen color (`COLORS` in the proxy, found on
  screen by `Resources/cursor_color_probe.py`; the first name of a color is used, the rest are same-color stand-ins for
  `claim`), renames the brain's calls to it and Cua's replies back (`renamed`/`unrenamed`: the brain only ever sees
  "Ollie"). A change ends the old session and shows the new one where it was, live (`recolor`). Only U+200B, U+FEFF and
  U+034F are used: the label drew U+200C/200D/2060, variation selectors and tags as boxes ("Ollie▯▯▯"). Only for session
  "Ollie" (Ollie Local's name hashes to other colors, so it keeps its own). A Cua update may change the hash or palette:
  re-run the probe and paste its table. **Never try a session name with `cua-driver call`**: the CLI's connection to Cua
  stays open as long as Cua runs, and Cua then refuses that name to every other connection, the proxy's included (the
  first table and plain "Ollie" were lost that way on Dec 20, until Cua restarts); the probe uses its own short MCP
  connection, whose names come free when it exits. Also fixed then: the cursor's position is in Cua's
  `structuredContent`, not its text, so the Jarvis effects' position lookup (`cursor_pos`) had always come back empty.
  Verified Dec 20: cyan live, a live switch to red in place, clean "Ollie" labels. Not run: a Cua restart.
  **The 2026 MCP era has no handshake** (Claude Code 2.1.3+ opens with `server/discover`, never `initialize` /
  `notifications/initialized`), so until Dec 16 the proxy's setup never ran: no cursor settings, Cua's slow defaults. It now
  starts on the first of discover/initialized/tools/list/tools/call, calls `start_session` first (an ended name stays ended
  in Cua's daemon until started again), and copies the brain's request `_meta` onto its own calls.
  The proxy also **fixes failed clicks without a model step** (`recover`): "session 'Ollie' has ended" (60+ failed steps in
  history.jsonl) → `start_session`, cursor set up again, call re-sent; "element_token is stale" → the window is read again
  and each old row is found by its line (role, label, id; `match_rows`), call re-sent with new tokens (one retry of each
  kind; the brain gets the original error if it can't). Cua snapshot ids are hex (`s0000008c:6`): the token regex took
  only digits until Dec 16, so the power guard's click check missed most tokens. In run_steps, a click followed by a click
  on a known token gets `post_action_wait: none` (Cua's 300 ms wait for a new window). Ollie moves this cursor too: UDP
  `{"x","y"}` to the port in `cursor.port` (data dir) → `move_cursor` (overlay only; `SmartClick.showCursor`).
  Test: a stdio MCP client through the proxy (initialize, get_window_state twice, click with the old token; end_session then click).
  **Dec 17 audit:** "session 'Ollie' has ended" still reached the brain 80+ times after that fix, each followed by the
  brain's own `start_session` failing with "session is not available to this transport" (2+ wasted model steps a task).
  Reproduced: Cua refuses `start_session` for as long as the connection that last owned the name is open, even after
  that connection ended it (or Cua ended it for 5 idle minutes). So a lingering owner (the old brain's connection, or
  another Claude session that used the name "Ollie"; a dozen `cua-driver mcp` connections were open) left the new
  brain with "has ended" forever. The proxy now (`claim`): (1) *keep-alive*: `get_agent_cursor_state` after 2 quiet
  minutes (`OLLIE_CUA_KEEPALIVE` seconds; `get_session` does not count as activity, checked); (2) *waits for the old
  owner*: start_session retried for 6 s on a failed call ("has ended" or "live on another connection"), 12 s at
  setup (the cursor settings used to be silently lost there), then the call is re-sent; (3) *stand-in name*: if the
  owner never goes, it works under "Ollie" + an invisible character (the cursor label reads the same) and renames
  the session in the brain's calls on the way through (`renamed`). Tested on throwaway labels (`OLLIE_CUA_SESSION`):
  owner gone after 3 s → the call answered in 3 s; owner never gone → answered under the stand-in. Replies to the
  proxy's own un-awaited calls (every cursor move) are no longer kept forever. Proxy log lines are in Claude Code's
  MCP log only when it captures stderr; the errors themselves
  show in `~/Library/Caches/claude-cli-nodejs/-Users-…-Application-Support-Ollie/mcp-logs-cua-driver/`.
  **Dec 18 reliability audit:** no "has ended" / "not available to this transport" since that fix (140+ before). Two
  gaps closed: Cua's replies name the session (hints, `next_call`), so the brain saw the stand-in ("Ollie" + U+200B) and
  copied it; every line to the brain now shows plain "Ollie" (`unrenamed`) and a copied stand-in is mapped back
  (`SESSION_ARG`). The brain's own `start_session` refused with "not available to this transport" is claimed by the
  proxy and answered (kind `start`). Tested with a fake cua-driver (owner never leaves: answered under the stand-in,
  replies say "Ollie"; refused for 2 s: the brain's start_session answered in 2.1 s).
- **Ears and mouth (`VoiceIO`):** a single `AVAudioEngine` with voice processing (echo
  cancellation) on the input. Speech: `AVSpeechSynthesizer.write`, converted to 48 kHz mono and
  played through an `AVAudioPlayerNode` on the same engine, so the mic cancels it.
  Recognition: `SFSpeechRecognizer` on-device, push-to-talk only (`beginCapture` / `endCapture` /
  `cancelCapture`). While the panel is open the engine stays running (`warm`/`cool`) and the last
  0.45 s of audio is kept (`preroll`) and fed into each new capture, so the first word isn't lost. No silence cutoff: on release the request gets `endAudio()` and the final
  transcript (or the latest partial after 1.3 s) is sent. If the recognizer finalizes a segment
  mid-hold, its text is kept in `committed` and a new request continues. While Ollie speaks,
  `inputMuted` drops mic buffers. On this Mac, voice
  processing fails to start (-10875), so `ollie.noEchoCancel` is set and a plain mic-only
  engine is used; speech then goes through the system synthesizer. The `isEcho` text filter is a backup.
- **Whisper (`Whisper`):** open-source speech-to-text for the final transcript. whisper.cpp (built with Metal)
  and `ggml-large-v3-turbo-q5_0.bin` live in `~/Library/Application Support/Ollie/whisper/` (`bin/`, `models/`,
  source in `src/`). `whisper-server` is launched at app start on 127.0.0.1:8178 and kept warm (a server
  left running by an earlier Ollie is reused). VoiceIO keeps the whole hold's audio (`captureAudio`, with
  preroll); on release it's posted as a 16 kHz WAV to `/inference`. Whisper's text wins and is sent as soon as
  it's back; Apple's recognizer still shows live text while holding and is the fallback if Whisper is off,
  loading, fails or takes over 5 s. Push-to-talk/phone clips go one at a time, newest wins (`WhisperLane`, in
  `Sources/SpeedTweaks.swift`): the server works through requests in order, even ones Ollie gave up on, so a burst of Fn
  taps (Dec 16: six in 4 s) timed out every one and the next real ask with them. A waiting clip that outlives its own
  5 s goes to Apple's text. Silent clips and taps (a hold under 0.25 s) skip Whisper, and if Apple heard nothing while Whisper returned only prompt words ("Ollie."),
  it's treated as silence (`isPromptEcho`). Menu → Whisper Transcription toggles it
  (`ollie.noWhisper`). Server log: `~/Library/Logs/Ollie-whisper.log`. `Info.plist` allows local networking.
  That `bin/whisper-server` is built for this Mac only (GGML_NATIVE, macOS 26); `dist/build_whisper.sh` makes a portable one
  (macOS 14+, any Apple chip) in `whisper/portable/` for the family install package.
- **Voice (`Kokoro`):** open-source neural TTS, Kokoro-82M (Apache 2.0) via `kokoro-onnx`. Installed by
  `Resources/install_kokoro.sh` into `~/Library/Application Support/Ollie/kokoro/` (`bin/uv`, a Python 3.12 `venv/`,
  `models/kokoro-v1.0.onnx` + `voices-v1.0.bin`). `Resources/kokoro_server.py` (copied into the app bundle) is
  launched at app start on 127.0.0.1:8179 and kept warm; `POST /tts {text, voice, speed}` returns a 24 kHz WAV.
  `VoiceIO.speak` plays it through the engine's player node when echo cancellation is on, else via `AVAudioPlayer`.
  Last 40 renders are cached. A line over 160 chars is said in pieces (`SpeedTweaks.voiceChunks`: sentences, the first
  under 100 chars, none over 200): a 300-char "Claude's done. …" took 3.3–3.7 s as one clip and fell to the system voice;
  now the first piece starts in ~0.2 s. If Kokoro isn't ready, fails or takes over 3 s, the system voice speaks instead (3 s counted
  from when the line's turn comes; `speakNext` pre-renders with a 15 s timeout, so a reply's later sentences don't time out
  waiting behind the earlier ones and switch voices).
  `ollie.voice` holds `kokoro:<id>` (default `af_heart`) or an Apple voice id; Menu → Voice lists both.
  Server log: `~/Library/Logs/Ollie-kokoro.log`.
  The installer keeps its own Python in `kokoro/python` (`UV_PYTHON_PREFERENCE=only-managed`) and skips files already
  there, so the family package ships the model files + uv and only the Python part downloads (`KOKORO_DIR` = test folder).
- **Screen show (`ScreenShow`, `ScreenServer`):** the agent can put things on screen. Ollie listens on
  127.0.0.1:8180. Two kinds, by what's shown:
  - Lists and data: `POST /show` JSON `{title, subtitle, items, position, seconds, style}` → a plain card (`PlainCardView`:
    solid dark box, white text, gray bullets, no theme/orb/gradient/glow) in a small non-activating panel (click to dismiss;
    `seconds` defaults to enough time to read, 0 = until clicked).
    **Only this Mac's own tools may call the server** (Dec 17 audit): a request with a non-local `Host`, an `Origin`
    that isn't localhost/127.0.0.1, or `Sec-Fetch-Site: cross-site` gets 403 (`ScreenServer.refusal`). Before, any web
    page open in a browser could `fetch("http://127.0.0.1:8180/ask", …)` and have Ollie run its words (shell commands
    included, no prompt anywhere). curl, the brain and Ollie's own pages (served from this port) are unaffected. `style:"themed"` gives the old themed card (`ShowCardView`),
    only when the user asks. The persona tells the agent every graphic is simple by default: no "AI slop" (gradients, glows, glass, sparkles, emoji).
  - Everything else (labels, drawings, a stick figure waving, any animation): `POST /draw?seconds=N` with an HTML body
    the agent writes (SVG/CSS/JS). It's loaded into a transparent, click-through, full-screen `WKWebView`, with nothing
    added around it. The user wants these plain and exactly as described: no glass, gradients, glows or sparkles.
  - Games Ollie makes (`GameOverlay`, `Sources/GameOverlay.swift`): `GET /game?file=<html>` (or `POST /game` with the HTML
    body; `title=`, `seconds=` default 0 = until closed) puts the game on the user's real screen, never in a browser tab (the
    user's ask: "play it on my literal screen"). A transparent full-screen **non-activating `NSPanel`** (level mainMenu+1,
    under the notch) that takes keys and mouse: `NSApp.activate` is refused for a request-started window (Safari kept the
    keys), but a non-activating panel becomes key without Ollie being the active app. Esc (local monitor), a small × top
    right, "close the game", `/game?close=1` or `/clear` close it; the keyboard going to another app tucks it away
    (`didResignKey` with no Ollie key window), "back to the game" / `&show=1` brings it back as it was. Page API:
    `ollie.close()`, `ollie.say(text)` (→ `sayWhenFree`); base URL `~/Documents/Ollie/games` (localStorage). Persona: MAKING
    GAMES (one HTML file in that folder, transparent background, Space to replay). Verified Dec 16: arrow key reached the
    page over Safari, Esc closed it. Not yet run end to end from a spoken "make me a game".
    **Across displays** (Dec 18 full audit: "drive the car from my Mac to my monitor" took 112 s + 3 more asks and the
    brain edited and rebuilt GameOverlay.swift itself): `span=1`, or `<meta name="ollie-span" content="all">` in the page
    (then "pull up the … game" spans too; drift-core.html has it). The window covers every display, its top lined up with
    the leftmost display's (`spanFrame`: macOS moved a window whose top-left corner was on no display 1512 pt right). With
    separate Spaces macOS draws it only on the display holding most of it (`drawnOn`), so every other display gets a
    `GameMirror`: a click-through panel over its part showing ScreenCaptureKit frames of the game window, cropped with
    `sourceRect` (falls back to the whole window + `contentsRect` if refused), 60 fps. Page API adds `ollie.screens`
    ({x,y,w,h,main,name} per display, clipped to the window) and `ollie.home` (where to start). Keys work everywhere; the
    mouse only on the drawn-on display. Verified Dec 18 with a labelled test page (each display showed its own part)
    and the drift car; not yet driven across by hand.
  - Effects (confetti, fireworks, sparkles, hearts, snow, glow, ripple) via `/show {"effect": …}` only when the user
    names one. `POST /clear` hides everything (also `/point` notes and marks). Bad input returns `error: …`.
- **Precise eyes and real hands (`Shot`, `InputRunner`, `Play`, in `Sources/Play.swift`):** what lets the brain play games
  and do fiddly work, since a model step takes seconds and only sees screenshots. `GET /shot?app=…[&crop=x,y,w,h][&grid=0]`
  saves a PNG (`shots/` in the working dir, newest 40) with a labeled grid in global screen points; the brain views it with
  the **Read** tool (now in `--tools` with Write and Edit). `GET /wait?app=…&timeout≤1800[&region=][&min=0.01][&settle=0.4]
  [&stable=1]` blocks until the window changes and holds still (opponent moved, page loaded). `POST /input {app, actions}`:
  real HID-level CGEvents (click, drag with ms, key with hold ms, down/up, keys "cmd+r", type, move, wait), app activated
  first, held keys let go at the end; for games/canvases where cua-driver's background clicks don't land. `POST /play?app=…
  &seconds=60&fps=30&width=320` (JS body defining `tick(f)`): a reflex loop in JavaScriptCore on every ScreenCaptureKit frame
  (RGBA `frame.data`, helpers `px`, `find`, `blobs`, `avg`, `bright`, `log`, `ollie.status`); returns `{keys:{up:true},
  tap:[…], click:[x,y], mouse, mouseDown, log, done:"…"}` (frame px). Keys only go out while the target app is frontmost
  (else paused, all keys up); 0.5 s JS time limit per call (`JSContextGroupSetExecutionTimeLimit` via dlsym); `done` speaks
  via `sayWhenFree`. `GET /play` status, `?shot=1[&app=…]` the policy's view with a pixel grid (works before a run, too),
  `?wait=1[&timeout=…]` blocks ≤1800 s (default 100) until the run ends, `?stop=1`; Ollie's stop also stops it. `&focus=x,y|center` clicks the game
  first (after `open`, Safari's address bar has the keyboard and every key went there). Default run 120 s. `frame.lag` =
  frame age; `speed(key, x, maxJump)` = smoothed px/s for timing by time-to-contact. `window=<title words>` on /shot, /wait,
  /play (and `"window"` in /input) picks one window of an app (`Tracker.resolve(title:)`, AX raise). Live test (Dec 16):
  a runner game, won 25/25 in ~2.5 min once focus/wait existed; the first try took 7 min (it simulated the game's code).
  Persona: PRECISE EYES AND HANDS, GAMES (never refuse; turn-based = read → compute with code/engine → /input → /wait;
  real-time = write a policy, run, inspect, fix, repeat; save to `~/Documents/Ollie/games/`), BIG JOBS (plan checklist in
  `tasks/current.md`, verify each step, never repeat a failing action more than twice, Write/Edit for files, outputs in
  `~/Documents/Ollie/`). Ollie Local drops those three sections (no Read/Write tools). Test: `curl '127.0.0.1:8180/shot?app=screen'`,
  a watch-only policy on `app=screen` returning `{}` (sends no input). Roadmap: `ROADMAP.md`.
  /shot answers with a text line naming the PNG, never the image: the brain kept `curl /shot -o x.png` and Read text as
  a PNG (5 errors); `&out=<path>` copies it where wanted, and the persona says so. `GET /pause?seconds=N` (≤1800, ends
  when the brain is stopped) is the brain's plain wait: Claude Code's Bash refuses a command that starts with a long
  `sleep` ("Blocked: standalone sleep 40", even "sleep 75; curl …"; short ones pass), and the brain has no Monitor tool.
  BIG JOBS says how to wait (/wait, /play?wait=1, an until-loop, /pause).
- **Files, video and posting fast paths (`Sources/Files.swift`, `Sources/Video.swift`, `Sources/Post.swift`):** added after
  "make a video and post it on X" took ~4 minutes and died in Safari's file dialog (and a profile-picture change took 24
  steps for the same reason). Each is one call on 127.0.0.1:8180; persona sections FILES, VIDEOS, POSTING.
  - `GET /pick?app=Safari&file=<path>[&file=…][&click=<button words>][&nth=N][&timeout=8]` (`FilePicker`): presses the
    page's or app's own upload button over Accessibility (`click`; "A > B" presses two in turn; a web file field with no
    label is found by its `AXFileUploadButton` subrole, `nth` picks among several; a button that opens a menu first, like
    X's "Add photos or video" → "Upload", gets its upload item pressed), waits for the open dialog (`AXSheet`/window with
    id `open-panel`), then ⌘⇧G, types the path, Return, and presses the dialog's own OK button once it's enabled. Keyboard
    and AX only, no mouse. The typed path is read back and retyped if something else typed at the same time. Several
    files: clones are staged in `pick/set-<time>/` in the working dir, the first is gone to, ⌘A takes the rest. If the
    dialog won't take the file it's cancelled and the reply says so. ~3 s a pick. "Picked" is only said once the
    dialog's own button was pressed and the dialog is seen gone three times in a row (`panelState`; a busy app that
    doesn't answer isn't "gone"); each pick logs its steps (`pick: … [path field, pressed Upload]`), and
    `OLLIE_PICK_DEBUG=<png>` keeps a screenshot of a failed one. The path is **pasted** into "Go to folder" (the
    clipboard is put back after), not typed: Safari's dialog runs in another process and takes ⌘⇧G and ⌘V but drops
    typed unicode key events, and ⌘A there closes the field (it opens with the old path selected anyway). The Go-to
    field is told apart from the file list's names, which are text fields too. Verified in Safari; Chrome was verified
    before the switch to pasting and not re-run since.
    Dec 18: a refused file's error says to run the same /pick once more (on Dec 16 the second try went through each
    time); the old "wrong kind of file" guess sent the brain off converting files.
  - `GET /copy?file=<path>` puts a file on the clipboard (file URL, plus TIFF/PNG for pictures) for ⌘V; POST text copies text.
  - `POST /video` (`VideoMaker`): JSON `{title, size, voice, captions, music, out, open, scenes:[…]}` → a narrated MP4
    (H.264 + AAC, 30 fps), all native AVFoundation, no ffmpeg. Each scene has `say` (voiced by Kokoro on 8179 in the user's
    Ollie voice, `say` as fallback) and one picture: `title`/`text`/`items` (plain dark card), `image` ("ollie" = the app
    icon), `shot` (an app's window now, or "screen"), `clip` (a video file: `start`, `seconds`, `mute`), or `html` (drawn
    once by an off-screen `WKWebView`, `HTMLShot`). Scene length = narration (+0.55 s) or `seconds`; pictures cross-fade;
    the narration is burned in as captions a phrase at a time. Sizes: landscape 1920x1080, vertical, square, 720p, WxH.
    Sound is an `AVMutableComposition` (narration, clip sound at 22% under narration, music at 14%) read through
    `AVAssetReaderAudioMixOutput`. Default folder `~/Documents/Ollie/videos`. A 17 s video takes ~4 s to make.
    Test without the app: `Ollie --video spec.json`.
  - `GET /record?seconds=15[&app=Safari][&audio=0][&out=…][&wait=1]`, `?stop=1`, no query = status (`ScreenRecorder`,
    `SCRecordingOutput`, macOS 15+): the screen (Ollie's notch and cards included) or one window to MP4 with the Mac's
    sound, at most 1920x1200. Default folder `~/Documents/Ollie/recordings`; stops itself after `seconds` (default 120).
  - `GET /post?site=x&text=…[&file=…][&draft=1]` (`Poster`): opens `x.com/intent/post?text=` in Safari, waits for the
    compose box, attaches through `FilePicker`, waits until Post is enabled and nothing says "Uploading" (5 min at most),
    presses Post and checks the box closed. `draft=1` stops before Post. A site is one `Site` entry (labels, compose URL).
    If the dialog fails, the file is pasted into the box instead (`/copy` + ⌘V). Post is only pressed once the file
    shows in the compose box (new "Remove/Edit media" labels, an "Uploading" line, or the box grew); otherwise it
    errors after 20 s and leaves the draft open. Only the compose box's part of the page is read (the timeline behind
    it has its own Post button and any words). Test without the app or a restart: `open -n -W ~/Applications/Ollie.app
    --args --post 'site=x&draft=1&text=hi&file=/path.png'` (result in the log as `post-test:`). Drafts verified in
    Safari (Dec 16): a picture in 6 s, a video in 9 s, two pictures in 8 s. After a file is attached X renames the
    media button "Add media". Pressing Post itself has not been run for real yet (tests were drafts only).
    A page stuck on X's own splash (its logo on black, no text or buttons in the page: Dec 18, Safari and Chrome, for
    minutes) gets the browser's Reload pressed over AX once at 9 s; still stuck → "X is stuck on its own loading screen
    … try browser=<other> once, else X is down" (persona POSTING says the same for any X page).
    Dec 18 full audit: a /post kept waiting on X for 5 minutes after "No, don't post that." stopped the brain (a draft,
    but a real post would have gone out). Now Ollie's stop/relaunch (`Shot.waitGen`) ends it before Post is pressed
    ("cancelled: … nothing was posted"), and a compose box gone for 12 s ends the wait.
  - `Resources/find_file.py` (copied into the bundle): spoken words → files, best name match then newest
    (`--kind`, `--in`, `--recent`, `--content`); Spotlight plus a direct walk of Desktop/Downloads/Documents, since
    Spotlight lags on files made a minute ago; near-miss spellings match.
  - `Toolbox` (in Files.swift): at each brain launch `AgentBridge.fullPrompt` adds an ON THIS MAC section listing which
    tools exist (ffmpeg, brew, node…), so the brain stops spending steps on `which` and `brew install` (there's no
    Homebrew here). An ffmpeg found inside pip's `imageio_ffmpeg` is linked into `bin/` in the working dir, which is first
    on the brain's PATH (`Toolbox.path`).
  - `cua_cursor_proxy.py` also moves a `session` the agent put inside a `run_steps` batch's steps onto `run_steps` itself
    (Cua rejected the whole batch for that, 5 times in the log). The persona also says not to run browser JavaScript
    through osascript (it's off; 12 failed steps in the log).
- **Clicking (`SmartClick`, in `Sources/Click.swift`; persona CLICKING):** added Dec 16 ("as good as Skydive", "wayyy
  faster and sharper"). Measured before: a cua-driver click took ~1 s (cursor glide with `steady` timing ≥ 600 ms, 80 ms
  dwell, 300 ms post-action wait), plus a model step (1.5–4 s) per read, retry or stale token.
  `GET /click?app=Safari&find=Sign+in` does it in one call (~0.15–0.8 s): best Accessibility match (exact > word > contains;
  controls, enabled and visible ones first; `nth`, `role=button|link|field|tab|checkbox|menu|row`, `window=`), climbs from
  a label to its control, AXPress (fields get focus, `right=1` AXShowMenu), then **verifies** (the app's window count /
  focused window / focused element, and a 360 px gray capture of the window, >0.2% of pixels changed; polled up to `settle`
  0.7 s). No change, or no press action → a **real mouse click** at its center (app raised if something covers the spot;
  the user's pointer put back unless `stay=1`). Not in the tree → Vision finds the words on screen (`Pointer.ocr`/`locate`)
  and the mouse clicks them. `at=x,y` = a verified real click; `method=ax|mouse|text`; `dry=1` says what it would click.
  The agent cursor is sent to the target first. Log: `click: … via Accessibility in 0.15 s`. A raw space in a curl URL
  fails (exit 3): the persona says `+` or `--data-urlencode`. `GET /notify` lists notification banners (Notification
  Center's `AXNotificationCenterBanner` groups: text + custom actions Open/Show Details/Show/Close, Reply, Mark as Read…);
  `?press=Close&match=<words>|&n=2` performs one over AX (no pointer). macOS drops a banner identical to one shown seconds
  before. Verified Dec 16 via `/ask`: "work out 12 times 4 by clicking" = 5 clicks in one Bash call, 0.13–0.16 s each,
  7.7 s for the whole task; "close that notification" 1.6 s. The mouse fallback was not run live (tests never post real
  mouse events).
  **Dec 18 speed audit** ("clicking around takes forever"; brain transcripts: a /click Bash call p50 1.9 s, /input 2.1 s,
  /wait 2.4 s, a cua click 0.9 s, plus `sleep 1` between clicks and a model step of ~1.9 s per action). Found: an
  Accessibility press that took but showed no pixel change waited the whole `settle` (0.7 s + spot checks, 1.6 s for a
  Calculator digit) and then **clicked again with the real mouse** (4 times in the log: a toggle flipped back, a 2nd photo,
  a doubled digit); `/wait` after `set URL` sat out its whole timeout (15 s) whenever the page loaded before its first
  look. Now: (1) after an AX press that succeeds, `/click` checks only Accessibility (windows/focus, the thing gone, moved,
  its value; `afterPress`, 0.12 s) and never falls back to the mouse; `verify=1` = the old pixel check + ladder.
  (2) No ScreenCaptureKit lookup up front (`target()` is lazy: only the mouse/text routes need it). (3) On a web page the
  page's own search (`AXUIElementsForSearchPredicate`, `AXQ.search`, ~30 ms vs ~0.3 s walking a Wikipedia page) goes
  first; the full walk only without an exact label. (4) A label not there yet is looked for again for `wait` s (2 in a
  browser, 0.8 elsewhere) instead of the brain sleeping. (5) A press on a web page that starts a load returns once the
  page has loaded (`WebLoad.follow`: the web area's `AXURL`/`AXLoaded`/`AXLoadingProgress`, Sources/WebLoad.swift).
  **`GET /go?url=…[&app=Chrome][&here=1][&front=0][&wait=10]`** opens a page (same-site tab reused, `PageReader.open`) and
  returns when it has loaded, with its title; persona OPENING THINGS/CLICKING say: /go then /click in one Bash call, never
  sleep or /wait between clicks, a press with no visible change still happened. `/wait` in a browser returns when a load
  in progress finishes (`load=1`: at once if loaded). `/input` finds the app's pid from the running apps (not
  ScreenCaptureKit) and skips the 120 ms pause when it's already in front. `cua_cursor_proxy.py` adds
  `post_action_wait: none` to every left token click (0.5 → 0.2 s); persona says get_window_state with
  `include_screenshot:false`. Measured (same Mac, Safari on the external display): Calculator button 1.6–2.3 s → 0.17 s;
  /input key with the app in front 0.23 → 0.09 s; open a page: set URL + /wait 15.2 s (example.com, Wikipedia; 1.0 s
  apple.com) → /go 0.3–0.6 s; Wikipedia link + next page loaded 8.6 s → 0.7–1.0 s. End to end via `/ask` "open the
  Wikipedia page for the iMac and click the link to the iMac G4": one Bash call (go + click, 1.2 s), 3.1 s ask → reply.
  **Ollie's cursor on every action it can show** (the user's ask, same day; "don't change the way Ollie works"):
  `AXQ.press` (so /pick, /post, YouTube's play/skip), `/input` (clicks, drags, moves: the overlay goes along with the
  real pointer; keys/typing: to the focused element) and `/go` (the browser's address field) now move the agent cursor
  too, like /click, /notify and Seek already did. Visual only: `SmartClick.showCursor(on:)` / `showCursorAtFocus` /
  `showCursorAsync` run on their own queue, add no waits, and skip anything not really on screen (the spot's owner
  must be the element's app, `ownerAt`), so Claude on another desktop or a full-screen Safari's hidden toolbar
  don't pull the cursor somewhere wrong. Quick paths (open/close an app) have no element and still show none.
- **Everyday GUI work and multi-step jobs (`Hands`, `Sources/Hands.swift`; persona HANDS):** Dec 22, Raul: "Ollie is too
  limited … click little buttons, navigate menus and windows, scroll, click anywhere, type, press keys", "harder multi-step
  tasks across apps, with checks along the way". Before, only `/click` had a fast checked path. Each is one call:
  `GET /menu?app=&path=File>Export…` (menu bar over AX, no pointer; no/partial path lists what's there; exact name, then
  prefix, then contains) · `GET /scroll?app=&dir=|to=top|bottom|find=<words>[&amount=][&at=x,y]` (`AXScrollToVisible` for words;
  the scroll bar's AXValue; else the app comes forward and real wheel events go to it, pointer put back) ·
  `POST /type?app=[&into=<label>][&clear=1][&enter=1]` (focus over AX, type, read the field back) ·
  `GET /window?app=&do=list|front|min|restore|full|unfull|left|right|top|bottom|fill|center|move[&screen=]` ·
  `POST /do {"app","steps":[…]}`: go/open/click/type/key/menu/scroll/window/wait plus the checks `see`/`gone` (AX, then
  OCR), a different `app` per step, `optional`. The whole list is checked before step 1; it stops at the first failure
  with a numbered report and at Ollie's stop (`Shot.waitGen`). `/input` also takes `{"scroll":[dx,dy],"at":[x,y]}`.
  **Protected in code, not only in the persona:** `/type` and `/input` never type while a password or code field has the
  keyboard (`Hands.passwordField`: `AXSecureTextField` or its label); `/menu` and `/click` ask the power guard before the Apple
  menu's Sleep/Restart/Shut Down/Lock/Log Out (`powerRefusal`; `/click` could press them unchecked before) and the close rule for
  Close/Quit items and ⌘W/⌘Q in /do; `/do` stops before pay/buy/order/subscribe/transfer and sign-in buttons (`batchStop`),
  so the ask comes first. Test: `Ollie --hands-test` (labels, rules, geometry; presses nothing).
  Verified live Dec 22: a 12-step TextEdit job (open, type, menu, save, scroll to words, window, checks) in 1.6 s; a fixture
  window (password box and code field refused by /type and /input, "Pay now" and "Sign in" stopped in /do, a mini checkbox
  and buttons pressed over AX). Not run live: the wheel fallback and `click` on "x,y" (tests post no real mouse events).
  **Who has the keyboard:** after Ollie was opened or restarted its panel kept the keyboard while the app in front still
  counted as frontmost, so every posted key (/input, /type) went to Ollie and none to the app. `RealInput.giveBackKeyboard`
  hands it over 0.6 s after launch and before every key action (`RealInput.front`); build.sh reopens with `open -g`.
  `RealInput.type` sets its events' modifier flags itself, so a ⌘ shortcut just before can't leak into the typed text.
- **Looking everywhere before "it's not there" (`Seek`, `Sources/Seek.swift`; persona BEFORE YOU SAY IT'S NOT THERE):**
  Dec 18: "hit X on that agent call notification" → `/notify?press=Close&match=agent+call` said "no notification is on
  screen" and the brain told the user (twice) it had slid away. It was a pill drawn by another app's own floating window
  ("agent call ✕ Take notes", top right), not a Notification Center banner; the user had to make it screenshot, and a
  click at the ✕ (1380,65) worked. `GET /find?find=<words>[&app=…][&close=1]` (`Seek.search`) checks, in order: the
  named app's AX tree, Notification Center's banners, every other app's on-screen windows over AX (pills and panels; AX
  turned on for Electron), the front app's menu bar and every app's status items (`AXExtrasMenuBar`), and the words on
  every display (Vision, Ollie's windows left out; exact via `Pointer.locate`, else word by word with OCR slips allowed),
  and always saves a gridded screenshot + a zoomed crop (around the hit, else the top-right corner) for the brain to Read.
  No hit → "not found yet … that is NOT proof it isn't there", the list of places checked and the two image paths. No
  `find` = the floating banners/pills near the top with their text (`floatersReport`). **Close buttons**
  (`closeButton`): a close/dismiss/× button (or `AXCloseButton` of a small window) in the hit's AX window, else an ✕ read
  as text next to it, else an ✕ found as a *shape* (`xShape`: light or dark strokes 4–24 pt, both diagonals covered,
  not inside a text line; text recognition never reads an ✕ inside a round button), else a small unlabeled button beside
  it. On the incident's screenshot it finds the ✕ at the spot that worked, and nothing on the shot without the pill
  (`Ollie --seek-test <png>`). **Click ladder** (`Seek.press`): Accessibility press → real mouse → keyboard (focus +
  Space/Return, or Escape for a close when its app is in front), each checked by looking again (`before`/`changed`: a
  capture around the spot without Ollie or Cua's cursor, the element gone or moved; a close only counts once the words
  are gone from that spot, re-read). `/click` uses the same three routes for its own hits (keyboard added after the
  mouse), checks the spot as well as the window, and when the label isn't in the named app (or `app=screen`) runs
  `Seek.search` and clicks what it finds there; `at=x,y` with no app clicks whoever owns that spot. `/notify?press=` falls
  back the same way: a banner whose AX action didn't make it leave, or no Notification Center match → Seek, the close
  button by looking, the ladder, gone-check; `/notify` alone also lists other apps' floating pills. `/shot` gained
  `&around=x,y[&r=160]` and `&find=<words>` (zoomed crops); `/input` takes `"verify":true` (the last click's spot is
  looked at again). Not run live yet: a real pill closed through `/notify` (tests post no real mouse events).
- **Answers on screen (`Pointer`, in `Sources/Pointer.swift`):** questions about what the user is looking at ("summarize
  this article", "what does this email want", "where do I click") are answered right next to it. `POST /point` JSON
  `{app, title, text, items, highlight:[…], circle:[…], underline:[…], box:[…], arrow:[…], marks:[{find, kind, label, color,
  all}], seconds, at}`. Ollie finds the `find` words itself: it captures what's visible in the window's area (ScreenCaptureKit,
  display filter minus Ollie's windows, so full-screen apps work) and runs Vision text recognition (`.accurate`, ~0.5–0.8 s);
  `locate` matches case/punctuation/line-break-insensitively, word-start only, falling back to the first/last 6 words of a long
  phrase. Marks: yellow marker highlight (sweeps in), red circle/box (draw on), underline, arrow with an optional dark label tag;
  full-screen click-through window. The note is a plain dark box (300 pt, narrower down to 220 to fit beside the window), placed
  right/left of the window, else inside it in the first corner that covers no mark (`place`); next to the mark when there's one
  short note about one thing. It closes after reading time (4 s + words/3, 7–90 s; held while the mouse is on it), on a click,
  Esc, or switching apps; scrolling fades the marks. The reply lists what was marked and "not found on screen" phrases.
  Persona: ANSWERS ON SCREEN (read it, one /point call, speak only the headline). Needs **Screen Recording** for marks.
- **Seeing and tracking (`Tracker`, in `Sources/Tracker.swift`):** the agent can watch a window live (Photo Booth for the
  camera, or any app, or `app=screen` for the whole display) and draw things that follow the user. ScreenCaptureKit captures
  only that window (so Ollie's overlay isn't in the picture) at up to 30 fps, ≤1280 px; Apple Vision finds hands (21 joints,
  finger count from joint distances, steadied as the mode of the last 5 frames), faces (landmarks, tilt from the eyes) and bodies.
  Points are eased between frames, mapped from the window to the overlay's screen, and pushed into the drawing page as
  `window.ollie` (`__ollieTrack(json)`; runtime `ScreenShow.trackRuntime`, with `ollie.onFrame`, `ollie.canvas()`, `ollie.clear`,
  `ollie.path`). `POST /track?app=Photo%20Booth&seconds=60` with an HTML body starts it (default 60 s, 0 = until cleared); `/draw`,
  `/clear` or the drawing timing out stops it. `GET /look?app=…` is a one-off screenshot + Vision (adds `summary` and
  `labels`, `pid`, `window_id`) for questions like "how many fingers"; for "what am I holding" the persona has the agent
  view the window's image itself with cua-driver `get_window_state` (`include_accessibility_tree:false`). Tracking runs ~25–30 fps. Left/right on faces are as seen on screen (Photo Booth mirrors).
  Needs **Screen Recording** for Ollie; without it both endpoints return an error and macOS is asked.
- **Eyes (`Eyes` in `Sources/Eyes.swift`, recognizer in `Sources/Gestures.swift`):** camera hand gestures. Triple-tap the
  talk key (3 taps < 0.3 s each, within 1.2 s; `AppDelegate.fnUp`), say "eyes on"/"eyes off" ("sight on/off"), menu → Eyes, or
  `GET /eyes?on=1|0` on 127.0.0.1:8180. `Eyes` is the camera (AVCaptureSession, 640x480, not mirrored; x is flipped in code so
  +x is the user's right), Vision hand pose on every frame (up to 2 hands: it stays with the one it was following, else the
  bigger; ~30 fps, Vision ~6 ms, camera ~60 ms behind) and what each gesture does. Each frame becomes a `HandFrame` (21 joints
  in frame heights) and goes to `GestureEngine`, which has no camera in it, so the same code runs live, over the onboarding's
  recording and in the self-test. The user's rule: precision first, it must never "go crazy and open stuff". So every
  gesture needs a deliberate start, nothing counts in a hand's first 0.4 s in view or at the picture's edge, and after any
  gesture there's a short quiet time:
  - 🤌→🖐 **throw** (the user asked for this one): all five fingertips together ("bud" shape, held ≥ 0.12 s), then the hand
    bursts open (fingertip spread ≥ learned `burstSpread` within `burstSecs`, an open-hand frame among them, and bigger in
    view if the recorded throws all came toward the camera) → opens Google Chrome (`open -a`). A fist opening or fingertips
    drifting apart slowly isn't it.
  - ✋ **swipe**: open hand standing still (`rest`), one fast stroke along an axis (travel and top speed learned), then a
    real stop (slow for ≥ 0.06 s, still out there, still open, still in view). So a hand coming into view, dropping away,
    pulled off to the side, drifting or waving fires nothing (those were the old misfires). Sideways → next/previous window,
    ordered left to right (AX raise + frontmost), or ⌃→/⌃← (next desktop) when the front window is full screen or the only
    one. Up/down (or a pointing fingertip flick) → ↓/↑ on YouTube Shorts / TikTok / Reels (URL from AppleScript, so macOS
    asks once to let Ollie control the browser), else a page-ish scroll. A stroke back within 1 s is the hand returning.
  - 🤏 **pinch** (learned pinch shape + thumb–index within `pinchTouch`, 0.12 s): let go without moving = `toggleComments`
    (runs `commentsJS` in the front YouTube tab via Chrome `execute javascript` / Safari `do JavaScript`; needs the browser's
    "Allow JavaScript from Apple Events", else Ollie says so in the chat); hold and move the hand up/down = volume, one
    media-key press per 0.04 frame heights (0.07 before the first).
    Dec 18: the pinch tries Accessibility first (`commentsAX`: presses the comments button nearest the middle on
    Shorts, or scrolls the Comments heading into view); the JavaScript route only when nothing is found (that setting is
    off on this Mac).
  - 🤘 **rock on** held 0.35 s → play/pause (media key). 👍 is learned but does nothing (it used to open Chrome).
  - ✊ **close everything**: a fist close to the camera (wrist→knuckle ≥ learned `fistSize`), held still (drift < 0.1) for
    1 s with ≥ 80% clear-fist frames → quit every regular app with an on-screen window (`terminate`, so unsaved work still
    prompts; Finder hidden). The notch shows "Keep holding… ●●○○○", or "Closer to the camera".
  - 🫰 **snap** (thumb + middle together for 2+ frames, index apart, then within 0.3 s apart with the middle tip dropped
    toward the wrist) → eyes off. There is no air pointer: the hand never moves the mouse.
  - ☝️👁 **eye flick** (the user's own move, from their video `Documents/Ollie/recordings/screen-1216-134753.mp4`): index
    finger pointing sideways at the eye (−10…−45° from level, the other fingers curled and hanging down), then it snaps up
    about its knuckle to +40…+70° in 2–4 frames, holds a moment, drifts back. `GestureEngine.eyeFlicked`: a frame from the
    last 0.35 s with the fingertip by the face (Vision face box, `HandFrame.face`; Eyes runs `VNDetectFaceRectanglesRequest`
    with the hand request) and the finger ≤ 10°, and now the angle from *that frame's knuckle* to the current fingertip is
    ≥ 35°, rose ≥ 45°, is ≥ 45° above the middle/ring fingers, and the tip is 0.6–1.5 finger lengths from that knuckle
    (motion blur misplaces the knuckle in fast snaps; the tip stays sharp). Re-arms once the finger is back ≤ 15°. Near the
    face the plain fingertip flick and the pinch stand down (the resting hand can look like a pinch). A hand whose wrist is
    out of view is kept (`wristGuessed`) for the eye flick only. → `Eyes.nextPost`: on x.com/twitter.com X's own `j` (next
    post), or a scroll if a text box has the keyboard; on Shorts/TikTok/Reels ↓; elsewhere nothing (said once in the chat).
    Test on real footage: `Ollie --eyes-video <mp4> [--expect N]` (same Vision + engine path as the camera); the user's
    video gives 7 of 7, nothing else, full frame and cropped to 16:9.
  - **X mode** (say "x mode" / "ex mode" / "X-mode on" / "twitter mode", menu → X Mode, or `GET /eyes?x=1|0`;
    `Ollie.xModeSaid`, `Ollie.setXMode`, `Eyes.setXMode`): eyes on with the eye flick as the *only* gesture
    (`GestureEngine.onlyEyeFlick`: nothing else is even looked for, and `Eyes.run` drops anything else; the snap is off
    too). Needs no onboarding (a blank `HandModel` if none was taught; leaving X mode loads the learned one, or starts the
    onboarding). Idle timeout 10 min instead of 3. The notch line starts with "𝕏". "x mode off" / "exit x mode" or
    "eyes on" → every gesture again; "eyes off" or triple-tap Fn → eyes off. `--eyes-video … --x-mode` replays in X mode.
  Shapes are learned, not rule-based: `HandModel` (gestures.json in the working dir, `currentVersion` 3; an older file is
  ignored) holds the user's own samples; a frame's 21 joints, relative to the wrist in palm lengths and turned palm-up
  (using the knuckle row when the hand points at the camera), go to a 7-nearest-neighbour vote (≥ 4 votes and nearer than
  that shape's own reject distance, else "other"), tried mirrored too so the other hand works. Steady shape = 3 of the last
  4 frames. With no current model, turning eyes on starts the onboarding (`GestureTrainer`, ~2 min, window `EyesCoach`
  showing the tracked hand skeleton, a bar or a dot per rep, plus voice): eight held shapes (open, close-up fist, point,
  pinch, fingertips together, rock, thumbs up, snap-ready; counted in seconds the hand was actually seen), then real moves
  counted live (4 sideways swipes, 4 up/down, 5 throws, 3 snaps), then 10 s of "just be normal". Every frame is kept
  (gestures-recording.json). `GestureFit.fit` then studies it: samples (minus frames that don't look like their own shape;
  plus mid-swipe open hands, the frames right before/after each throw, and the "normal" frames as "other"), thresholds from
  the user's own swipes/throws/snaps/fist/pinch, then it replays the whole recording through the engine and makes any
  gesture that fired where it wasn't asked for stricter (`Tuning.strict`, ×1.15 a round) as long as the real ones are still
  caught. The log has all of it ("eyes: throws 5: …", "by accident: … → pinch stricter"), a card + one spoken line report it.
  Re-learn: "calibrate eyes" / "redo gestures", menu, or `GET /eyes?calibrate=1`. "Practice gestures" (`?practice=1`,
  menu): for 30 s gestures are only named in the notch line, nothing runs. A soft "Pop" plays when a gesture lands.
  The notch line shows "👁" + what it sees ("✋ Ready to swipe", "🤌 Now throw it"). Turns itself off after 3 min with no
  hand. Needs **Camera** and Accessibility (to post key events).
  Test without a camera: `Ollie --eyes-selftest` (`Sources/GestureTest.swift`; add `-v` for a trace): a made-up hand does the
  onboarding at 30/18/24 fps and with shaky joints, then clips check each gesture fires once and ordinary movement fires
  nothing. Run it after any change to Gestures.swift. `Ollie --eyes-fit` re-learns from the saved recording (after the
  recognizer changed); `Ollie --eyes-coach-sheet out.png` renders the onboarding window.
- **Become Ollie (`BecomeOllie`, in `Sources/BecomeOllie.swift`):** double-tap the talk key (2 taps < 0.3 s each, the second
  within 0.45 s of the first; it waits 0.45 s so a third tap still means Eyes; `AppDelegate.fnUp`), say "become Ollie" (also
  "box mode", "Ollie cursor"), menu → Become Ollie, or `GET /become?on=1|0` on 127.0.0.1:8180, and the user's own cursor turns into Ollie's orb (`OrbCursorHead` +
  `OllieTag`, shared with `OrbCursor`). A full-screen overlay per screen (level mainMenu+2, under the notch panel) takes the mouse;
  Ollie activates itself so the system cursor can be hidden and Esc heard. Drag a box → it's captured with ScreenCaptureKit
  (Ollie's own windows excluded, ≤1600 px, saved in `boxes/` in the working dir, newest 20 kept) and handed to `Ollie.boxed`.
  Holding Fn (or pressing it within 1.3 s) attaches what you say; typed text works too; otherwise Ollie asks "what's this?"
  by itself. `AgentBridge.send(_:image:)` puts the PNG in front of a "[BOX] …" text (rect + file path); the persona's BOXES section
  lets that reply run to 30 words, shown in a bubble next to the box (`BecomeOllie.answer`). Esc, right-click, switching apps,
  double-tap again, or "become me" / "back to normal" / "stop being Ollie" leaves. Needs **Screen Recording**.
- **Whisper mode (`WhisperMode`, in `Sources/WhisperMode.swift`):** voice typing only, like a dictation app. Say "whisper
  mode" (also "voice typing mode", "dictation mode"), menu → Whisper Mode, or `GET /whisper?on=1|0` on 127.0.0.1:8180. While
  on, every hold of the talk key is transcribed (Whisper, Apple's recognizer if Whisper is off) and pasted where the keyboard
  is in the front app (clipboard put back after); no brain, no reply, no tick. It's the first check in `Ollie.command`, so
  everything said is typed except "whisper mode off" / "exit whisper mode" / "Ollie mode" / "normal mode". Over Accessibility
  it reads the character before the cursor: a space is added when continuing text, and the first word is lowercased
  mid-sentence. The notch line shows "Whisper mode · hold Fn to type" or "✎ <last typed>" (the idle buddy stays away).
  Saved as `ollie.whisperMode`. `/whisper?type=<words>` types as if said (it pastes into the front app: careful testing).
- **Side chat (`SideChat`, in `Sources/SideChat.swift`):** say "sidechat" (also "side chat", "chat window", "open side chat";
  matched in `Ollie.command` via `SideChat.match`, a leading "hey"/"Ollie" is dropped), menu → Side Chat, or
  `GET /sidechat?on=1|0` on 127.0.0.1:8180, and a small plain chat window (340×460, solid dark box, no theme/gradients/glow)
  pops up at the top right of the screen. It shows the same conversation as the notch (`Ollie.items`: your messages, Ollie's
  replies, step lines), a status line (listening / thinking / the current step), and a type box; typed text goes through
  `Ollie.typed` → `command`, so it works like speaking. A stop button shows while Ollie works. Floating, on every desktop,
  non-activating, movable by its background, resizable; its frame is saved (`OllieSideChat`). Esc, the × or "close sidechat" hides it.
- **Reporter mode (`Reporter`, in `Sources/Reporter.swift`):** say "reporter mode" (also "go live", "news mode"; `Reporter.match`
  in `Ollie.command`), menu → Reporter Mode, or `GET /reporter?on=1|0` on 127.0.0.1:8180, and a big 16:9 window (titled, resizable,
  can go full screen) shows the camera mirrored (`AVCaptureVideoPreviewLayer`, aspect fill) with a plain overlay (`ReporterOverlay`):
  a LIVE bug + timer, **live captions** of everything said (hands-free, no Fn), **tags** on things in view, and **graphics** of what
  you talk about on the right. Captions: its own `AVCaptureSession` with the mic (`AVCaptureAudioDataOutput` → on-device
  `SFSpeechAudioBufferRecognitionRequest`, punctuation on), a new segment after every 1.1 s pause (and every 50 s of quiet), so it
  runs indefinitely; two lines, fade after 3.5 s. Fn speech to Ollie (`pttActive`) and Ollie's own voice (`ollieSpeaking`, set from
  `io.onSpeakingChanged`, plus a 1.2 s tail) are dropped, not captioned. Tags: Vision 4×/s (faces, objectness saliency → each box
  classified with `VNClassifyImageRequest` on its region, vague labels like "indoor"/"people" skipped, heads skipped; animals),
  matched frame to frame by overlap, shown after 2 frames. Graphics: each finished segment (or every 14 words of a long run) goes to
  `ReporterBrain`, a warm `claude -p --model haiku --tools ""` stream-json process (reply read from the assistant event; restarted
  every 40 asks; Ollie Local uses `LocalBridge.complete`), which answers `{"g": null}` or one of photo (Wikipedia search → lead
  image + description), map (CLGeocoder + MKMapSnapshotter, dark, red dot), stat (big number), list, stock (`Stocks.resolve/fetch`,
  1D sparkline), name (lower third: "I'm Raul, reporting live"), label ("this is my new camera" → "New camera" pinned on the biggest
  non-head thing in view, else under the face, 20 s). One graphic at a time (10 s, stat 7 s); topics already shown aren't repeated.
  ~0.7–2 s per ask (longer when queued); maps take ~3 s. Said to Ollie while on: "labels off/on", "captions off/on", "clear
  graphics". "That's a wrap" / "exit reporter mode" (on camera or to Ollie), Esc or the window's × ends it. Turning it on turns Eyes
  off (same camera). Needs Camera, Microphone, Speech Recognition. Test without talking:
  `curl '127.0.0.1:8180/reporter' --get --data-urlencode 'say=The Eiffel Tower is 330 meters tall'`.
- **Stocks (`Stocks`, `StockCard`, in `Sources/Stocks.swift`):** live prices and a chart in small plain windows (340×250,
  solid dark box, green/red only for up/down), one per stock, crypto, ETF or index, stacked top-right (then a column to the left;
  up to 6). Say "Apple stock", "Apple, Tesla and Nvidia stock", "add Microsoft stock" / "also bitcoin stock" (keeps the open ones),
  "stock price of Tesla this year", "how's the Dow doing": `Stocks.spoken` parses it in `Ollie.command` (no model turn; anything with
  buy/sell/trade/invest/should goes to the agent) and Ollie says the moves ("Apple down 1.1% and Tesla up 1.4%."); if nothing is
  found, the agent gets it. The agent uses `GET 127.0.0.1:8180/stock?q=apple,tesla&range=1d|5d|1mo|6mo|1y|5y` (`&add=1` keeps the
  open windows; a new call replaces them; `?close=1` closes all; no q = summary of what's open), persona STOCKS section (prices
  only, never buy/sell advice). Data: Yahoo Finance's public `v8/finance/chart` and `v1/finance/search` (no key); names resolve via
  search (exact ticker, then a US listing), plus `Stocks.aliases` for indexes and names search gets wrong (S&P 500, Dow, Nasdaq,
  Johnson & Johnson, Berkshire, Google); "brk.b" goes straight to BRK-B. Each window refreshes every 15 s while its market is open
  (60 s otherwise), has 1D 5D 1M 6M 1Y 5Y buttons, a dotted previous-close line on 1D (which spans the whole session), and
  shows the price and time under the mouse. Esc or × closes one; "close stocks" closes all. Menu → Stocks.
- **YouTube in one call (`YouTube`, `Sources/YouTube.swift`; persona MUSIC AND VIDEOS):** added Dec 18 (history.jsonl: ~30
  "play X on YouTube" asks at 4–21 s, several left on the search page or "can't confirm it's playing"). `GET /youtube?q=<words>`
  fetches YouTube's results page (no key; `videoRenderer`s from `ytInitialData`, ~0.7 s), takes the first video (`n=2`…; "6 hour"
  in q = the one closest to 6 h; `list=1` only lists; `id=` a video id/URL), opens it in Safari reusing a YouTube tab (Chrome with
  `browser=chrome`), then checks the player over AX: "Pause (k)" = playing, a paused "Play (k)" is pressed once (AXPress, no
  mouse); `bg=1` hides Safari once it plays, `full=1` full screen. The reply lists what plays, the player state and the next 5
  results. Spoken, no model (`YouTube.spoken`, a `Quick.Action`, checked in `Ollie.command` right before `Quick.match`): only a
  bare "play <x> on YouTube" / "play some <x> music" / "play a video about <x>" (+ "in the background", "full screen", "in
  Chrome"); "and/then", pointing words ("play that again", "the video"), Spotify/Apple Music go to the brain. Replays 7 of the
  history's asks (65 s of model time). Test: `Ollie --youtube-test [--online]` (23 phrasings, picks, one real search). Not run
  live (needs a rebuild): opening a video and the player check on a real YouTube page.
  **Ads** (Dec 18 full audit: "skip the ad, skip the ad" took 29 s and ended with the tab closed; `/click` looked for "Skip
  Ad", YouTube's button says "Skip"): when the player check sees an ad, a background `skipAd` presses Skip over AX the
  moment it shows (45 s at most) and checks the ad went. `GET /youtube?skip=1[&browser=chrome][&wait=20]` does it on
  demand; spoken "skip the ad" / "skip ads" / "skip this commercial" (Whisper's "skip the R") is a `Quick.Action`, also
  beside a running task (`YouTube.isSkipAd`). Persona MUSIC AND VIDEOS: never close the tab to get rid of an ad.
- **Page reader (`PageReader`, `Sources/PageReader.swift`):** a browser tab's words in one call, for the school portal, Gmail and
  "summarize this page" (history: "what homework I have" 112 s / 30 steps, "my grades" 152 s / 29 steps, both with no reply,
  "the GitHub code in my email" 20–92 s: all screenshots + clicks). `GET /page?app=Safari|Chrome[&url=…][&reuse=<prefix>]
  [&front=1][&wait=12][&settle=1.4][&find=words][&codes=1][&links=1][&max=6000]`: with `url`, a tab on the same site (or
  `reuse` prefix) is pointed at it, else a new tab, not brought forward unless `front=1`; then it waits until the text holds
  still. Safari's text from its AppleScript `text of tab`; Chrome's from the page's AX tree (static text, fields, image alts;
  Chrome has no text command and its Apple Events JavaScript is off). `links=1` = label → URL from AX, `find=` keeps matching
  lines ±1, `codes=1` lists one-time codes (4–8 digits, "077 431", "K7Q-2M9") on or after a line about a code (years, money
  skipped), and "signed-in: looks like a sign-in page" tells the brain to stop. Persona: WHAT'S ON MY SCREEN, REPORTS (Gmail,
  codes; the portal's assignment-center/schedule/progress URLs are owner-only lines with "yourschool."). Test: `Ollie
  --page-test` (helpers). Verified read-only from a scratch build: Safari's AX text 2.2k chars in 0.08 s, links with URLs.
  Not run live: Chrome reads, opening a URL, the portal and Gmail pages.
- **Portfolio (E*TRADE, `Resources/etrade_page.py`, persona PORTFOLIO (E*TRADE), owner only):** "how much did I make
  today", "what's my portfolio at", "how are my stocks doing", "am I up": the brain runs `etrade_page.py --fresh 10 --open`
  (one Bash call, ~2.7 s for the whole ask) and answers from the page: Day's Gain, Total Assets / Net Account Value. Raul
  signs in to E*TRADE in Safari himself; Ollie never signs in, never touches the log-on fields or saved passwords, never
  presses Trade/Buy/Sell/Transfer/Log Off, gives no advice, and never writes the numbers to memory.md (the Learner prompt
  says so too). The script reads E*TRADE tabs through Safari's own AppleScript `text of tab` (no page JavaScript, no
  clicks), prints `STATE: signed-in | signed-out | not-loaded | unknown | no-tab | safari-closed | error`, URL, AS OF (the
  page's own "Refresh …" time) and the text. `--fresh N` reloads the tab (Safari reload) when that time is over N minutes old
  while the market is open; `--open`: no tab → `open -g` us.etrade.com/home and read that (a live session lands on his
  accounts; Raul closes tabs a lot, and the first version wrongly said "sign in" then); a log-on/public page (no "Log Off",
  URL not under `/etx/`) is brought forward for him. `--show` makes an unloaded tab current, `--all` prints every tab,
  `--test` checks the guesses. Positions beyond the Complete View's top movers: the brain clicks the page's own "View full
  portfolio" link and reads again. `Stocks.isPortfolioAsk` keeps these asks away from the stock-window fast path ("how are
  my stocks doing" used to look up a ticker "are my"); `Ollie --quick-test` checks it. "Pull up E*TRADE" is a Quick site
  (owner only). On other Macs `forOthers` drops the whole section. Verified Dec 18 via `/ask` on Raul's signed-in Complete
  View (two accounts): day's gain and total spoken, also with the tab closed first.
- **Projects and the Mac (persona PROJECTS AND THIS MAC, owner only):** "what's going on with Vega", "catch me up on my
  projects", "what's running on my Mac", battery/disk/slow → one Bash call, `/usr/bin/python3 ~/options-trading-bot/deploy/status.py`
  (lives in the Vega repo; ~2 s; rewrites and prints the git-ignored `STATUS.md`: Vega's state from its public /state, every
  project with a Claude chat in the last 3 days with its commits and uncommitted work, the Mac's front/open apps, battery,
  load, memory, disk, heavy processes, Claude Code processes by project). The LaunchAgent `com.vega.status` refreshes it
  every 10 minutes (fallback when the script fails). Read-only. In the persona (not only memory.md) since Dec 18 so the
  Learner's rewrites can't drop it; the Learner prompt says it needs no memory line. `forOthers` drops the section and any
  `options-trading-bot/` line. Verified Dec 18 via `/ask`: "what's going on with Vega and how's my battery?" → the script, one reply.
- **Daily X journal (`Journal`, `CameraBox`, in `Sources/Journal.swift`; persona DAILY JOURNAL):** Raul's plan (Dec 18):
  an X account for him + Ollie, a video journal each day. "Start my journal" → `GET /journal?start=1`: Raul cut out of his
  camera bottom right of the target screen (`CameraBox`, same 256×192 spot as the old box: Dec 19 he asked for only him,
  no background, no frame. `PersonCutout`: an `AVCaptureVideoDataOutput` at 640×480 → `VNGeneratePersonSegmentationRequest`
  (balanced, a `VNSequenceRequestHandler` for a steady mask) → CIBlendWithMask over clear, mirrored, set as a layer's
  contents on a transparent floating, non-activating, draggable panel with no shadow; nothing drawn until the first mask,
  so the room never flashes; "● 0:42 / 2:15" tag lower left; clicks on the empty parts go through) and the screen recorded with the Mac's sound + the mic
  (`ScreenRecorder.start(…, mic: true)` = `captureMicrophone`, mixed into one AAC track) to
  `~/Documents/Ollie/journal/journal-<date>.mp4`. Stops itself at 2:15 (X's free-account limit is 2:20; `long=1` → 10 min)
  and says "Say post it". `?stop=1` → file, journal day number, Whisper transcript of the recording (prompt echoes
  dropped); the brain writes "Day N: …" and posts with `/post … draft=1` until memory.md says Raul OK'd posting without
  a draft. `?remind=HH:MM|off` = a daily "Journal time!" (checked every 30 s, once a day, skipped on days with a journal;
  `ollie.journalTime`, `ollie.journalDays`, `ollie.journalReminded`). `sysaudio=0` records the mic only. Verified Dec 18:
  box on screen during recording, mic track present with the Mac's sound off, stop + transcript in < 1 s for 9 s.
  Not run yet: posting (x.com doesn't load in Safari), a 2:15 auto-stop, the reminder firing. Raul makes the X account and
  [Dec 18 full audit] Files are `journal-<date>-HHmmss[-n].mp4` (two journals started the same minute overwrote each
  other). `?stop=1` cuts the long pauses itself (`trimSilences`, the user's ask: loudness in 50 ms windows, quiet = < 3×
  the recording's own 20th-percentile floor and < 0.02; quiet runs > 1.2 s shrink to 0.5 s, start/end to 0.3 s;
  AVMutableComposition + export; the uncut file goes to `journal/raw/`; `trim=0` skips). A 30 s test journal came out
  22 s in ~0.2 s, decoding cleanly. Stopping never drafts a post any more ("take it off" drafted one he didn't want);
  only "post it" does. `Ollie --journal-trim <mp4>` cuts a copy.
  signs in himself; the 3D profile picture isn't built.
  **Highlights before every post** (Dec 19, his ask: "only interesting and cool stuff"): `/journal?highlights=1[&file=]`
  (default: the newest journal that isn't an edit) times the journal with Whisper (`verbose_json`, `no_timestamps=false`;
  the server runs with `-nt`, the request overrides it) and lists its lines numbered with times; a line that didn't end
  a sentence gets the next one joined on. The brain picks (persona DAILY JOURNAL: keep demos working, wins, funny bits,
  the opening line; drop retries, mistakes, filler, waiting) and calls `/journal?keep=1-3,6,9-12` → `journal-…-highlights.mp4`
  next to it (0.2 s before / 0.3 s after each line, lines < 1 s apart stay joined, ≥ 4 s kept; `Journal.export` is shared
  with `trimSilences`). `/post` refuses a journal-folder file that isn't `-highlights` unless `full=1`
  (`Journal.needsHighlights`). Verified Dec 19 on a copy of the 2:15 journal: 56 lines in 2.4 s, a pick of 5 stretches →
  0:58, speech unclipped, frames to the end (afconvert/afinfo read only the first piece of a cut file: check with
  AVFoundation). `/journal?preview=N` shows the cut-out alone (nothing recorded). `Ollie --journal-cutout <image|video>
  <out.png>` runs the cut-out on one picture (a frame of his eye-flick video: 19% kept, him only). Live preview
  verified Dec 19; not yet seen in a real recording or a real post.
- **Daily welcome (`Welcome`, in `Sources/Welcome.swift`):** the first time Ollie opens each day (launch, or the Mac waking /
  unlocking on a new day; `ollie.welcomeDay`), a full-screen transparent window (level floating, under the notch panel)
  shows a centered HUD card: the user's 3D head in grey, spinning, with "USER" over it, then today's to-do list (the
  "To do" note, read with osascript; Notes is quit again if it wasn't open), then Ollie says "Let me know when you're
  ready." and listens hands-free (like Claude mode: send after a 1.1 s pause, retries every 8 s for about a minute; Fn works
  too). Anything with "ready" (or go/yes/okay/let's go) closes it (`Welcome.handle`, called early in `Ollie.command`);
  anything else closes it and goes on to Ollie as usual. Esc/Return or the READY button close it too. Menu → Show Welcome
  Screen, or `GET /welcome` (`?close=1` closes) on 127.0.0.1:8180. The page is `Resources/avatar/welcome.html`, copied into the
  bundle and served by `ScreenServer` at `/avatar/…` (code from the bundle, then the head data from
  `~/Library/Application Support/Ollie/avatar`). JS API: `welcome.start({items})`, `speaking(on)` (mouth moves while Ollie
  talks), `listening(on)`, `heard(text)`, `outro()`; it posts `loaded` / `shown` / `ready` to the `welcome` message handler.
  No head data → no welcome.
- **3D head (`Resources/avatar/`):** made once from a photo by `make_head.py` (MediaPipe face landmarker + selfie
  segmentation, run in its own Python 3.12 venv): `face.png` (cleaned, background cut out) and `mesh.json` (478-point face
  mesh with depth + a relief grid for hair/neck) go in `~/Library/Application Support/Ollie/avatar` (the photo stays out of
  git). `head.js` builds it in three.js (`lib/three.module.min.js`, r170) with a small rig: jaw, lip width/round, upper lip,
  smile, blinks, wide eyes, brows, gaze (iris UVs slide), head turn; a dark mouth interior with teeth drawn first shows
  only through the mouth opening; positions are pre-scaled so the front view matches the photo. `createAnimator` adds blinks,
  saccades, drift and nods; `speechFeatures` turns audio into mouth shapes (loudness → jaw, brightness → wide/round).
  `index.html` is a talking-head page (photo texture, follows the mouse, Kokoro voices, mic lip-sync, expressions):
  `python3 Resources/avatar/server.py` → http://127.0.0.1:8790 (proxies /tts and /voices to Kokoro).
- **To-do list:** lives in the Apple Notes note named "To do" (a bulleted list). The persona reads it with
  `osascript -l JavaScript` and, for "what do I have today", shows it as a card titled "Today". Adding a task inserts a
  new `<li>` before the last `</ul>` of the note's body. The first time, macOS asks to let Ollie control Notes.
- **Run what a Claude chat says:** "read this Claude chat and set it up" → the agent runs
  `Resources/claude_chat.py` (copied into the bundle; `--list`, or title words to pick a chat; default = most recently active,
  skipping Ollie's own sessions). It prints the chat's cwd, latest reply and the shell commands from its code blocks, in order.
  The persona (CLAUDE CHATS section) shows them on a "Setting up" card, runs them with Bash in that folder, fixes an obvious
  failure once, and sends servers / sudo / logins / interactive commands to Terminal (`do script`). Placeholders aren't invented.
- **Claude jobs (`ClaudeJobs`, in `Sources/ClaudeJobs.swift`):** how Ollie's agent hands work to the Claude desktop app's
  Code tab without clicking around. `POST 127.0.0.1:8180/claude/send?project=…&chat=new|current|recent|<title words>&file=<path>…`
  with the prompt as the body (or JSON `{text, project, chat, files, model, effort}`): opens Claude, picks the project (fuzzy)
  and chat, sets model/effort if asked, appends the file paths to the prompt (Claude reads them itself), pastes and sends, and
  starts a job. Defaults: no project = the chat open on screen; `chat=new` with no project = a "No folder" chat. Each job
  follows its transcript (`ClaudeWatcher`) in the background, even with Claude mode off, and Ollie speaks up when it finishes
  ("Claude's done. <first sentence>", plus the done ring), once Ollie isn't busy with you (`whenFree`). When Claude asks
  something (AskUserQuestion, or a reply ending in a question) or a permission card waits (sidebar status "Needs…", or the card
  on screen), Ollie switches Claude mode on for that chat (`ClaudeMode.attach`) and listens. That's for **one answer**: once it's sent
  (or an option / Allow / Deny is pressed) Claude mode leaves and the chat goes on as a job (`answeredJob`), so a new
  question pulls you back in. It also leaves when nothing is said in 8 s, when what you say is all for Ollie, or when you
  speak more than 40 s after the question (`answerWindow`); those words go to Ollie. (It used to stay attached until
  Claude finished without a question, so requests minutes later, "Keep the V going", "Take it off", went to Claude.)
  "Pull up / open / go to Claude" is Ollie's (opening the app), not a message for Claude. `GET /claude/status` (`?full=1` for whole replies) lists jobs and every chat
  with a sidebar status ("Running", "Unread response"); `/claude/projects`, `/claude/model?model=&effort=`,
  `/claude/permission?allow=1|0`. Spoken without Claude mode: "is Claude done?" / "how's Claude doing?" (card + one line),
  and "allow"/"deny" while a job waits on a permission card. The persona's CLAUDE section tells the agent to write Claude a
  full first-person prompt (fixing speech slips, adding what "this" is) and reply "Sent to Claude." without waiting.
  The sidebar's chat status and the open chat's title (first heading in "Primary pane") come from `ClaudeApp.projects()` /
  `currentChat()`; a transcript's title is its last `customTitle` (`ClaudeWatcher.title(of:)`).
  **Claude stays in the background** (it sits full screen on its own desktop, and bringing it forward swiped the user
  over there): `/claude/send` opens Claude only if it isn't running (`ClaudeApp.open(activate: false)`), clicks the
  sidebar over AX, and `ClaudeApp.send` sets the prompt box's AXValue and presses Send over AX (`sendQuietly`; no
  clipboard). The box is focused (AXFocused, nothing comes forward) before the value is set: unfocused, the first set
  never landed (48 of 54 sends logged "didn't land (try 1)", ~3 s lost each; Dec 18, not yet seen live). A box that was swapped out (a new chat still loading) is set again (up to 3 tries). While Claude is mid-turn
  the box has a Stop button and no Send, so Return is posted to Claude's pid only (`keyToPid`: nothing comes forward, the
  front app gets no key) and Claude queues it into the turn. A background send never falls back to bringing Claude forward:
  it fails and the card says so (only Claude mode, `activate: true`, still pastes with Claude in front). Log: `claude app:
  sent in the background` / `sent with Return (Claude was mid-turn)` / `background send failed`. If Claude is the front
  app, the chat that was on screen is put back after sending. Answering a job's question (Claude mode attached via
  `fromJob`) also stays in the background, and "stop Claude" presses the composer's Stop button over AX (`pressStop`).
  Finding a new job's transcript skips Ollie's own brain sessions (`…-Application-Support-Ollie[-Local]`), and a prompt
  under 24 letters must match a whole message: "send hi to Claude" used to match Ollie's own transcript, and Ollie
  announced its own reply as Claude's. Instead, **`ClaudeCard`** (`Sources/ClaudeCard.swift`) shows a small plain dark window at the
  top right: the prompt as sent (a chat bubble, "Show full prompt" when long), project · chat, file chips, and a live
  status (sending → working · time / running <tool> → replied with the start of the reply, needs you, or not sent with
  why). It slides away after reading time (held while hovered) and comes back by itself when Claude replies or asks;
  "Open in Claude" goes to that chat. Project mode sends the same way (no swipe, card per message); plain Claude mode
  still brings Claude forward. `Ollie --claude-card-sheet out.png` renders every state. Verified Dec 16 with Claude
  frontmost: new chats ~2 s, a message into a chat mid-reply (queued, taken when the turn ended), chat put back, reply card.
  The user's own voice test (Claude on its own desktop) went through without swiping.
  **Unreadable Claude (Dec 18 audit):** "Couldn't get it to Claude. The Claude app won't open" (5 tasks, 25-49 s each):
  Claude's window was there but Electron hadn't built its page's accessibility tree (15 nodes); widening it and toggling
  AX didn't help, and the reopen gave the keyboard back after 1.2 s. The brain's own `open -a Claude` fixed it each time.
  Now `ClaudeApp.open`: still unreadable 4 s after the repair (or no window) → Claude comes forward and stays until it
  can be read (24 s at most), then the app that was in front gets the keyboard back. The error tells the brain not to
  retry at once (`ClaudeJobs.openError`). Not run live (needs Claude in that state).
- **Every Claude chat's questions (`ClaudeJobs.scout`, Dec 18):** the user's ask: "whenever a running Claude prompt has a
  question, Ollie has to let me know and I tell it what I want". Before, only chats Ollie sent or was told to watch were
  followed. Every 3 s Ollie looks for transcripts in `~/.claude/projects` written to in the last 90 s that are Claude-app
  chats (entrypoint `claude-desktop`, a `customTitle`; Ollie's own folders skipped) and follows each as an `auto` job.
  Only questions are said: an AskUserQuestion (options card), a permission card, or a reply ending on a question
  ("Claude asks in “Full audit”: Want me to …?"); then Claude mode attaches to that chat for one answer (as for any job),
  so the answer is just said. Not said while that chat is on screen in a frontmost Claude. Finishes are silent. An auto
  job keeps following after a reply (the next turn may ask) until 30 quiet minutes; `handled` keeps a state an earlier
  job passed on from being said again. If the chat can't be put on screen in Claude, the question is said with "Answer it
  in Claude." and Claude mode doesn't attach (a test's "Blue." landed in another chat mid-turn). Menu → Look & Feel →
  "Tell Me When a Claude Chat Asks Something", `/prefs?claudeQuestions=off`. `ClaudeWatcher` now parses a transcript once
  per change (it re-read up to 6 MB every 0.8 s). Verified Dec 18: a made-up chat with a pending AskUserQuestion was said
  ~7 s after it appeared; a real chat's closing question was said.
- **Stopping Claude and taking a message back (`ClaudeControl`, `Sources/ClaudeControl.swift`):** Dec 22, his ask. Spoken with no
  model ("stop Claude", "stop the fern Claude chat", "stop all the Claude chats", "cancel the message I sent Claude", "unsend
  that Claude message", "clear Claude's box"; bigger asks with and/then/… go to the brain; in Claude mode Claude needn't be
  named) and `GET /claude/stop|cancel|clear[?chat=<words>|all][&all=1]`. *Stop* presses the chat's Stop button over AX; no name =
  the open chat if it's running, else the newest one Ollie sent, else the first running one. *Cancel*: a message still
  queued is removed; a turn that began < 3 min ago is stopped; longer work is left alone and says "say stop Claude"; an
  answered message can't be unsent. *Clear* empties the prompt box (the text is kept in Ollie's chat). Claude stays in the
  background and the chat that was open is put back. The empty box's AXValue is its placeholder ("⌘⏎ to queue"), so drafts
  are read with `ClaudeApp.draftText`. The composer's Stop is searched from the prompt box to the "Folder: … Model: …" row
  (`stopButton`; it was the first 8 elements only, and Claude's new "Talk to Claude" and "Dictate" pushed it to 13, so "stop
  Claude" found nothing). A chat that was just stopped isn't followed again until its next turn. Test: `Ollie
  --claude-control-test` (phrases and picking; presses nothing). Verified live Dec 22 on a throwaway chat: a queued message
  removed (1 s), a running chat stopped by name (1.3 s), a just-started message cancelled by stopping it (1.6 s), the empty
  box cleared. Not run live: "stop all" and clearing a real draft. A session testing this must name the chat: no name or
  "all" can stop the session itself.
- **Watching chats you started (`ClaudeJobs.watch`):** "let me know when Claude replies" (handled locally in
  `ClaudeJobs.handle`, no model) or `GET /claude/watch[?chat=current|<title words>]`: with no chat, every sidebar chat whose
  status is Running/Needs…, else the open chat. Each is adopted as a job, so Ollie says "Claude's done. …" when it finishes;
  a chat that already finished answers with its reply instead.
- **Messages (`Resources/messages.py`, copied into the bundle):** reads `~/Library/Messages/chat.db` read-only (text or the
  archived `attributedBody`, tapbacks skipped, names from the Contacts databases): `--hours 24`, `--chat "Mama"`, `--unread`.
  `--follow` keeps running and prints each new incoming text (for watchers).
  Needs **Full Disk Access** for Ollie; without it it prints `error: Full Disk Access…` and the persona reads the Messages
  window instead. `OLLIE_MESSAGES_DB=<file>` points it at a test database.
  Under `--follow` its errors go to stderr (exit 3). Without Full Disk Access, `--chat X` prints the command that opens
  that chat (`open -g "sms:+1…"`) for the window route.
- **Sending texts (`Resources/send_message.py`, copied into the bundle):** the persona's TEXTING section sends every text
  through it: `--to "Jamal" --text "…"` (several `--text`, `--stdin` one per line, `--repeat N`, `--file <png>`, `--dry-run`).
  It resolves the name to a phone number/email (Contacts databases, else the Contacts app over JXA, which only needs
  Automation; group chats by name via chat.db or Messages) and sends to that handle (iMessage, SMS fallback). Sending to a
  bare name made Messages open a dead chat with no number, so with no good match (score < 60) nothing is sent and it prints
  the closest names; ties go to the most recently texted when chat.db is readable, else it lists them.
  Dec 18 audit: relationship words resolve ("my dad" → a card named Papa❤️/Dad…, or whoever the me card's Related
  Names marks as father; mom, bro, sis, grandma, tia…, `RELATIONS`); entries with the same name are one person (Jamie,
  saved with his email and his number, was "several contacts match"); a lone near-miss with the same first letter is
  taken ("Jamayo" → jamal); group chats without Full Disk Access are read from Messages as two lists (the old per-chat
  JXA threw on an unnamed chat, so "Family Chat" was never found). `send_message.py --test` (made-up book + chat.db, 16 cases).
  What the text says (Dec 18): "text my cousin what he tells his AI to set up the iOS app" was sent as a question to
  him ("what do you tell your AI…?") when Raul wanted a ready-made setup prompt written and sent; Raul's "you texted me
  the prompt" was then read as a wrong number. Persona TEXTING now says to work out what the text should say first
  (how-to / steps / a prompt = write it, from how it was really done; ask him only on "ask him …"), and that pushback
  right after a text is about its content unless the user says the person or number is wrong; UNDERSTANDING THE USER
  says the same in general. A confirm-the-recipient step was tried and dropped: the user doesn't want texts confirmed.
- **Ollie on iPhone (`PhoneLink`, `PhoneScreen`, `ios/`):** an iPhone app (SwiftUI, `ios/OlliePhone.xcodeproj`, setup in
  `ios/README.md`) to talk to Ollie from anywhere and watch the Mac's screen live. The link is Tailscale (the user's
  choice): `PhoneLink` listens on the screen server's port + 1 (8181; Ollie Local 8191) on all interfaces but drops any
  connection not from a Tailscale address (100.64.0.0/10, fd7a:115c:a1e0::/48) or this Mac (the Simulator), and every
  request needs `Authorization: Bearer <key>` (256-bit, `phone.json` in the data folder, mode 600; 5 wrong keys a minute
  shut an address out). The key reaches the phone once, by the QR code in menu → iPhone App → Pair iPhone…
  (`ollie://pair?host=<Tailscale IP>&port=&key=&name=`, opened by the iPhone's Camera); Unpair Phones makes a new key.
  Endpoints: `GET /phone/hello`; `POST /phone/ask` (body = 16 kHz WAV, header `X-Ollie-Heard` = the phone's own transcript,
  `X-Ollie-Typed: 1` for typed text): Whisper here transcribes, the phone's text is the fallback, then
  `Ollie.texted(text, files: [], replyTo: "", via: "app")`, so it gets Text Ollie's away mode (quiet on the Mac until Fn / the notch's
  type box; empty replyTo = nothing is texted) and the brain gets "[Said in the Ollie app on your iPhone, not at the Mac: see TEXTED.]" (history `via: phone`). The persona's
  TEXTED section (texts and the app): the answer goes in the reply, not only on a Mac-screen card; never ask the user to
  click on the Mac; phone audio is misheard more, go by what makes sense ("my back" = "my Mac"). Whisper's fixed
  words include Mac, iPhone, Tailscale; `GET /phone/events?after=N&wait=25`
  (long poll: chat lines from `Ollie.items` via Combine, state, busy, current step, the theme's orb colors); `POST
  /phone/stop` (`Ollie.stop`); `POST /phone/tts` (Kokoro WAV in the selected voice; the phone falls back to its own voice);
  `GET/POST /phone/settings` (`PhoneSettings`, `Sources/PhoneSettings.swift`): the brain's model, effort and presets
  (Ollie Local: its Ollama models), the Mac's theme, muted, New chat, and every `Prefs` setting with display names
  (`Prefs.titles`/`choiceName`); POST `{model, effort, preset, theme, muted, newChat, prefs:{key:value}}` applies through
  `Ollie.setBrain` / `Prefs.set` and returns the new state (+ `error`). The phone's Settings → "Ollie on <Mac>" → Model,
  theme and settings (`ios/OlliePhone/MacSettings.swift`) shows them as pickers and toggles, each change sent at once.
  Verified Dec 16 in the Simulator (loads the Mac's values; a toggle reached the Mac's /prefs and back);
  `GET/POST /phone/controls` (`MacControls`, `Sources/MacControls.swift`): the Mac's volume and mute (CoreAudio, default
  output's main volume) and the built-in screen's brightness (private DisplayServices via dlopen; external monitors report
  `null`), as `{volume: 0…100, muted, brightness: 0…100}`. The phone's sliders button (header, and the sideways stage)
  opens `MacControlsView` (`ios/OlliePhone/MacControls.swift`): brightness + volume sliders and mute, sent while dragging,
  one request in flight (newest value waits). Verified Dec 16: a Simulator slider drag moved the Mac's brightness;
  `/phone/controls` set volume (checked with osascript), brightness and mute and put them back;
  `GET /phone/screen?width=1200&fps=8[&display=<id>]` (`PhoneScreen`: one ScreenCaptureKit stream per watched display
  with the cursor, JPEG frames as 4-byte length + bytes on one long response, only when the screen changed, frames
  skipped for a viewer still sending; a display's stream stops when its last viewer leaves). **Several displays**
  (Dec 18, the user's InnoView monitor): `PhoneScreen.displays()` lists them left to right (`{id, name, builtin, main}`;
  the built-in one is "MacBook", others their own name, else "Monitor"), in every `/phone/events` reply as `displays`
  and at `GET /phone/displays`; no id or a gone one = the main display (reply header `X-Ollie-Display` says which).
  Plug/unplug (`didChangeScreenParametersNotification`, settled 0.6 s): the list is re-sent to the phones at once,
  viewers of a gone display are hung up (their reconnect lands on the main one), a resized display restarts. The phone
  shows an All | MacBook | InnoView segmented picker under the screen (only with 2+ displays), a sideways swipe on the
  picture steps left/right, and sideways full screen has a name chip top left (tap = next, cycling through All).
  **All** (`AllScreensView`): every display live side by side at one height (smaller frames, 6 fps), tap one to watch
  just it; one `ScreenFeed` per display (`ScreenFeeds`), so a picture stays up while its size changes. The choice is
  kept by id (`screenDisplay`, -1 = All), so a monitor plugged back in comes back. Verified Dec 18 in the Simulator (picker, swipe, chip) and
  by curl (each display's frames, the fallback); a real unplug wasn't tried. An IOPM assertion keeps the Mac from idle sleep (see Staying reachable).
  The phone: hold the orb (`Orb.swift`, a port of `OrbView`, colors from the Mac's theme) to talk, quick tap = hands-free;
  live text from the phone's recognizer while you talk; Ollie's lines spoken for 15 min after a phone ask; stop button;
  type box; the live screen above the chat. **Landscape** (phone sideways, or tap the preview: `Orientation.go`, which
  turns the app even with rotation lock on and holds until the phone is held that way, `ios/OlliePhone/Orientation.swift`) = the screen fills the phone with the orb, stop and keyboard on the right and a caption at the
  bottom (live words / step / latest reply; `ContentView.stage`), pinch zoom; top-right button = back to portrait.
  Verified Dec 16 in the Simulator: tap → sideways, turning the device, typed asks answered as captions, back to chat. Test:
  `Ollie --phone-test`, curl with the key from phone.json. Verified Dec 16 in the Simulator: spoken asks through the app
  (Whisper 0.2 s, reply shown and spoken, the Mac silent), live screen ~8 fps; then on the user's iPhone over Tailscale
  (screen + spoken asks). **In bed** (Dec 18, `ios/OlliePhone/Bed.swift`, header's bed button, kept on as `inBed`): the
  phone is a remote Fn key. A dark screen with one big orb: press = `POST /phone/talk` (`Ollie.remoteTalkBegin`: Ollie
  hushes, notes whether a task/voice was running), let go = `/phone/ask` with `X-Ollie-Talk: 1` (sent even for a tap;
  the phone waits for the down call first): `remoteTalkUp` stops at once on "stop" from the phone's live words, then
  `remoteTalk` = Fn up's rules (empty press over a task stops it, else `command` via `texted(via: "bed")`: steered into
  a running task, quick paths; history `via: bed`). Answered **out loud on the Mac's speakers**, as Fn (the user's
  wish, Dec 18): a bed ask isn't away mode (`endAway`, `Presence.lastLocal`), and the phone speaks nothing there
  (`MacLink.inBed`). The brain is told "[Said from bed …]" (persona IN BED: can't see the screen, say the answer).
  Answers `{heard, did: sent|stopped|nothing}`. The phone's screen stays awake only while waiting. Verified Dec 18 by curl: idle tap = nothing, quick ask, tap over a task stopped it,
  "Ollie stop" stopped live, "also tell me what day it is" steered into a 20 s step, "what's two plus two" said
  on the Mac ~1 s later; screen seen in the Simulator.
  Not run yet: a real hold on the iPhone (installed Dec 18). **Staying reachable** (Dec 16 audit): the Mac is kept from idle sleep plugged in *or* on battery
  down to 20% (`batteryFloor`; display still sleeps), unless the `keepAwake` setting is off (Dec 18: menu → Look & Feel →
  Keep the Mac Awake for the iPhone, `/prefs?keepAwake=off`, the phone's settings; "let my Mac sleep" turns it off;
  verified: the assertion goes and comes back at once). Closing the lid still sleeps it (no app can stop that; only
  `sudo pmset -a disablesleep 1` or an external display). The listener heals itself: `.failed`/unexpected `.cancelled` →
  rebuilt after 1, 2, 4 … 30 s (`relisten`), every 30 s and 3 s after wake Ollie connects to its own port and rebuilds it
  if nothing answers (`checkListener`). TCP keepalive (15 s idle, 2 × 5 s) drops phones that vanished, so a dead screen
  viewer no longer lingers ("2 watching" with one phone). `LoginItem` (SMAppService.mainApp; menu → iPhone App → Open
  Ollie at Login, `ollie.openAtLogin`, on for Ollie, off for Ollie Local) so a restart doesn't leave Ollie closed, and
  `Watchdog` (a `/bin/sh` child) reopens Ollie after a crash: only if a new `<exe>-*.ips` crash report appeared, Ollie had
  run ≥ 90 s, and it isn't already back (a quit, a rebuild or a shutdown leave no report). The phone app retries on its
  own (backoff ≤ 10 s). Gotchas: the App Store Tailscale's 100.x address isn't on any interface, so `tailscaleIP()` asks
  its CLI (`Tailscale.app/Contents/MacOS/Tailscale ip -4`); the Mac can't reach its own Tailscale address (a curl from the
  Mac to 100.x times out; test from the phone); the app's ATS must have only `NSAllowsArbitraryLoads` (adding
  `NSAllowsLocalNetworking` makes iOS ignore it and refuse the plain-HTTP Tailscale address). `GET /phone/pair` from this
  Mac opens the pairing window. Install on the phone without Xcode's UI: `xcodebuild … -destination id=<udid>
  -allowProvisioningUpdates build`, then `xcrun devicectl device install app`.
- **Speak later (`POST /say` on 127.0.0.1:8180):** body = a line Ollie says once it's free (`Ollie.sayWhenFree`, plus the
  done ring). For reminders and "let me know when the download finishes" watchers the agent leaves running with `nohup`.
- **Claude mode (`ClaudeMode`, `ClaudeApp`, `ClaudeWatcher` in their own files):** talk to the Claude desktop app's
  Code tab by voice, with no model in the loop. Say "Claude mode" (or menu → Claude Mode): Claude opens on its Code tab,
  Ollie asks "Which project?" (card lists the sidebar's projects), then "New chat or recent?" (card: New chat + the 5 latest,
  pick by number or title), then "What should I send?". It can all be said at once ("Claude mode ollie new chat").
  After that, everything you say is sent to that chat, except commands Ollie does itself (`ClaudeMode.action`):
  "allow"/"deny" (yes/no while a permission card waits; "always allow" if offered) press the card's buttons; "send now"
  sends a queued message; "switch to Sonnet", "Sonnet medium", "effort high" use the composer's Model menu;
  "project ollie new chat", "go to fern", "new chat", "switch project", "open the <title> chat" move around (sidebar
  re-read first); "repeat"; "stop claude" (Esc). "Exit Claude mode" / "Ollie mode" leaves; plain "stop" only hushes Ollie.
  Starting with "Ollie," ("Ollie, open YouTube") goes to Ollie's own agent instead of Claude, unless the rest is one of
  the commands above ("Ollie, new chat"). This applies once a chat is open, not while picking the project.
  Without "Ollie," too, every utterance in a chat (Claude mode and project mode, also while Claude waits on a question
  or a multiple-choice pick) is sorted by `Addressee.route` (in `Sources/Addressee.swift`; `ClaudeMode.routeChat` /
  `deliver`) into a part for Claude and a part for Ollie, so you can multitask: "yes, the second one, and play some
  music" answers Claude *and* plays music. Word lists first (`split`, instant): each sentence, and each clause cut at
  and/then/also/plus, is Ollie's (open/quit/pull up an app or known site, play/pause/skip/volume, text/call/email someone,
  "my messages/calendar/to do", weather, time, timers, "remind me to", "google …", screenshot, stocks, themes, eyes),
  surely Claude's (says "Claude", or a code word: file, bug, button, build, commit…) or Claude's by default. A short
  answer to Claude's question ("yes", "the second one") is Claude's. When that isn't sure (a split, a default guess with
  Ollie-ish words like weather/tab/mom/screen, or "Ollie, …" in project mode), `RouterBrain` (a warm `claude -p --model
  haiku --tools ""`, started on entering Claude mode, stopped on leaving; Ollie Local uses `LocalBridge.complete`) gets
  the project, what Claude asked (its question, options) and the words, and answers `{"claude":…,"ollie":…}` in
  ~0.7–1.4 s (3.5 s cap, then the word-list split). Its parts must be the user's own words, else it's ignored. Ollie's
  part goes through `Ollie.typed` (let back through via `passThrough`), Claude's through `chat`. Utterances are sorted
  one at a time, in order. Entering Claude mode no longer stops a running Ollie task. The log has `route:` lines and
  `split → Claude … + Ollie …` / `is for me → Ollie`. Test: `Ollie --route-test` (word lists), `--model` adds the router model. Sidebar and composer are
  driven over Accessibility (`AXManualAccessibility` on, sidebar = "New session in <folder>" buttons + session links,
  composer = the last `AXTextArea` in "Primary pane"); the prompt is pasted (⌘A ⌘V, replacing any draft, which is shown
  as a chip) and sent with the Send button. Claude's progress comes from its transcript in `~/.claude/projects/*/*.jsonl`:
  a new chat's file is found by the prompt text, a recent chat's by its `customTitle`. A turn ends at a non-`tool_use`
  `stop_reason`; Ollie then says Claude's last question (or first sentence, up to ~30 words; `Ollie.announce` skips the
  10-word cap) and listens hands-free (`listen()`: send after a 1.4 s pause, give up after 8 s with nothing heard; pressing
  Fn takes over). A pending `AskUserQuestion` is read out with its options on a card; the answer presses the matching
  option. If a tool waits and Allow/Deny buttons show, Ollie reads the card's question and asks "Allow or deny?".
  Transcript lines are filtered to messages (`"role":"user|assistant"` near the start) and the huge `api-request*` dumps
  skipped, so a new chat is found even though its first prompt sits behind megabytes of request data.
  "Claude mode, the chat that's already open" / "this chat" / "current" talks to the chat on screen (`openCurrent`). Before
  each message Claude mode puts its own chat back on screen if something else opened another (`ClaudeApp.show(chat:)`).
  Leaving Claude mode while Claude still works turns that chat into a job, so you still hear when it's done.
  Mishearings accepted: claw/claws/clog/clogged + mode/moon/mood. Whisper's prompt always includes "Claude, Claude mode" and
  drops "cloud mode" from memory's vocabulary (it taught Whisper the slip).
  `Ollie --claude-probe` (via `open -n -W ~/Applications/Ollie.app --args --claude-probe`) logs what it reads, then quits.
- **Project mode (`ClaudeMode` with `projectMode`, `ProjectIntent` in `Sources/ClaudeMode.swift`):** "Ollie, let's work on
  project Vega options bot" (also "work on X", "I want to work on X"; `ClaudeMode.workTrigger`, only filler words may come
  before "work on") finds the project in Claude's Code tab without bringing Claude forward (fuzzy, plus `ClaudeMode.aliases`: Vega / options bot →
  `options-trading-bot`), always starts a new chat there, and says "Okay, <project>. What are we doing?". Then each thing
  you say is sorted by `ProjectIntent.classify` (per sentence; any sentence asking for a change wins): a **change** is sent as
  "Change: …", a **question** as "Question (just answer, don't edit any files): …". The first message also tells Claude it's
  voice, that the tag is a guess, to ask before guessing on a change, and to lead with one or two short plain sentences.
  When Claude ends a turn with a question (or AskUserQuestion), Ollie reads it out and listens hands-free; your answer is sent
  as is (`awaitingAnswer`). Otherwise Ollie says "Done. <first two sentences>" (plus the done ring) for a change, or the
  answer for a question, and listens again. A leading "Ollie," still goes to the project here. "Let's work on <another
  project>" switches; "done with the project" / "stop working on…" / "that's all" leaves (a chat still working becomes a job).
- **Ollie Local (`Sources/LocalBrain.swift`, `Sources/Variant.swift`, `build_local.sh`, `LOCAL.md`):** a second app from the
  same sources with a local model (Ollama, 127.0.0.1:11434) as the brain. `build_local.sh` compiles with `-D OLLIE_LOCAL`
  into `~/Applications/Ollie Local.app` (bundle id `local.ollie.local`, executable `OllieLocal`, green-tinted icon via
  `Resources/tint_icon.swift`). `Variant` holds everything that differs: name, data folder (`Application Support/Ollie Local`),
  log (`Logs/Ollie Local.log`), screen-server port **8190**, Cua session "Ollie Local"; whisper/kokoro/avatar are reused from
  Ollie's folder (`Variant.engineDir`). The main build is unchanged (`Brain` = `AgentBridge`; LocalBrain.swift is all inside
  `#if OLLIE_LOCAL`). `LocalBridge` has AgentBridge's surface (send/stop/reset/events) and runs its own agent loop: streams
  `/api/chat` with tools, runs the calls, feeds results back (max 24 rounds), ends when the model answers without tools.
  Tools: `bash` (output to a temp file so `nohup … &` can't hang it) and six slim wrappers over Cua Driver's MCP
  (`CuaClient`, behind cua_cursor_proxy.py): list_windows, read_window (= get_window_state), click, type_text,
  press_keys (press_key/hotkey), scroll. Cua's real schemas (~200 KB) are too big for small models. The persona is
  `AgentBridge.fullPrompt` adapted by `LocalBridge.systemPrompt` (CLAUDE / CLAUDE CHATS sections dropped, Cua advice
  rewritten, port 8190, date + TOOLS section). Thinking is switched off where possible (`Ollama.think`); always-thinking
  models (template opens <think> with no switch, e.g. qwen3:4b) get think on so the reasoning stays out of the reply.
  Emoji are stripped. `read_window` resolves the window itself (front window, or `app`; a named app with no window falls
  back to the front one; a `query` matching nothing re-reads the whole window); click/type/keys/scroll default to the pid
  read last. "Act, don't promise": for an actionable ask (`isActionable`) a no-tool reply is held unspoken and the model is
  nudged once. Measured on qwen3:8b (M5 Max): first prompt ~2–3 s (8k tokens, then cached ~0.3 s), most asks 1.5–4 s.
  The local Learner gets an extra "never store answers" rule and keeps the old memory if the new one shrinks below 60%. Model: menu → Model (installed tool models, `ollie.localModel`), notch chip cycles; default
  `qwen3:8b`. Missing Ollama/model → `LocalSetup` card with steps (and starts Ollama if installed). The Learner uses
  `LocalBridge.complete`. Test headless: `OllieLocal --local-ask "…"` (prints steps + per-round timings);
  `--persona-local` prints the prompt. Both apps listen to Fn: run one at a time or change one's Talk Key.
- **Always listening (`AlwaysListen`, `Sources/AlwaysListen.swift`):** Fn + Control (the talk key + Control, either
  order; `FnKeyWatcher.onCombo`, from HID usage 0xE0/0xE4 while Fn is down, or Control already held at Fn down) turns it
  on, the same turns it off; also menu → Always Listening, saying "always listen" / "stop listening" / "mic off"
  (`spokenToggle`), or `GET /listen?on=1|0`. Starts off at every launch. While on, nobody holds Fn: a 0.12 s loop opens
  VoiceIO captures itself (`io.beginCapture`, with Ollie's `holding` left false so Ollie can still talk), ends an
  utterance after 1 s with no new words from Apple's recognizer (30 s max), starts over every 15 s of silence, and trims
  each clip to 2 s before the first words (`io.trimCapture`; before that, earlier talk ran into the next ask). Whisper
  transcribes as usual. Then the **judge**: Ollie's name first or last ("Ollie, …", "thanks Ollie"; not "ask Ollie") →
  for Ollie at once; a stop word while it works/talks too; else a warm Haiku (`RouterBrain.listener`, `judgePrompt`)
  answers OLLIE or OTHER from Ollie's state, how long ago it spoke, the last 6 lines with it and what was overheard
  lately, given Apple's words at the pause so it runs while Whisper works (~0.5–0.8 s; 3.5 s cap, then a rule guess).
  For Ollie → `Ollie.typed` (the usual `command` path: quick actions, steering a running task…); not → logged
  (`listen: not for me`) and shown 5 s in the notch line ("Not for me: “…”"). The mic closes while Ollie speaks and
  reopens 0.8 s after (no echo cancellation here). Paused while Fn is held (a hold is always for Ollie, no judge; it
  takes over the open capture, keeping its last 0.45 s), in whisper / reporter mode, and while Text Ollie's away mode is
  on (asks from the iPhone: the room isn't you then; the line says "paused"). An Fn tap doesn't hide the panel while
  it's on; hiding Ollie turns it off. The idle buddy stays away so the line shows "Always listening". `GET
  /listen?judge=<words>` = the verdict only (nothing runs). Test: `Ollie --listen-test [--model]` (name/toggle rules;
  with `--model`, 14 scenarios for the judge, 14/14 on Dec 18). Verified Dec 18 with `say` through the speakers:
  "did you finish your homework?" and "we're having chicken for dinner" ignored, "Ollie, what time is it?" answered
  instantly, "and what's the date today?" (no name, right after) judged for Ollie in 530 ms. The Fn + Control key
  combo itself was not pressed in testing (no fake key events). Anyone in the room can talk to Ollie while it's on.
- **Push-to-talk (`FnKeyWatcher` → `AppDelegate.fnDown/fnUp/fnCancel` → `Ollie.pttBegin/pttEnd`):**
  On this Mac, Fn never arrives as a key event (not even to a session event tap), so Fn is read
  straight from the keyboard over IOKit HID (`installHID`: Apple vendor page 0xFF / 0xFF01,
  usage 0x03). A listen-only CGEvent tap handles the other talk keys (menu → Talk Key: Fn,
  Right ⌥, Right ⌘; `ollie.talkKey`) and detects Fn+key shortcuts. When Fn came over HID, only real keys from the
  keyboard (HID) count as a shortcut (`downViaHID`): key events other apps post (Ollie's own agent typing via cua-driver)
  reach the tap too and used to cancel every hold made while Ollie typed. Needs **Input Monitoring**
  and **Accessibility**; if Accessibility arrives after launch, Ollie restarts itself once.
  Fn down cuts Ollie's speech and starts the mic; the panel appears after 0.18 s if hidden.
  Fn up sends the transcript. Pressing again before the last hold was sent (Whisper still working, ~0.2–1.3 s)
  continues it: VoiceIO keeps that hold's audio (`lastHoldAudio`) and text, and both holds go to Whisper as one
  utterance on the next release (`continuedHold`; a tap then sends it instead of hiding the panel). A tap (< 0.3 s) with nothing to interrupt shows/hides the panel;
  a tap while Ollie works stops the task. Fn used with another key (Fn+arrow) cancels the
  capture. When Accessibility is off, `Ollie.fnReady` is false and an amber banner shows.
- **Notch dash (`NotchDash`, in `Sources/NotchDash.swift`):** switching windows or desktops while the panel is shown, the
  panel smoothly folds back into the notch and reappears (same `revealed` animation as hide/show, no sound or shockwave). It
  starts *during* the switch: trackpad swipes are read from Dock swipe gesture events (a listen-only tap on event types 29/30;
  HID type field 110 = 23, phase 132, progress 124, horizontal when 123 = 1). It folds once progress passes 0.04 (not at the
  first/last desktop, where the swipe only rubber-bands) and comes back 0.28 s after the fingers lift (3 s at most).
  Eyes' window swipe and ⌃←/⌃→ fire it directly (`go` / `lead`, back after 0.67 s). `activeSpaceDidChange` is the fallback
  (Mission Control etc.) and is skipped when a swipe already led. Desktop order comes from private `CGSCopyManagedDisplaySpaces`.
  Test: `curl '127.0.0.1:8180/dash?slow=4'` (slow motion).
- **Desktop widget (`Widget/OllieWidget.swift`, `Sources/DesktopWidget.swift`):** a WidgetKit widget (small/medium/large)
  built by build.sh into `Ollie.app/Contents/PlugIns/OllieWidget.appex` (sandboxed + network client, ad-hoc signed before
  the app; bundle id `local.ollie.agent.widget`). It reads `GET 127.0.0.1:8180/widget` (`DesktopWidget.snapshot`: state,
  task + step + start time while working, last ask/reply, the last 6 chat lines, model · effort, the orb's colors for the
  state in the current theme, `Multitask.backgroundJobs` lines with the emoji dropped, open questions) and draws a plain
  dark card; the still orb (OrbView's core sphere) is the only color. Ollie calls `WidgetCenter.reloadTimelines` when what
  it shows changes (busy/idle, a new ask or reply, Fn held, jobs/theme/model looked at every 20 s; ≥ 2 s apart); the
  timeline holds one entry a minute so "4 min ago" stays right. Buttons are links: `ollie://widget/talk` (tap to talk, tap
  again to send, like the notch orb; the small size's whole face), `/stop`, `/show` (Info.plist CFBundleURLTypes,
  `AppDelegate.openURL`); opening Ollie again while it runs shows the panel (`applicationShouldHandleReopen`). Ollie off →
  "Ollie is off, click to open it". Add it: right-click the desktop → Edit Widgets → search "Ollie". Main build only
  (Ollie Local has no widget). Not yet seen on a real desktop when built (Dec 20): rendered offscreen only.
- **Done ring (`DoneRing`, in `Sources/DoneRing.swift`):** when a task that used a tool finishes (not chat-only replies,
  errors, stopped tasks or Become Ollie box answers; `Ollie.didWork`), a small themed orb pops in just under the notch
  (below the open panel if it's open), a ring sweeps around it, flashes outward, and it pops away after ~2 s. Click-through,
  never takes focus. Test: `curl 127.0.0.1:8180/done`.
- **The look (`Sources/Ink.swift`, Dec 22 remodel):** Raul's ask: black and white first, simple, no clutter. Every surface
  uses `Ink`: near-black card (`.inkCard()`, radius 18), white text at three strengths (`text`/`text2`/`text3`), soft white
  fills instead of outlines, `Ink.font`, `InkButton`/`InkSwitch`/`InkTile`/`InkClose`. "On" and main actions are inverted
  (white with black words). The theme's color lives only in the orb, the voice bars and a faint wash at the bottom of the
  notch panel; red/amber/green only where they mean something (error, needs you, stock up/down). Style new UI with `Ink`,
  never with one-off grays or fonts. `OrbView` is there too: one flat sphere lit from the upper left; the light circles it
  while Ollie thinks or works and it swells with the voice. The widget and welcome.html can't import it and copy its values.
  Menu bar: a template orb icon (outline at rest, solid while live), no text (Ollie Local keeps its name); the menu is grouped
  (talk, Modes, Settings, iPhone, More), each settings row shows its current value, voice phrases are in tooltips.
  Check changes without touching the running app: a scratch build that hosts the views in off-screen windows and captures them.
- **Themes (`Theme`, `ThemeStore`, in `Sources/Theme.swift`):** one theme colors every Ollie surface: the notch panel
  (black at the notch fading to the theme's color, plus ambient particles), the orb's state palettes (`OllieState.palette`
  reads `Theme.current`), the orb cursor (trail, glow, particles, label edge), the shockwave and the checklist cards.
  Themes: Mono (default, black and white; also "plain", "black and white theme"), Aurora (the original colors; "original"), Christmas (red/green/gold, snow, a Santa hat on every orb), Liquid Glass
  (real `glassEffect` on macOS 26+, blur fallback), Sunset, Ocean, Forest, Neon, Halloween, Midnight, Candy, Gold, Yellow (all yellow, no particles), Jarvis (Dec 20: the Iron Man HUD look: cyan on
  deep navy, a faint grid with a slow scan line and blinking readout dashes, particle kind `.hud`; "Jarvis theme", "Iron Man
  mode", "Stark mode").
  Pick one with the Theme tile in the open notch panel (tap to step, right-click for the list), menu → Theme,
  or by voice ("Christmas theme", "next theme", also "switch to Christmas mode", "liquid glass mode": with "mode" only a
  theme's name counts; `Theme.spoken`, no model turn). The brain and the phone set it with `/prefs?theme=<id>` (persona
  SETTINGS lists the ids). Stored as `ollie.theme`. `Ollie --theme-sheet out.png` renders every
  theme's open panel and orbs into one image and quits (NSView parts like the text field show as placeholders there).
  The iPhone app has the same themes (`ios/OlliePhone/Themes.swift`: keep its list in step with Theme.swift): the theme
  button in the header (its symbol) or Settings → Look picks one; "Same as Mac" (the default) follows the Mac's theme
  (`themeId` in every `/phone/events` reply, remembered as `macTheme`). The choice is saved on the phone (`theme`).
  It colors the backdrop (black → the theme's color, its particles), the orb (+ Santa hat), the accent, your chat bubbles
  and the round buttons; Liquid Glass uses real `glassEffect` (iOS 26+, a material before) over slow color blobs.
- **Jarvis action effects (`JarvisFX`, `Sources/JarvisFX.swift`):** Dec 20, the user's ask: in the Jarvis theme what
  Ollie does on screen gets a brief glow that never gets in the way. The first version (target-lock brackets, spinning
  rings, readout tags, a launch ring) was too busy ("take off the random circles"). Now it's one move everywhere: a small
  glowing circle appears on the thing, expands and morphs (bounds + corner radius together) into an exact outline of it
  in the Jarvis cyan glow, a faint wash lights the inside on the way, holds, fades (~1.7 s). Pulled up an app or page →
  its window, once it's on screen and stopped moving (`launch`, polls ≤ 4 s; Quick opens, /go, apps launched while a
  task runs); a press → the element (round ones stay round); typing → the focused field. Only with the Jarvis theme and
  Look & Feel → Jarvis Action Effects on (`actionFX`, default on; `/prefs?actionFX=off`, the phone's settings).
  Click-through, non-activating panel per display (status-bar level, every Space); calls return at once; a new one on
  the same thing replaces the old. Ollie's captures exclude its own windows and `ownerAt` skips its pid, so /click's
  checks are unaffected (Calculator press 0.22 s). Fed by `SmartClick.showCursor(at:/on:)`/`showCursorAtFocus` (so
  /click, /notify, Seek, AXQ.press, /input, /go's address bar) and the brain's own Cua actions: `cua_cursor_proxy.py`
  remembers action calls (click, type_text, press_key, hotkey, scroll, drag, set_value, invoke_menu, launch_app,
  run_steps) and after a successful reply reads the agent cursor's position (`get_agent_cursor_state`) and sends UDP
  `{kind, x, y, label, pid}` to the port in `fx.port`. Test: `curl '127.0.0.1:8180/fx?kind=launch&label=Finder&force=1'`
  (`kind=target&x=&y=[&w=&h=]`, `kind=input`; `force=1` = any theme). Verified Dec 20: "pull up calculator" via `/ask`
  outlined its window, a Calculator /click outlined the key, the proxy route with a fake cua-driver. Not yet seen during
  a real brain task.
- **Wow Factor (`Wow`, `Sources/Wow.swift`; drawn by `Sources/WowEngine.swift`):** Dec 22, Raul's ask: "add a mode to ollie
  settings called "wow factor" and it just makes everything that ollie does look super cool". One switch, `Prefs.wowFactor`
  (default off): the big row on top of the notch's Settings page, menu → Wow Factor, "wow factor" / "wow factor off" by voice
  (`Wow.spoken`, no model; Whisper's "while factor", "wow vector" too), the iPhone's settings, `/prefs?wowFactor=on`. Looks
  only: no sounds, no other words, nothing slower. Turning it on plays a 3 s glimpse (`Wow.demo`).
  *The show* (`WowShow`, `Sources/WowShow.swift`, 24 s): minutes after it was built Raul asked four times from his iPhone to
  be shown everything it can do and got a list, a card and confetti ("I wanna see. I don't wanna list."). "Show me what the
  wow factor does", "show me everything the wow factor can do", "wow factor demo" (`Wow.spoken` → `.show`, no model; turned on
  first if it's off) or `/wow?demo=1` (the brain) plays every effect once, each named under the notch and in the iPhone app
  (`Ollie.showing`: it counts as busy there, so the app's caption and stop button work). They're the real effects, called as
  real work calls them, on a window of its own (`Wow.stand(in:)` makes one of Ollie's windows count as another app's), so
  nothing of his is opened, typed in or closed. Stop, Fn or the next ask ends it.
  *One idea everywhere:* the orb is a light, in the theme's colors (Mono = white), and what Ollie does is done with it. Open →
  it flies to the window and runs round its edge (`open`); press → it hops from press to press, the thing lights up, and a
  wave in its shape bends the screen around it (`press`); typing → the field stays lit and the letters come out of a glow at
  the caret (`typing`, the caret from AX); looking (/shot, /look, /find, /page, the brain's get_window_state) → a line reads
  down the window and what's written there lights up (`look`, at most every 3 s per window); scroll, window moves, full
  screen; close → the window's last picture comes apart and streams into the orb (`closing`, `closingTab`); Ollie's own
  cards (/show, /point, stocks, side chat, Claude card) are put together out of the orb and go back into it (`arrive` /
  `leave`); holding Fn → your voice runs round the screen's rim and rushes into the orb when you let go (`listen`); thinking /
  working / talking → the line under the notch (`WowString`: a pulse per step, the voice's own shape while it talks: Raul's
  "wiggling dynamic island"); done →
  one wave down the whole screen (`done`, instead of the done ring, and only with that setting on); stop → everything goes
  dark; sent text/post → the light leaves the screen; error → red. Jarvis Action Effects stand aside while it's on (their
  calls go to `Wow`).
  *How it's drawn:* one click-through non-activating panel per display (`WowCanvas`, CAMetalLayer, `CAMetalDisplayLink` on its
  own thread, HDR where the display has it) plus a small one for the line; shaders are compiled at launch from the string in
  WowEngine.swift. The bending, reading and dust need a picture of the screen without Ollie's windows, always taken off the main
  thread (`picture`): the window server's old call, `CGWindowListCreateImageFromArray` through dlsym (~25 ms for a press, ~50 ms
  for a whole screen; no permission prompt on macOS 26.7), since ScreenCaptureKit, the fallback if it's ever gone, took 126 ms
  a picture here and up to 1 s while recording. A ripple's picture is taken again ~30×/s while it runs (`follow`): taken once, a page
  that scrolled, moved or closed after the press showed through as it was before. A press's outline goes when its window does.
  Ollie's own panel and cards aren't in those pictures, so ripples and scans leave them out (`float`, `below` in the shaders)
  and nothing bends on a display a game or drawing of Ollie's fills (`under`). On a white page light shows by the page dimming
  around it (`dim`). A window that vanishes because you switched desktops doesn't turn to dust (`switched`). HDR light makes macOS
  post `didChangeScreenParameters` each time it comes up, so everything that listens for displays uses
  `NotificationCenter.onDisplaysChanged` (PhoneScreen.swift: only when one really came, went, moved or changed size).
  *On the iPhone:* the live picture goes from 8 to 16 frames a second while an effect plays (`PhoneScreen.lively`, ~1.6× the
  data, back right after), since half a second of motion was four pictures.
  *Rules:* never hold anything up (every call returns at once; only closing waits, ~40 ms, 130 at most, for the last picture); never take a
  click, key or focus; off = no windows, no timers, today's look exactly; no Screen Recording = no bending/reading/dust;
  Reduce Motion = outlines that only fade; nothing during a /play run.
  *Where it hooks in:* the shared places actions already pass through (`JarvisFX.target/element/input/launch/handle`,
  `SmartClick.showCursor*`, Quick, Hands, Seek, PageReader, YouTube, Post, Eyes, WhisperMode, ScreenShow, Pointer…), the brain's
  tool calls (`Wow.tool`: `open -a`, quits), and `cua_cursor_proxy.py`, which now also reports a call as it *starts*
  (`fx_begin`: typing, look, front, menu) and names the `tool` after it worked.
  *The brain* gets a WOW FACTOR section while it's on (`Wow.prompt`; the brain relaunches with it): change nothing about how it
  works, but draw /draw pieces, games and video scenes to match (lists stay plain cards), what each effect looks like (it had
  told him there was no wiggling island), and "show me" = the one curl, never a list.
  *Test:* `Ollie --wow-test` (phrases, shaders), `GET /wow` (state, frame and picture times), `?on=1|0`, `?demo=1|0` (the show), `?play=open|press|type|scan|
  scroll|move|close|done|stop|fail|sent|think|work|speak|listen|gauge|appear|theme|entrance&app=&x=&y=&w=&h=` (nothing is pressed,
  typed or closed). Film it with `/record` (recordings show no HDR, so real light looks brighter than in them). After changing
  WowShow.swift watch the whole show once: a ripple that is still running when its window scrolls or moves looks torn.
  Verified Dec 22 on film, one display, Mono (Jarvis colors briefly): the show by his own words and stopped halfway; Calculator
  and a Wikipedia tab opened and closed by `/ask`; press, type, scroll, menu, window moves, full screen and back, out of the
  Dock on a test window; stock card, side chat, answer note. /click takes the same time on and off (267 / 270 ms), no CPU at rest.
  Not run live: a real hold of Fn (the rim ran on a made-up voice), an external display, a desktop switch right after a close, a
  sent text or post, the Claude card.
- **Hearing (`Hearing`, `Sources/Hearing.swift`):** known speech-to-text slips are fixed once in `Ollie.command`, right
  after whisper mode (which types exactly what was said), before stop words, Claude mode, Quick and the brain: claw/clawed/
  claws, "cloud" before mode/chat/window/app/code/usage or after open/exit/tell = Claude; "clothes" opening a clause and
  followed by something closable = close; "close curl(ed)" = close Chrome; PullupX/Closex/"close exit" = X; a name slip in
  front ("All the pull up…", "Tell, what's…", "Taxi, …") = "Ollie, …"; a lone "Joe."/"Apollo." = "Ollie." (not when Ollie
  just asked something). Log line `hearing: <said> → <fixed>`. Built from history.jsonl + memory.md: replaying 2,076 past asks
  changes 41 (about 39 rightly), 5 of which now take the quick path. Words Hearing rewrites are kept out of Whisper's prompt
  (memory's Vocabulary had "PullupX", teaching the slip). Test: `Ollie --hearing-test [--history]` (fixes and must-keep
  sentences; --history replays every past ask). The always-listening judge still sees the raw words.
- **Commands (`Ollie.command`):** filler-only input ("um") is ignored, and so is a bare "okay"/"yeah" unless
  Ollie's last reply was a question. Replies like "No response requested." are never shown or spoken.
  **Stop is instant and never steered** (`Ollie.isStop`): "stop", "Ollie stop", "okay stop it now", "stop stop stop",
  "stop what you're doing", "cancel that please", "no no no", "wait", "hold on", "never mind", "forget it", "abort"… (lead-ins
  like ollie/okay/no/hey/just and tails like please/now are dropped; the whole utterance must be a stop, so "stop the music"
  and "never mind, open Safari" are still asks, and a bare "no" isn't a stop). It's checked before anything else in
  `command` (Claude mode keeps its own stop words). Said while Ollie works or talks, it stops the moment Fn is let go, from
  Apple's live words (`pttEnd`, log `stop heard live`), not after Whisper; Whisper's text still runs if it says more.
  Stopping kills the brain's whole process tree (`killTree`: the running Bash command and whatever it started, SIGKILL after
  1.5 s), and also shells the brain left running in the background after its turn (`AgentBridge.killBackground`, log
  `stop: ended N background command(s)`), never the Cua MCP connection; `nohup … &` reminders belong to launchd and are
  kept. Tested Dec 16 with `/ask`: "Ollie, stop." ended 2 background sleeps at once. Ollie Local kills its bash tree too.
  Ollie never speaks while Fn is held.
- **Customizing (`Prefs`, in `Sources/Prefs.swift`):** how Ollie looks, moves and feels, saved in UserDefaults
  (`ollie.pref.<key>`). Menu → **Cursor**: speed (Instant 50 ms, the default since Dec 16 · Zippy 0.15 s · Quick 0.55 s ·
  Normal (≥ 0.6 s) · Relaxed · Slow 1.4 s, = Cua's `timing`/`glide_duration_ms`; `ollie.pref.fastCursor1` moved everyone to
  Instant, no click pause, subtle drift once), motion (Swoop = `comet_swoop`, the default; Arc, Bouncy, Magnetic, Smart, Glide), drift
  (`arc_size` 0–0.85; only Swoop/Arc/Bouncy curve), effects (trail, glow, click ripple, click squish), the "Ollie" label
  under it, pause after a click, Preview the Motion, Reset. The same settings are in the notch dropdown: its **Settings**
  button (`Ollie.customizing`) swaps the type box and tiles for `CustomizePage` (tap a tile for the next choice,
  right-click for the list, switches for on/off; its height is `CustomizePage.height`, and it's back on the usual page at the
  next open). `Ollie --customize-sheet out.png` renders both pages. Menu → **Look & Feel**: personality (Playful = the persona as
  written; Extra Playful / Calm / All Business add a PERSONALITY DIAL section in `fullPrompt`, and the brain relaunches with
  it, after the task if busy), orb energy (pace of the orb's animation), idle buddy, done ring, notch fold on desktop
  switch, and the sounds ("heard you" tick, pop when the panel opens, gesture pop). Menu → Voice → **Speaking Speed**
  (Kokoro `speed` 0.92–1.38, system `rate` 0.48–0.62; Normal = the old 1.08 / 0.54). The cursor settings can't be sent
  from Ollie (Cua only takes session "Ollie" settings from the brain's own MCP connection), so Ollie writes
  `cursor.json` in the working dir (at launch and on every change) and `cua_cursor_proxy.py` polls it (0.4 s) and sends
  `set_agent_cursor_motion` / `set_agent_cursor_badge` on that connection, mid-task too; a higher `preview` number moves the
  overlay cursor (never the real pointer) along `path`. `cua-driver call get_agent_cursor_state` from a shell shows a
  different view and won't reflect them. `GET /prefs` on 127.0.0.1:8180 lists every setting; `?key=value&…` changes them,
  `?reset=cursor|look|all`, `?preview=1`. The persona's SETTINGS line has the brain use it ("make your cursor slower").
- **Other controls:** ⌥⌘O shows or hides Ollie. Tap the orb to talk, tap again to send. The menu bar has Model (presets, model, effort), Voice (prefers Premium/Enhanced voices; "Get a natural
  voice" opens Spoken Content settings), Mute, Mini Orb and New Chat.

## Layout

- `Sources/main.swift`: the app, except Claude mode (`build.sh` compiles `Sources/*.swift`). Sections in order: state/colors · VoiceIO · AgentBridge
  (+ `describe`, which turns tool calls into chat chips) · Ollie (coordinator) · OrbView · panel chrome ·
  NotchView · open/close animation (NotchReveal, Shockwave) ·
  FnKeyWatcher · OrbCursor (unused) · ScreenShow/ScreenServer · AppDelegate (panel, menu bar, hotkey).
- `Sources/ClaudeApp.swift`: Claude desktop driver (Accessibility), fuzzy name matching, transcript watcher, spoken digest.
  Readiness = the Chat/Cowork/Code switcher (`isSwitcher`, radio or tab named "Code"), searched up to 2000 elements in the
  main window and then every window (the one found is remembered as `preferred`). If Claude has a window but it can't be
  read (e.g. it was closed and came back narrow, folding the sidebar away), `repairWindows` toggles AXManualAccessibility,
  widens a <1100 px window to the screen and presses a "…sidebar…" button, all in the background. Claude is reopened only
  when it has no usable window. When it still fails, the log line ends with `sees:` (the first named elements per window).
- `Sources/Eyes.swift`: camera hand gestures: the camera, the onboarding's plumbing, what each gesture does.
- `Sources/Gestures.swift`: recognizing them (`GestureEngine`), the learned `HandModel`, `GestureFit`, `GestureTrainer`. No camera in it.
- `Sources/EyesCoach.swift`: the onboarding window (hand skeleton, progress). `Sources/GestureTest.swift`: `--eyes-selftest`.
- `Sources/BecomeOllie.swift`: "become Ollie" (your cursor is the orb; drag a box to ask about it).
- `Sources/SideChat.swift`: the "sidechat" window (plain floating chat with Ollie, type box).
- `Sources/Reporter.swift`: "reporter mode" (camera window, live captions, tags on things, graphics of what you say).
- `Sources/PowerGuard.swift` + `Resources/power_guard.py`: the power/close guard (hook for the brain, check for Ollie Local).
- `Sources/LongRun.swift`: long work: the keep-going checklist (`LongJob`) and standing watchers (`Watchers`, `/watch`).
- `Sources/Multitask.swift`: words said mid-task (which cut in, which wait), instant asks beside a task, "what's running?", stopping one job.
- `Sources/AlwaysListen.swift`: always listening (Fn + Control): open-mic utterances and the "was that said to Ollie?" judge.
- `Sources/Hearing.swift`: fixes known speech-to-text slips before routing. `Sources/Replies.swift`: which reply sentences are spoken.
- `Sources/Questions.swift`: asking the user and waiting for the answer (`/question`), where the user is (`Presence`).
- `Resources/notifications.py`, `Resources/gmail_watch.py`: watcher follows for notification banners and new Gmail.
- `Sources/Quick.swift`: instant actions (open/close apps and sites, media keys, time/date) with no model turn.
- `Sources/Prefs.swift`: the Cursor and Look & Feel settings (`/prefs`, cursor.json for the proxy).
- `Sources/YouTube.swift`: play a YouTube video by words (`/youtube`, spoken "play X on YouTube").
- `Sources/PageReader.swift`: a browser tab's text, links and codes in one call (`/page`).
- `Sources/Stocks.swift`: stock windows (Yahoo Finance prices + chart, several at once, voice phrases).
- `Sources/Welcome.swift`: the daily welcome screen (grey 3D head, today's to-do list, "ready" closes it).
- `Resources/avatar/`: the 3D head (`head.js`, three.js), `welcome.html`, the talking-head page, `make_head.py`.
- `Sources/Files.swift`: the file dialog in one call (`/pick`), files on the clipboard (`/copy`), `AXQ` (Accessibility reader), `Toolbox`.
- `Sources/Video.swift`: narrated videos (`/video`), HTML → picture, screen recording (`/record`).
- `Sources/Post.swift`: posting to X in one call (`/post`).
- `Sources/Journal.swift`: the daily X journal (`/journal`: camera box + screen/mic recording, transcript, daily reminder).
- `Resources/find_file.py`: finds files from spoken words.
- `Resources/etrade_page.py`: reads the E*TRADE tab in Safari (state, as-of time, page text) for portfolio questions.
- `Sources/GameOverlay.swift`: games Ollie makes, played on screen (`/game`).
- `Sources/Play.swift`: precise eyes and real hands (`/shot`, `/wait`, `/input`) and the `/play` reflex loop for games.
- `Sources/Click.swift`: smart clicks (`/click`: Accessibility → real mouse → keyboard, each verified → screen text → everywhere) and notification/pill buttons (`/notify`).
- `Sources/Hands.swift`: menus, scrolling, typing into a field, windows (`/menu`, `/scroll`, `/type`, `/window`) and checked multi-step runs (`/do`).
- `Sources/ClaudeControl.swift`: stop Claude chats, cancel a sent message, clear Claude's prompt box (voice and `/claude/stop|cancel|clear`).
- `Sources/WebLoad.swift`: page loads over Accessibility (`follow` after a click or open) and `/go` (open a page, return when loaded).
- `Sources/Seek.swift`: looking everywhere (`/find`), close buttons by looking (✕ glyphs and shapes), the shared click ladder.
- `Sources/Pointer.swift`: answers on screen (`/point`: note beside the window, highlights/circles/arrows on found text).
- `Sources/Tracker.swift`: live window capture + Vision (hands, fingers, faces, bodies) for `/track` and `/look`.
- `Sources/IdleBuddy.swift`: the idle orb with a face that plays in the line under the notch.
- `Sources/DoneRing.swift`: the "task done" orb ring pop-up under the notch.
- `Sources/JarvisFX.swift`: the Jarvis theme's action glow (circle → outline of what Ollie pulled up or pressed) and `/fx`.
- `Sources/Wow.swift`: the Wow Factor setting: what plays when (hooks, pictures of the screen, voice phrases, `/wow`).
  `Sources/WowEngine.swift`: its Metal shaders and effects. `Sources/WowShow.swift`: "show me what the wow factor does".
- `Widget/`: the desktop widget (WidgetKit extension: `OllieWidget.swift`, Info.plist, entitlements). `Sources/DesktopWidget.swift`: its `/widget` data, reloads and `ollie://widget/…` links.
- `Sources/Ink.swift`: the shared look (colors, type, buttons, switches, tiles, card surface, notch shape) and the orb.
- `Sources/Theme.swift`: themes, the theme picker row, themed panel/glass surfaces, particles, Santa hat, `--theme-sheet`.
- `Sources/ClaudeCard.swift`: the "Sent to Claude" window (the prompt that went out, then Claude's progress and reply).
- `Sources/ClaudeJobs.swift`: jobs handed to the Claude app (`/claude/*` endpoints, background follow-up, spoken status).
- `Sources/ClaudeMode.swift`: the Claude mode conversation (project → chat → prompt → replies) and hands-free listening.
- `Sources/Addressee.swift`: in Claude mode, is what you said for Claude or for Ollie ("open Spotify", "text mom")?
- `Resources/Info.plist`: bundle id `local.ollie.agent`, LSUIElement, mic + speech usage strings.
- `Resources/make_icon.swift`: draws the icon (white orb on black); `tint_icon.swift` turns it green for Ollie Local.
- `Resources/kokoro_server.py`, `Resources/install_kokoro.sh`: the Kokoro voice server and its installer.
- `Resources/cua_cursor_proxy.py`: relay in front of `cua-driver mcp` that keeps Cua's agent cursor on screen.
- `build.sh`: compiles, builds the icon, signs, installs to `~/Applications/Ollie.app`. If Ollie was running, it reopens it right after
  installing (so the iPhone app only drops for a few seconds); no need to `open` it again. `build_local.sh` does the same for Ollie Local. Both wait for the old process to be
  gone before reopening (pkill doesn't wait; the reopen failed with -600 three times on Dec 18 and left Ollie closed).
- `build_local.sh`: the same for Ollie Local (`-D OLLIE_LOCAL`, `~/Applications/Ollie Local.app`). Setup notes: `LOCAL.md`.
- `Sources/PhoneSettings.swift`: the settings the iPhone app reads and changes (`/phone/settings`).
- `Sources/PhoneLink.swift`: the iPhone app's link (Tailscale-only listener, pairing key + QR, ask/events/stop/voice). `Sources/PhoneScreen.swift`: the live screen for it.
- `ios/`: the iPhone app (Xcode project, SwiftUI). Setup: `ios/README.md`.
- `Sources/Variant.swift`: what differs between Ollie and Ollie Local (name, data folder, port, log). `Sources/LocalBrain.swift`:
  the Ollama brain (local build only).

## Build & debug

```bash
./build.sh && open ~/Applications/Ollie.app
./build_local.sh && open ~/Applications/Ollie\ Local.app   # the Ollama variant (see LOCAL.md)
```
- When you change shared code, make sure both build: `./build_local.sh` doesn't touch Ollie.app.

- Log: `~/Library/Logs/Ollie.log`: launch with Accessibility and Input Monitoring status, key tap and HID status,
  each talk-key down/up, and what was heard (chars, mic buffers, peak level). `olog` keeps the file open (it used to
  open, seek and close it per line) and starts a new one past 8 MB (the old one is kept as `Ollie.log.1`).
- history.jsonl only grows: read its end (`Memory.recentEpisodes(n)`) or count its lines (`Memory.episodeCount()`),
  never parse all of it on the main thread (the after-every-task learner check and each fresh conversation did).
- Wispr Flow and Pearl (dictation apps) are installed. Pearl's key hook can block keys but only ever blocks
  Space and Escape. Neither is what hides Fn.
- Screenshot only Ollie's window: get its id with CGWindowListCopyWindowInfo (owner "Ollie"),
  then run `screencapture -x -o -l <id> out.png`.
- To test the brain without the UI, run `claude` with the same flags as `AgentBridge.launch()`
  and pipe in a stream-json user message.


## Gotchas

- Signing is ad-hoc, with a designated requirement of `identifier "local.ollie.agent"`, so rebuilds
  keep the same identity in TCC (Accessibility, Mic, Speech). Don't drop the `-r=` part from `build.sh`.
  Permissions granted to builds made before this change belong to an old identity. Remove Ollie
  from Accessibility and add it back once.
- macOS's own Fn action still fires unless System Settings → Keyboard → "Press 🌐 key to" is set to **Do Nothing**.
- If replies fail with an auth error, the Claude Code CLI login has expired: run `claude`, then `/login`.
- Keep the payment ask-first rule and the power/closing rules (SAFETY) in the persona when editing it.
- Use `onMain { }` (main.swift), never `DispatchQueue.main.sync`: called from the main thread, main.sync crashes the app.
- `signal(SIGPIPE, SIG_IGN)` is set at launch. Writing to a dead Claude process must not crash Ollie.
- Notch panel: Ollie has no free-floating window. `AppDelegate.positionAtNotch` hangs a short strip (`NotchView.size`, about
  notch width + 108 by notch height + 24, with `NotchShape`'s small flares at the top corners) from the top edge of the notch screen (`Notch.screen`), above the menu bar
  (`constrainFrameRect` overridden, level mainMenu+3, not movable or resizable). `NotchView` is pure black: the orb left of the
  notch (tap to talk), a stop button or `NotchBars` right of it, and one line below (partial transcript, action, or Ollie's last reply).
  When Ollie is idle (and the line has nothing else to say: no sound-off chat, eyes hint or Accessibility warning), the
  line's text is replaced by `IdleBuddy` (`Sources/IdleBuddy.swift`, `NotchView.buddyOut`): the orb fades from its top-left
  spot and slides down into the line with a little face (eyes, mouth, blinks) and plays at random (`BuddyBrain`): wanders,
  rolls and bounces off the edges with a squish, hops, spins then gets dizzy, smiles, winks, looks around, naps (floating z's).
  Click-through; any state change (Fn, a task, speaking) brings the orb back to its spot and the text back.
  `NotchReveal` grows a mask from the notch's own size to the strip and shrinks it back on hide. The old chat window
  (`FullView`, `CompactView`, `IrisReveal`, `ItemRow`, … 480 lines) was removed in the Dec 17 audit. Macs without a notch get a 24 pt top-center island.
  With sound off (`Ollie.notchChat`: muted and there's a conversation), the strip grows by `NotchView.chatHeight` and shows
  the back-and-forth (your messages right, Ollie's left, newest at the bottom, auto-scrolling); the line under it then says
  "Sound off · hold Fn to talk" or the live status. It folds back 10 s after the last message (`chatAwake`; not while
  Ollie works or Fn is held), and hovering the strip shows it again. `AppDelegate.fitNotch` sizes the window for both.
  Hovering the strip drops it open, wider and taller (`Ollie.notchOpen`, `NotchView.width/height(open:)`): Sound, New chat, Settings, Hide,
  a type box, and Model / Effort / Theme tiles (tap to cycle). It closes 0.5 s after the mouse leaves unless a message is half-typed (`AppDelegate.watchMouseLeave` polls the mouse, since SwiftUI's hover-exit stops arriving once the type box has focus).
  `OrbAnchor.full` is the orb's spot in the strip (cursor and shockwave start there).
