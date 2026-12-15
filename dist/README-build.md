# Install package for family Macs

`dist/make_package.sh` → `~/Desktop/Ollie.zip` (Ollie.app from `~/Applications`, `Set Up Ollie.command`,
`Start Here - Ollie Guide.pdf` rendered from `guide.html` with headless Chrome). Run `./build.sh` first.

- `Set Up Ollie.command`: copies the app to /Applications (else ~/Applications), clears quarantine, installs
  Claude Code (`claude.ai/install.sh`) and signs in (`claude auth login`), installs Cua Driver (`cua.ai/driver/install.sh`)
  + the `~/.local/bin/cua-driver` link + its permissions guide, sets fn to Do Nothing (`AppleFnUsageType 0`), installs Whisper and the Kokoro voice from the package.
  Safe to rerun. Dry run: `OLLIE_TEST=1 OLLIE_DEST=<dir> bash "Set Up Ollie.command"`.
- On a non-owner account Ollie uses a neutral persona and blank memory (`AgentBridge.forOthers`, `Ollie --persona-others`).
- Whisper ships as `Whisper/` (portable `whisper-server` + model); `build_whisper.sh` makes the server (macOS 14+, no
  GGML_NATIVE, so it runs on M1; the one in whisper/bin is built for this Mac only). The setup copies both into
  `~/Library/Application Support/Ollie/whisper/`.
- The Kokoro voice ships as `Voice/` (the two model files + uv); the setup copies them into `kokoro/` and runs
  `install_kokoro.sh`, which then only downloads its own Python (`UV_PYTHON_PREFERENCE=only-managed`) and the
  kokoro-onnx packages (~80 MB). `KOKORO_DIR` points it at another folder for testing.
- Not shipped: the 3D head (no welcome screen without it).
