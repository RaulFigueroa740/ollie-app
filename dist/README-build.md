# Install package for family Macs

`dist/make_package.sh` → `~/Desktop/Ollie.zip` (Ollie.app from `~/Applications`, `Set Up Ollie.command`,
`Start Here - Ollie Guide.pdf` rendered from `guide.html` with headless Chrome). Run `./build.sh` first.

- `Set Up Ollie.command`: copies the app to /Applications (else ~/Applications), clears quarantine, installs
  Claude Code (`claude.ai/install.sh`) and signs in (`claude auth login`), installs Cua Driver (`cua.ai/driver/install.sh`)
  + the `~/.local/bin/cua-driver` link + its permissions guide, sets fn to Do Nothing (`AppleFnUsageType 0`), offers Kokoro.
  Safe to rerun. Dry run: `OLLIE_TEST=1 OLLIE_DEST=<dir> bash "Set Up Ollie.command"`.
- On a non-owner account Ollie uses a neutral persona and blank memory (`AgentBridge.forOthers`, `Ollie --persona-others`).
- Not shipped: Whisper (Apple's recognizer is the fallback), the 3D head (no welcome screen without it).
