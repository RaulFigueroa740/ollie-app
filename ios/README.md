# Ollie for iPhone

Talk to Ollie on your Mac from anywhere, and watch your Mac's screen live while it works.
Hold the orb and talk, let go to send (a quick tap = hands-free, tap again to send). Ollie's answer shows in the
chat and is spoken in Ollie's own voice. While you use the phone, Ollie stays quiet on the Mac until you're back at it.

**Landscape:** turn the phone sideways (or tap the screen preview, which turns the app sideways even with rotation
lock on) and the Mac's screen fills the phone. The orb stays in the corner, so you can keep talking: hold to talk, tap
for hands-free. What you're saying, what Ollie's doing and its answer show as a caption at the bottom; the keyboard
button types instead; pinch to zoom. The top-right button (or turning the phone upright) goes back to the chat.

**Themes:** the button left of the screen button (it shows the theme's symbol) picks a look, one at a time: Same as
Mac (the default, follows the Mac's theme), Aurora, Christmas (snow, Santa hat), Liquid Glass, Sunset, Ocean, Forest,
Neon, Halloween, Midnight, Candy, Gold, Yellow. Also in Settings → Look. The choice is kept when the app is reopened.

The Mac side is `Sources/PhoneLink.swift` (asking, chat, voice) and `Sources/PhoneScreen.swift` (the live screen).

## One-time setup

1. **Tailscale** on the Mac and on the iPhone (both from the App Store), signed in to the same account.
   This is the private link: Ollie only answers Tailscale addresses, never your Wi-Fi or the internet.
2. **Put the app on the iPhone** (free Apple ID):
   - Open `ios/OlliePhone.xcodeproj` in Xcode. Plug the iPhone in and pick it at the top.
   - Xcode → Settings → Accounts: your Apple ID. Target OlliePhone → Signing: team "your own (Personal Team)".
   - iPhone: Settings → Privacy & Security → Developer Mode on (first time only).
   - Press Run. The first time, the iPhone asks you to trust the developer: Settings → General → VPN & Device
     Management → your Apple ID → Trust.
   - With a free Apple ID the app stops opening after 7 days: press Run again with the phone plugged in.
3. **Pair**: on the Mac, Ollie menu → iPhone App → Pair iPhone… Point the iPhone's Camera at the code and tap
   the link. (Open the window after Tailscale is up, so the code holds the Mac's Tailscale address.)

## Keep in mind

- The Mac has to be awake: while it's plugged in, Ollie keeps it from idle sleep (the display still sleeps).
  A closed lid sleeps anyway (unless an external display is connected).
- A locked Mac screen stops Ollie from clicking around. Answers and shell work still go.
- The pairing code holds a secret key. Ollie menu → iPhone App → Unpair Phones makes a new one.

## Build for the Simulator

```bash
xcodebuild -project ios/OlliePhone.xcodeproj -scheme OlliePhone -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
```

The Simulator reaches Ollie at 127.0.0.1:8181. Pair it with the link from Pair iPhone… → Copy Pairing Link:
`xcrun simctl openurl booted '<link>'`.
