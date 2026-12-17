# Ollie: toward "anything I can do on my Mac"

What held Ollie back (Dec 2026, from 1,036 logged tasks):
- **Too slow to react.** Each look-and-act is a model call (2–6 s). Fine for forms, hopeless for steering a car
  ("I can't steer well blind").
- **Background clicks don't land in games/canvases.** Cua posts clicks to the app's pid; chess moves came back
  "effect not verified".
- **No precise sight.** Screenshots came only through cua-driver's window read, with no coordinates to aim by.
- **It refused games** ("I won't cheat", "you play").
- **It couldn't wait for things.** Chess: "say 'your turn' after you move".
- **Long jobs ran blind.** No plan or checkpoint, no rule against retrying the same failure; big files went through heredocs
  (one 5-minute build showed nothing and got cut off); work went to /tmp and was lost ("its code isn't saved anymore").

## Phase 1 (built)
`Sources/Play.swift` plus persona sections PRECISE EYES AND HANDS, GAMES and BIG JOBS (see CLAUDE.md):
`/shot` gridded screenshots + the Read tool, `/wait` for change, `/input` real timed keyboard/mouse,
`/play` 30 fps JavaScript reflex policies, Write/Edit tools, plan checklist in `tasks/current.md`,
outputs saved in `~/Documents/Ollie/`.

## Live test (Dec 16)
Two small runner games (`Block Runner`, fixed blocks; `Dash Runner`, random blocks and new colors).
- Before the fixes: won Block Runner in 7 min, mostly by reading the game's code and simulating its block schedule. Guessed
  pixel spots, timed jumps by distance, 30 s runs, sleep loops, a stuck `cat` cost 2 min.
- Found and fixed: no policy preview before a run, keys going to Safari's address bar (`focus`), no way to wait for a run
  (`?wait=1`), the wrong Safari window (`window=`), timing by distance (`speed()`, `frame.lag`, time-to-contact guidance),
  runs too short (default 120 s).
- After: won Dash Runner (random) 25/25 in ~2.5 min.
- Still seen: the brain copies what it did earlier in the same conversation more than it follows new instructions; its
  policies don't return `done` on a win, so a run continues after it's won.

## Long work (built Dec 16)
`Sources/LongRun.swift`: jobs with a checklist keep going after the model stops to talk (`LongJob`), longer Bash/wait
timeouts, the repeated-error watchdog (part of item 2 below), OPEN JOB in a fresh prompt (part of item 3), and watchers
(`/watch`) that wake the brain to act: chat auto-replies, pages, downloads, timers. See CLAUDE.md "Long work".

## Next
1. **Auto "deep mode".** Hard asks (beat/play a game, set up, build, fill out, research) switch the brain to a stronger
   model and effort for that task, then back (relaunch with `--resume`, like `setBrain`). Today it stays on Sonnet medium.
2. **Watchdog.** Done: the same error 3 times sends a note into the turn. Still open: "no progress for N minutes".
3. **Auto-resume.** When a task is cut off by a crash, or a fresh conversation starts with an open `tasks/current.md`,
   offer to pick it back up.
4. **Game kit.** Ready-made solvers in `~/Documents/Ollie/games/` (Stockfish wrapper, sudoku, 2048 expectimax,
   minesweeper), template matching (`match(name)`) and OCR (`text(box)`) inside `/play`, and a `frame.prev` for motion.
5. **Benchmark.** A folder of small local HTML games and desktop chores, each with a check script. Run it after persona
   changes and keep a score, so "better" is measured, not guessed.
6. **Local variant.** Give Ollie Local a `view_image` tool so it can use `/shot` too.
