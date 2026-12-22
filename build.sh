#!/bin/bash
# Builds Ollie.app and installs it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

APP=build/Ollie.app
rm -rf "$APP" build/Ollie.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/Ollie.iconset

echo "==> compiling"
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 Sources/*.swift -o "$APP/Contents/MacOS/Ollie"

echo "==> icon"
swiftc -O Resources/make_icon.swift -o build/make_icon
build/make_icon build/icon_1024.png >/dev/null
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon_1024.png --out "build/Ollie.iconset/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z $d $d build/icon_1024.png --out "build/Ollie.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns build/Ollie.iconset -o "$APP/Contents/Resources/Ollie.icns"

cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/kokoro_server.py Resources/install_kokoro.sh Resources/claude_chat.py Resources/messages.py Resources/notifications.py Resources/gmail_watch.py Resources/send_message.py Resources/etrade_page.py Resources/find_file.py Resources/cua_cursor_proxy.py Resources/power_guard.py Resources/allow_pmset.sh "$APP/Contents/Resources/"
cp -R Resources/avatar "$APP/Contents/Resources/avatar"   # daily welcome page + 3D head (head data lives in App Support)

echo "==> desktop widget"
# WidgetKit extension (Widget/): reads 127.0.0.1:8180/widget. Sandboxed (WidgetKit requires it), signed before the app.
WX="$APP/Contents/PlugIns/OllieWidget.appex"
mkdir -p "$WX/Contents/MacOS"
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 -parse-as-library -application-extension \
  Widget/*.swift -o "$WX/Contents/MacOS/OllieWidget"
cp Widget/Info.plist "$WX/Contents/Info.plist"
codesign --force --sign - --identifier local.ollie.agent.widget --entitlements Widget/OllieWidget.entitlements "$WX"

echo "==> signing (ad-hoc)"
# Identifier-based requirement: rebuilds keep the same identity, so macOS keeps the Accessibility/Mic grants.
codesign --force --sign - --identifier local.ollie.agent -r='designated => identifier "local.ollie.agent"' "$APP"

echo "==> installing to ~/Applications"
mkdir -p "$HOME/Applications"
# Reopen it right after installing if it was running, so the iPhone app only loses it for a moment.
WAS_RUNNING=0; pgrep -x Ollie >/dev/null 2>&1 && WAS_RUNNING=1
pkill -x Ollie 2>/dev/null || true
# pkill doesn't wait: opening while the old one is still quitting failed with -600 and left Ollie closed (Dec 18).
for _ in $(seq 1 50); do pgrep -x Ollie >/dev/null 2>&1 || break; sleep 0.1; done
rm -rf "$HOME/Applications/Ollie.app"
cp -R "$APP" "$HOME/Applications/Ollie.app"
if [ "$WAS_RUNNING" = 1 ]; then open -g "$HOME/Applications/Ollie.app" || { sleep 1; open -g "$HOME/Applications/Ollie.app"; }; echo "reopened Ollie"; fi
echo "done: $HOME/Applications/Ollie.app"
