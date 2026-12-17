#!/bin/bash
# Builds the install package for family Macs: ~/Desktop/Ollie.zip, holding a folder "Ollie" with
# Ollie.app (the installed build), "Set Up Ollie.command", "Start Here - Ollie Guide.pdf" and Whisper/
# (a portable whisper-server from build_whisper.sh + the speech model, ~560 MB) and Voice/ (Kokoro model files + uv, ~370 MB).
# Nothing personal goes in: no memory, history, logs, logins or keys (those live outside the app).
set -euo pipefail
cd "$(dirname "$0")"
APP="$HOME/Applications/Ollie.app"
OUT="${OLLIE_OUT:-$HOME/Desktop/Ollie.zip}"   # OLLIE_OUT=<zip path> for a named package
STAGE=$(mktemp -d)/Ollie
mkdir -p "$STAGE"

echo "==> app"
ditto "$APP" "$STAGE/Ollie.app"
xattr -cr "$STAGE/Ollie.app"
codesign -v "$STAGE/Ollie.app"

echo "==> setup script"
cp "Set Up Ollie.command" "$STAGE/"
chmod +x "$STAGE/Set Up Ollie.command"
# For someone who sets up with ChatGPT's help: a file to paste into it (it says Ollie's brain is Claude, not ChatGPT).
cp ONBOARDING-FOR-CHATGPT.md "$STAGE/"

echo "==> whisper (portable server + model)"
W="$HOME/Library/Application Support/Ollie/whisper"
[ -x "$W/portable/whisper-server" ] || ./build_whisper.sh
mkdir -p "$STAGE/Whisper"
cp "$W/portable/whisper-server" "$W/portable/LICENSE-whisper.cpp.txt" "$STAGE/Whisper/"
cp "$W/models/ggml-large-v3-turbo-q5_0.bin" "$STAGE/Whisper/"
otool -l "$STAGE/Whisper/whisper-server" | grep -A4 LC_BUILD_VERSION | grep -q 'minos 14.0'

echo "==> voice (Kokoro model + uv)"
K="$HOME/Library/Application Support/Ollie/kokoro"
mkdir -p "$STAGE/Voice"
cp "$K/models/kokoro-v1.0.onnx" "$K/models/voices-v1.0.bin" "$K/bin/uv" "$STAGE/Voice/"
cp ../Resources/kokoro-NOTICE.txt "$STAGE/Voice/NOTICE.txt"

echo "==> guide (PDF)"
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --disable-gpu --no-pdf-header-footer \
  --print-to-pdf="$STAGE/Start Here - Ollie Guide.pdf" "file://$PWD/guide.html" 2>/dev/null
[ -s "$STAGE/Start Here - Ollie Guide.pdf" ]

echo "==> privacy check"
if grep -rlaE 'sk-ant-|your-email-name|ANTHROPIC_API_KEY=' "$STAGE"; then echo "found something personal, stopping"; exit 1; fi

echo "==> zip"
rm -f "$OUT"
(cd "$(dirname "$STAGE")" && ditto -c -k --sequesterRsrc --keepParent Ollie "$OUT")
du -h "$OUT"
