#!/bin/bash
# Builds "Ollie Local.app" (Ollie on a local model through Ollama) and installs it to ~/Applications.
# Same sources as ./build.sh, compiled with -D OLLIE_LOCAL. It never touches Ollie.app: its own name,
# bundle id (local.ollie.local), data folder, logs, settings and screen-server port (8190).
set -euo pipefail
cd "$(dirname "$0")"

NAME="Ollie Local"
EXE=OllieLocal
BUNDLE_ID=local.ollie.local
APP="build/$NAME.app"
rm -rf "$APP" build/OllieLocal.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/OllieLocal.iconset

echo "==> compiling (OLLIE_LOCAL)"
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 -D OLLIE_LOCAL Sources/*.swift -o "$APP/Contents/MacOS/$EXE"

echo "==> icon (Ollie's orb, tinted green)"
swiftc -O Resources/make_icon.swift -o build/make_icon
build/make_icon build/icon_1024.png >/dev/null
swiftc -O Resources/tint_icon.swift -o build/tint_icon
build/tint_icon build/icon_1024.png build/icon_local_1024.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon_local_1024.png --out "build/OllieLocal.iconset/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z $d $d build/icon_local_1024.png --out "build/OllieLocal.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns build/OllieLocal.iconset -o "$APP/Contents/Resources/$EXE.icns"

PL="$APP/Contents/Info.plist"
cp Resources/Info.plist "$PL"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $NAME" -c "Set :CFBundleDisplayName $NAME" \
  -c "Set :CFBundleIdentifier $BUNDLE_ID" -c "Set :CFBundleExecutable $EXE" -c "Set :CFBundleIconFile $EXE" "$PL"
cp Resources/kokoro_server.py Resources/install_kokoro.sh Resources/messages.py Resources/notifications.py Resources/gmail_watch.py Resources/send_message.py Resources/etrade_page.py Resources/find_file.py Resources/cua_cursor_proxy.py Resources/power_guard.py Resources/allow_pmset.sh "$APP/Contents/Resources/"
cp -R Resources/avatar "$APP/Contents/Resources/avatar"

echo "==> signing (ad-hoc)"
# Its own identity, so macOS keeps Ollie Local's permissions apart from Ollie's (and across rebuilds).
codesign --force --sign - --identifier "$BUNDLE_ID" -r="designated => identifier \"$BUNDLE_ID\"" "$APP"

echo "==> installing to ~/Applications"
mkdir -p "$HOME/Applications"
# Reopen it right after installing if it was running, so the iPhone app only loses it for a moment.
WAS_RUNNING=0; pgrep -x OllieLocal >/dev/null 2>&1 && WAS_RUNNING=1
pkill -x "$EXE" 2>/dev/null || true
# pkill doesn't wait: opening while the old one is still quitting failed with -600 and left Ollie closed (Dec 18).
for _ in $(seq 1 50); do pgrep -x "$EXE" >/dev/null 2>&1 || break; sleep 0.1; done
rm -rf "$HOME/Applications/$NAME.app"
cp -R "$APP" "$HOME/Applications/$NAME.app"
if [ "$WAS_RUNNING" = 1 ]; then open -g "$HOME/Applications/Ollie Local.app" || { sleep 1; open -g "$HOME/Applications/Ollie Local.app"; }; echo "reopened Ollie Local"; fi
echo "done: $HOME/Applications/$NAME.app"
