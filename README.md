# AI Glasses

A voice assistant for Ray-Ban Meta glasses, in English or Greek. Ask out loud, and Claude answers in your ear. It can
also see what you're looking at. The iPhone talks directly to the APIs, so there is no server.

```
Glasses mic + camera ─▶ iPhone (Apple speech recognition) ─▶ Claude ─▶ ElevenLabs or Apple voice ─▶ Glasses speakers
```

## Using it
- **Tap the glasses** (or the circle in the app) and speak.
- **Always on**: keeps listening after every reply. Tap to pause.
- **Interrupt** by talking over a reply.
- **Ask about what you see** ("what is this?", «τι είναι αυτό;»), or press the capture button.

## Setup
1. Install Xcode 26.4+ and `brew install xcodegen`.
2. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and fill in your Team ID and bundle ID.
3. Run `xcodegen generate`, open `AIGlasses.xcodeproj` and run it on your iPhone.
4. In the Meta AI app, turn on Developer Mode (Settings → App Info → tap the version 5 times).
5. In the app, add your Claude API key (and optionally an ElevenLabs key), then tap **Connect**.

## Privacy
- API keys stay in the iPhone's Keychain.
- In Always on, everything the mic hears is turned into text and sent to Claude, which ignores what isn't meant for it.
- Photos are sent only when a question needs one, and aren't kept.

## Beta: Claude Code on your computer
Talk to a Claude Code session on your Mac over the same Wi-Fi. Needs [bun](https://bun.sh).

Run `pc/claude-meta` in a project folder, then turn on **Claude Code on PC** in Settings and enter the address and
token it prints.
