# AI Glasses

A voice assistant for Ray-Ban Meta glasses, in English or Greek. You press a button on the glasses and speak. The app sends what you
said to Claude (and, if asked, a photo from the glasses camera) and the reply plays through the glasses speakers. The
iPhone talks directly to the APIs, so there is no server and the Mac doesn't need to be on.

```
Glasses button ─▶ iPhone: speech recognition (Apple)        ─▶ Claude API (streaming)
                                                               │
Glasses speakers ◀─ ElevenLabs v4 Turbo (or Apple voice), sentence by sentence
```

## Using it
- **Tap the touchpad** (or the action button): speak. It sends when you stop talking. Tap again to send right away.
- **Capture button**: same, with a photo from the camera ("what am I looking at?", "read this"). Words like "look"
  or "what is this" (or «κοίτα», «δες», «τι είναι αυτό») also bring in the camera after a plain tap, in either language.
- **Talk while it's talking** (or tap): it pauses and listens. If Claude decides you weren't talking to
  it, it carries on; otherwise what you said over it becomes the next question; just
  "stop" (or «σταμάτα») only stops it. Turn this off in Settings if it interrupts itself.
- **Always on** (button under the circle): it listens again after every reply, no press needed. Tap while nobody
  is talking to pause, tap again to resume.
  Everything it hears goes to Claude, including people nearby; Claude ignores what isn't meant for it.
- It remembers the conversation for 5 minutes (change it in Settings).

## Setup
1. Install Xcode 26.4+, plus `brew install xcodegen`.
2. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and fill in the Team ID and bundle ID.
3. `xcodegen generate`, then open `AIGlasses.xcodeproj` and Run on the iPhone (or use the commands below).
4. Meta AI app: Developer Mode must be on (Settings → App Info → tap the version 5 times). Meta AI allows one
   Developer Mode app at a time, so approving this app replaces any earlier one.
5. In the app: ⚙︎ → Claude API key (Console → API keys). Optionally an ElevenLabs key for a more natural voice.
   Then tap "Connect glasses" and approve in Meta AI.

## Settings
| Setting | Options |
|---|---|
| Language | English or Greek: what you speak and what Claude replies in. The app's screens stay in English. |
| Model | Haiku 5.5, Sonnet 5.5 (default), Opus 5.5 |
| Effort | Low (default), medium, high |
| Web search | On or off |
| Speak and listen on | Glasses (default) or iPhone (speaker and mic together; iOS can't split them) |
| Voice | Two ElevenLabs voices per language (English: George, Alice; Greek: Daniel, Sarah), or Apple's voice |
| Stop listening after | A 0.5, 0.8 (default), 1.1 or 1.6 second pause |
| Remembers for | 1, 5, 15 or 60 minutes |
| Talk over a reply to stop it | On (default) or off; uses echo cancellation |
| Use the camera when needed | On or off: on words like "look", or when Claude asks for a photo |
| Wider photos | On or off (default): real photos instead of video frames, which cut 12% off each side. The capture button always takes a real one |
| Photo ready for every question | On (default) or off: the camera starts when you speak and the photo stays on the phone unless it's needed. Faster, but uses more glasses battery |

```
xcodegen generate
xcodebuild -project AIGlasses.xcodeproj -scheme AIGlasses -destination "id=<iPhone UDID>" \
  -derivedDataPath .build -allowProvisioningUpdates build
xcrun devicectl device install app --device <iPhone UDID> .build/Build/Products/Debug-iphoneos/AIGlasses.app
```

## Beta: Claude Code on your computer (local network)
Instead of the API, the glasses can talk to a Claude Code session in a terminal on your Mac: what you say goes into
that session, and its replies come back through the glasses. It works only on the same Wi-Fi.

1. `brew install oven-sh/bun/bun`, then put the launcher on your PATH:
   `ln -s "$PWD/pc/claude-meta" /opt/homebrew/bin/claude-meta`
2. In any project folder run `claude-meta` (instead of `claude`; flags like `--continue` pass through). It prints the
   address and token. The first time, accept the "development channels" warning.
3. In the app: ⚙︎ → "Claude Code on PC" on, then fill in the address and token.

Claude can't ask for permission through the glasses: if it needs one, the question waits in the terminal. Start it
in a mode that suits what you'll ask (e.g. `claude-meta --permission-mode acceptEdits`). Photos land in
`~/.claude/channels/meta/inbox` and are removed after a day.

## Code (`App/Sources`)
| File | What it does |
|---|---|
| `Assistant.swift` | The flow: press → listen → Claude → speak, plus interrupting |
| `Glasses.swift` | Meta Wearables SDK: registration, buttons, camera on demand |
| `Listener.swift` | Speech to text (`en-US` or `el-GR`), ends on a pause |
| `Claude.swift` | Messages API over HTTP with streaming, web search, refusal fallback; English and Greek prompts |
| `Voice.swift` | Speaks each sentence as soon as it's written |
| `Audio.swift` | One audio engine for mic and playback over Bluetooth |
| `PC.swift` | Sends a turn to Claude Code on your computer (`pc/meta.ts`, started by `pc/claude-meta`) |
| `Settings.swift` | API keys (Keychain), language, model, voice and other options |

## Notes
- Defaults: English, Claude Sonnet 5.5 at low effort, ElevenLabs "George" (voices are listed in `Settings.swift`).
- API keys stay on the phone (Keychain, this device only) and are sent only to Anthropic and ElevenLabs.
- Photos are sent only for the question they were taken for and are not kept.
- Later: tools (mail, invoices, etc.) through a small MCP server on the Mac.
