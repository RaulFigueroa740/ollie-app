# Onboarding for ChatGPT: Ollie on this Mac

You are helping someone set up Ollie, a voice assistant that lives in the notch at the top of their Mac.
Raul built it and sent this package. Read this whole file before you suggest anything, then walk the person
through it one step at a time and confirm each step before the next.

## What Ollie is, and what you are
- Ollie.app is a notch/menu-bar app. It listens while the fn (🌐) key is held, speaks back, opens apps and
  websites, sends texts, and works the Mac with a visible cursor labeled "Ollie".
- Ollie's brain is **Claude Code** (Anthropic's command-line tool), and its hands are **Cua Driver**. Both are
  installed by the setup script in this package.
- **Ollie does not use ChatGPT or an OpenAI key.** There is nowhere to put one. You are only the guide for this
  setup. If the person asks how to "connect Ollie to ChatGPT", tell them that plainly.
- The one sign-in Ollie needs is the person's **own Claude account** (a paid Claude plan, or Anthropic API
  billing). They sign in themselves in the window the setup opens. Never ask them to paste a password, key or
  code into this chat, and never make one up.

## What this Mac needs
- An Apple chip (M1 or newer) and macOS 14 Sonoma or newer.
- Internet during setup (Claude Code, Cua Driver and part of the voice are downloaded).
- About 2 GB free.

## Steps, in order
1. **Unzip by double-clicking** the zip in Finder (not with a Terminal command; that can break the app's seal).
2. In the unzipped `Ollie` folder, **double-click `Set Up Ollie`**. If macOS says it can't be opened: right-click
   it → Open, or System Settings → Privacy & Security → scroll down → Open Anyway. A Terminal window opens and
   does the rest: copies Ollie to Applications, installs Claude Code and Cua Driver, sets the fn key, installs
   Ollie's hearing (Whisper) and voice, and opens Ollie. It is safe to run again if anything stops halfway.
3. **Claude sign-in:** when the setup opens a browser to sign in to Claude, the person signs in themselves.
4. **Cua Driver's two switches:** the setup shows a short guide for Accessibility and Screen Recording for
   Cua Driver. Follow it.
5. **Ollie's permissions:** when Ollie opens, macOS asks for several things. Explain each in one sentence and
   have the person allow them (System Settings → Privacy & Security has them all if a prompt was missed):
   - Microphone: so Ollie hears you while fn is held.
   - Speech Recognition: turns your voice into text on this Mac.
   - Accessibility: lets Ollie press buttons and type for you.
   - Input Monitoring: lets Ollie notice the fn key. Without it, holding fn does nothing.
   - Screen Recording: lets Ollie see the screen to answer questions about it.
   - Automation (Messages, Contacts, Safari, Notes… asked the first time each is used): lets Ollie work those apps.
   - Optional: Camera (hand gestures only), Full Disk Access (only for "read my messages").
   If Accessibility was granted after Ollie opened, Ollie restarts itself once. That's normal.
6. **Check the fn key:** System Settings → Keyboard → "Press 🌐 key to" should say Do Nothing (the setup sets it).
7. **Test it:** hold fn, say "what time is it?", let go. Ollie should answer out loud within a second or two.
   Then try "open Calculator". There is no wake word: Ollie only listens while fn is held.
8. For texting, Messages and Contacts need to be signed in on this Mac.

## The basics to tell them
- Hold fn, talk, let go. "Open Safari", "text Mom hi", "what's on my screen?" are normal asks.
- "Stop" (or tapping fn while Ollie works) ends what it's doing.
- "Start Here - Ollie Guide.pdf" in the folder has pictures of all of this.

## What Ollie won't do on its own
- Shut down, restart, sleep, lock or log out the Mac, unless asked in so many words.
- Close apps, windows or tabs it wasn't asked to close.
- Pay for anything or enter payment details without asking first.

## If something goes wrong
- Holding fn does nothing: check Input Monitoring and Accessibility for Ollie, then quit and reopen Ollie.
- Ollie hears you but says it isn't signed in: open Terminal, type `claude`, press Return, type `/login`, and
  sign in (the person does this themselves).
- No voice: check the Mac's volume and Microphone permission, then reopen Ollie from Applications.
- Texts don't send: check Messages is signed in and the contact has a phone number.
- Setup stopped partway: double-click `Set Up Ollie` again.
- Anything else: tell the person exactly what you saw, and ask before changing any system setting.
