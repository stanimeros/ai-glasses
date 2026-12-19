# AI Glasses

A Greek voice assistant for Ray-Ban Meta glasses. You press a button on the glasses and speak. The app sends what you
said to Claude (and, if asked, a photo from the glasses camera) and the reply plays through the glasses speakers. The
iPhone talks directly to the APIs, so there is no server and the Mac doesn't need to be on.

```
Glasses button ─▶ iPhone: Greek speech recognition (Apple) ─▶ Claude API (streaming)
                                                               │
Glasses speakers ◀─ ElevenLabs Flash (or Apple voice), sentence by sentence
```

## Using it
- **Tap the touchpad** (or the action button): speak. It sends when you stop talking. Tap again to send right away.
- **Capture button**: same, with a photo from the camera ("τι βλέπω;", "διάβασε αυτό"). Words like «κοίτα» or
  «τι είναι αυτό» also bring in the camera after a plain tap.
- **Tap while it's talking**: it stops and listens again.
- It remembers the conversation for 5 minutes.

## Setup
1. Install Xcode 26.4+, plus `brew install xcodegen`.
2. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and fill in the Team ID and bundle ID.
3. `xcodegen generate`, then open `AIGlasses.xcodeproj` and Run on the iPhone (or use the commands below).
4. Meta AI app: Developer Mode must be on (Settings → App Info → tap the version 5 times). Meta AI allows one
   Developer Mode app at a time, so approving this app replaces any earlier one.
5. In the app: ⚙︎ → Claude API key (Console → API keys). Optionally an ElevenLabs key for a natural Greek voice.
   Then tap "Σύνδεση γυαλιών" and approve in Meta AI.

```
xcodegen generate
xcodebuild -project AIGlasses.xcodeproj -scheme AIGlasses -destination "id=<iPhone UDID>" \
  -derivedDataPath .build -allowProvisioningUpdates build
xcrun devicectl device install app --device <iPhone UDID> .build/Build/Products/Debug-iphoneos/AIGlasses.app
```

## Code (`App/Sources`)
| File | What it does |
|---|---|
| `Assistant.swift` | The flow: press → listen → Claude → speak, plus interrupting |
| `Glasses.swift` | Meta Wearables SDK: registration, buttons, camera on demand |
| `Listener.swift` | Greek speech to text (`el-GR`), ends on a pause |
| `Claude.swift` | Messages API over HTTP (Sonnet 5.5, medium effort) with streaming, web search, refusal fallback |
| `Voice.swift` | Speaks each sentence as soon as it's written |
| `Audio.swift` | One audio engine for mic and playback over Bluetooth |
| `Settings.swift` | The two API keys, in the Keychain |

## Notes
- Model: Claude Sonnet 5.5 at medium effort. Voice: ElevenLabs "Daniel" (set in `Voice.swift`).
- API keys stay on the phone (Keychain, this device only) and are sent only to Anthropic and ElevenLabs.
- Photos are sent only for the question they were taken for and are not kept.
- Later: tools (mail, invoices, etc.) through a small MCP server on the Mac.
