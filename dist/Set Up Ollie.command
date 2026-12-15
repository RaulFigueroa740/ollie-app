#!/bin/bash
# Sets up Ollie on this Mac: puts the app in Applications, installs Claude Code (Ollie's brain) and
# Cua Driver (Ollie's hands), signs in to Claude, sets the Fn key, installs Whisper (better hearing), and opens Ollie.
# Double-click it in Finder. Safe to run again: steps that are already done are skipped.
# Test switches (for building the package, not for users): OLLIE_TEST=1 installs into $OLLIE_DEST,
# never quits or opens Ollie, and skips the optional voice.

HERE="$(cd "$(dirname "$0")" && pwd)"
B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[0m'
step() { printf '\n%s%s%s\n' "$B" "$1" "$R"; }
ok()   { printf '  %s✓%s %s\n' "$G" "$R" "$1"; }
warn() { printf '  %s!%s %s\n' "$Y" "$R" "$1"; }
wait_return() { read -r -p "  $1 Press Return to continue. " _ </dev/tty; }
bye()  { printf '\n%s\n' "$1"; read -r -p "Press Return to close this window. " _ </dev/tty; exit "${2:-0}"; }

clear
echo "${B}Hi! Let's set up Ollie.${R}"
echo "This takes about 10 minutes. Some steps download things, so stay online."
echo "If something goes wrong, you can close this window and double-click 'Set Up Ollie' again."

# --- 0. Is this Mac able to run Ollie? -------------------------------------------------------
step "1. Checking this Mac"
if [ "$(uname -m)" != "arm64" ]; then
  bye "Sorry: Ollie needs a Mac with an Apple chip (M1 or newer). This Mac has an Intel chip." 1
fi
MAJOR=$(sw_vers -productVersion | cut -d. -f1)
if [ "$MAJOR" -lt 14 ]; then
  bye "Sorry: Ollie needs macOS Sonoma (14) or newer. Update macOS in System Settings → General → Software Update, then try again." 1
fi
ok "Apple chip, macOS $(sw_vers -productVersion)"

# --- 1. Put Ollie in Applications ------------------------------------------------------------
step "2. Putting Ollie in your Applications folder"
SRC="$HERE/Ollie.app"
if [ "$OLLIE_TEST" = 1 ]; then DEST="${OLLIE_DEST:?}"; else DEST=/Applications; fi
if [ ! -w "$DEST" ]; then DEST="$HOME/Applications"; mkdir -p "$DEST"; fi
APP="$DEST/Ollie.app"
if [ -d "$SRC" ]; then
  [ "$OLLIE_TEST" = 1 ] || pkill -x Ollie 2>/dev/null
  rm -rf "$APP"
  if ditto "$SRC" "$APP"; then ok "Ollie is in $DEST"; else bye "Couldn't copy Ollie into $DEST." 1; fi
elif [ -d "$APP" ]; then
  ok "Ollie is already in $DEST"
else
  bye "Ollie.app should be in the same folder as this file. Unzip the package again and retry." 1
fi
# It came from another Mac (AirDrop/download), so macOS marks it. This tells macOS it's okay to open.
xattr -dr com.apple.quarantine "$APP" 2>/dev/null
ok "Ollie is cleared to open"

# --- 2. Claude Code: Ollie's brain -----------------------------------------------------------
step "3. Installing Ollie's brain (Claude Code)"
find_claude() {
  for c in "$HOME/.local/bin/claude" /opt/homebrew/bin/claude /usr/local/bin/claude "$HOME/.claude/local/claude"; do
    [ -x "$c" ] && { echo "$c"; return; }
  done
}
CLAUDE=$(find_claude)
if [ -z "$CLAUDE" ]; then
  echo "  Downloading Claude Code…"
  curl -fsSL https://claude.ai/install.sh | bash
  CLAUDE=$(find_claude)
fi
[ -n "$CLAUDE" ] || bye "Claude Code didn't install. Check the internet connection and run this again." 1
ok "Claude Code is installed"

step "4. Signing in to Claude"
if "$CLAUDE" auth status 2>/dev/null | grep -q '"loggedIn": *true'; then
  ok "Already signed in"
else
  echo "  A web page will open. Sign in with YOUR OWN Claude account (it needs a paid plan, Pro or Max)."
  echo "  When the page says you're signed in, come back to this window."
  wait_return "Ready?"
  "$CLAUDE" auth login </dev/tty
  if "$CLAUDE" auth status 2>/dev/null | grep -q '"loggedIn": *true'; then ok "Signed in"
  else warn "Not signed in yet. Ollie won't be able to answer until you are. Run this again to retry."; fi
fi

# --- 3. Cua Driver: Ollie's hands ------------------------------------------------------------
step "5. Installing Ollie's hands (Cua Driver)"
if [ ! -d /Applications/CuaDriver.app ]; then
  echo "  Downloading Cua Driver… (it may ask for your Mac password; that's normal)"
  /bin/bash -c "$(curl -fsSL https://cua.ai/driver/install.sh)" </dev/tty
fi
[ -d /Applications/CuaDriver.app ] || bye "Cua Driver didn't install. Check the internet connection and run this again." 1
mkdir -p "$HOME/.local/bin"
[ -e "$HOME/.local/bin/cua-driver" ] || ln -s /Applications/CuaDriver.app/Contents/MacOS/cua-driver "$HOME/.local/bin/cua-driver"
ok "Cua Driver is installed"
CUA="$HOME/.local/bin/cua-driver"
PERM=$("$CUA" permissions status --json 2>/dev/null)
if echo "$PERM" | grep -q '"accessibility": *true' && echo "$PERM" | grep -q '"screen_recording": *true'; then
  ok "Cua Driver already has its two permissions"
else
  echo "  Cua Driver needs two switches turned on in System Settings. A short guide will walk you through them."
  wait_return "Ready?"
  "$CUA" permissions grant </dev/tty
fi

# --- 4. The Fn (globe) key -------------------------------------------------------------------
step "6. Setting up the talk key (fn / 🌐)"
if [ "$(defaults read com.apple.HIToolbox AppleFnUsageType 2>/dev/null)" = "0" ]; then
  ok "Already set"
else
  defaults write com.apple.HIToolbox AppleFnUsageType -int 0
  ok "Set \"Press 🌐 key to\" to Do Nothing, so holding it only talks to Ollie"
fi

# --- 5. Better hearing (Whisper) -------------------------------------------------------------
step "7. Setting up Ollie's ears (Whisper)"
WD="$HOME/Library/Application Support/Ollie/whisper"
[ "$OLLIE_TEST" = 1 ] && WD="${OLLIE_DEST:?}/whisper"
WSRC="$HERE/Whisper"
MODEL=ggml-large-v3-turbo-q5_0.bin
if [ -x "$WSRC/whisper-server" ] && [ -f "$WSRC/$MODEL" ]; then
  mkdir -p "$WD/bin" "$WD/models"
  if ! cmp -s "$WSRC/whisper-server" "$WD/bin/whisper-server"; then
    cp "$WSRC/whisper-server" "$WD/bin/whisper-server"
  fi
  if [ "$(stat -f%z "$WSRC/$MODEL")" != "$(stat -f%z "$WD/models/$MODEL" 2>/dev/null)" ]; then
    echo "  Copying the speech model (about 550 MB)…"
    cp "$WSRC/$MODEL" "$WD/models/$MODEL"
  fi
  cp "$WSRC/LICENSE-whisper.cpp.txt" "$WD/" 2>/dev/null
  chmod +x "$WD/bin/whisper-server"
  xattr -dr com.apple.quarantine "$WD" 2>/dev/null
  if "$WD/bin/whisper-server" --help >/dev/null 2>&1; then ok "Whisper is installed, so Ollie will understand you better"
  else warn "Whisper didn't start on this Mac. Ollie will use Apple's speech recognition instead (that's fine)."; fi
elif [ -x "$WD/bin/whisper-server" ]; then
  ok "Already installed"
else
  warn "The Whisper folder is missing from the package. Ollie will use Apple's speech recognition instead."
fi

# --- 6. Natural voice (Kokoro) ---------------------------------------------------------------
step "8. Setting up Ollie's voice"
K="$HOME/Library/Application Support/Ollie/kokoro"
[ "$OLLIE_TEST" = 1 ] && K="${OLLIE_DEST:?}/kokoro"
VSRC="$HERE/Voice"
voice_ok() { [ -x "$K/venv/bin/python" ] && [ -f "$K/models/kokoro-v1.0.onnx" ] && [ -f "$K/models/voices-v1.0.bin" ]; }
if voice_ok; then
  ok "Already installed"
else
  # The big model files come in the package; only the small Python part is downloaded (about 80 MB).
  mkdir -p "$K/bin" "$K/models"
  for f in kokoro-v1.0.onnx voices-v1.0.bin; do
    if [ -f "$VSRC/$f" ] && [ "$(stat -f%z "$VSRC/$f")" != "$(stat -f%z "$K/models/$f" 2>/dev/null)" ]; then
      cp "$VSRC/$f" "$K/models/$f"
    fi
  done
  [ -x "$K/bin/uv" ] || { [ -f "$VSRC/uv" ] && cp "$VSRC/uv" "$K/bin/uv" && chmod +x "$K/bin/uv"; }
  cp "$VSRC/NOTICE.txt" "$K/" 2>/dev/null
  xattr -dr com.apple.quarantine "$K" 2>/dev/null
  rm -rf "$K/venv"   # a half-finished earlier try
  echo "  Installing the voice (a couple of minutes)…"
  if KOKORO_DIR="$K" /bin/bash "$APP/Contents/Resources/install_kokoro.sh" >"$K/install.log" 2>&1 && voice_ok; then
    ok "Ollie's natural voice is installed"
  else
    warn "The voice didn't finish installing (details: $K/install.log)."
    warn "Ollie will use the Mac's built-in voice for now. Run this setup again later to retry."
  fi
fi

# --- 7. Open Ollie ---------------------------------------------------------------------------
step "9. Opening Ollie"
[ "$OLLIE_TEST" = 1 ] || open "$APP"
echo "  Ollie lives at the top of your screen, around the camera."
echo "  macOS will now ask about a few permissions. Say Allow / OK to each one."
echo "  The guide (Start Here - Ollie Guide) shows which ones and where."
bye "${G}${B}All done! Hold the fn (🌐) key, say \"Hi Ollie\", and let go.${R}"
