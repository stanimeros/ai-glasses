import Foundation
import Security

/// The language you speak in and Claude replies in (the screens are English only).
enum Language: String, CaseIterable, Identifiable {
    case greek = "el", english = "en"
    var id: String { rawValue }
    var name: String { self == .greek ? "Greek" : "English" }
    /// Speech recognition and Apple voice.
    var locale: String { self == .greek ? "el-GR" : "en-US" }
}

/// Claude models offered in Settings.
enum ClaudeModel: String, CaseIterable, Identifiable {
    case haiku = "claude-haiku-5-5"
    case sonnet = "claude-sonnet-5-5"
    case opus = "claude-opus-5-5"
    var id: String { rawValue }

    var name: String {
        switch self {
        case .haiku: return "Haiku 5.5"
        case .sonnet: return "Sonnet 5.5"
        case .opus: return "Opus 5.5"
        }
    }

    var note: String {
        switch self {
        case .haiku: return "Fastest and cheapest"
        case .sonnet: return "Balance of speed and quality"
        case .opus: return "Smarter, a bit slower"
        }
    }

    /// Server-side refusal fallback; Haiku has none.
    var hasFallback: Bool { self != .haiku }
}

enum Effort: String, CaseIterable, Identifiable {
    case low, medium, high
    var id: String { rawValue }
    var name: String {
        switch self {
        case .low: return "Low (faster)"
        case .medium: return "Medium"
        case .high: return "High (more careful)"
        }
    }
}

/// A voice to pick in Settings: Apple's built-in voice or an ElevenLabs voice.
struct VoiceOption: Identifiable, Hashable {
    let id: String
    let name: String

    static let apple = VoiceOption(id: "apple", name: "Apple")

    /// Two ElevenLabs voices per language (all multilingual, through Eleven v4 Turbo).
    static func elevenLabs(for language: Language) -> [VoiceOption] {
        switch language {
        case .greek:
            return [VoiceOption(id: "onwK4e9ZLuTAKqWW03F9", name: "Daniel (male)"),
                    VoiceOption(id: "EXAVITQu4vr4xnSDxMaL", name: "Sarah (female)")]
        case .english:
            return [VoiceOption(id: "JBFqnCBsd6RMkjVDRZzb", name: "George (male, British)"),
                    VoiceOption(id: "Xb7hH8MSUJpSbSDYk0k2", name: "Alice (female, British)")]
        }
    }
}

/// API keys in the Keychain (this device only); everything else in UserDefaults.
@MainActor
final class Settings: ObservableObject {
    @Published var anthropicKey: String { didSet { Keychain.set(anthropicKey, for: "anthropic") } }
    @Published var elevenLabsKey: String { didSet { Keychain.set(elevenLabsKey, for: "elevenlabs") } }
    /// Send to a Claude Code session on a computer on the same Wi-Fi (`pc/claude-meta`) instead of the API.
    @Published var usePC: Bool { didSet { save(usePC, "usePC") } }
    @Published var pcAddress: String { didSet { save(pcAddress, "pcAddress") } }
    @Published var pcToken: String { didSet { Keychain.set(pcToken, for: "pc") } }

    @Published var language: Language { didSet { save(language.rawValue, "language") } }
    @Published var model: ClaudeModel { didSet { save(model.rawValue, "model") } }
    @Published var effort: Effort { didSet { save(effort.rawValue, "effort") } }
    @Published var webSearch: Bool { didSet { save(webSearch, "webSearch") } }
    /// Voice per language: "apple" or an ElevenLabs voice ID.
    @Published var voiceGreek: String { didSet { save(voiceGreek, "voice.el") } }
    @Published var voiceEnglish: String { didSet { save(voiceEnglish, "voice.en") } }
    /// Minutes of quiet after which the conversation is forgotten.
    @Published var memoryMinutes: Int { didSet { save(memoryMinutes, "memoryMinutes") } }
    /// Seconds of silence that end a question.
    @Published var pause: Double { didSet { save(pause, "pause") } }
    /// Words like "look" bring in the camera after a plain tap.
    @Published var lookWords: Bool { didSet { save(lookWords, "lookWords") } }
    /// Have a photo ready for every question; it's only sent if the question needs it.
    @Published var cameraReady: Bool { didSet { save(cameraReady, "cameraReady") } }
    /// Real photos for every question, not only from the capture button: wider, about 2 s slower.
    @Published var widePhotos: Bool { didSet { save(widePhotos, "widePhotos") } }
    /// Keep listening after every reply, without a press.
    @Published var alwaysOn: Bool { didSet { save(alwaysOn, "alwaysOn") } }
    /// Talking over a reply stops it (needs echo cancellation).
    @Published var talkOver: Bool { didSet { save(talkOver, "talkOver") } }
    /// Use the iPhone's speaker and mic instead of the glasses'.
    @Published var phoneAudio: Bool { didSet { save(phoneAudio, "phoneAudio") } }

    init() {
        let d = UserDefaults.standard
        anthropicKey = Keychain.get("anthropic") ?? ""
        elevenLabsKey = Keychain.get("elevenlabs") ?? ""
        usePC = d.object(forKey: "usePC") as? Bool ?? false
        pcAddress = d.string(forKey: "pcAddress") ?? ""
        pcToken = Keychain.get("pc") ?? ""
        language = d.string(forKey: "language").flatMap(Language.init) ?? .english
        model = d.string(forKey: "model").flatMap(ClaudeModel.init) ?? .sonnet
        effort = d.string(forKey: "effort").flatMap(Effort.init) ?? .low
        webSearch = d.object(forKey: "webSearch") as? Bool ?? true
        voiceGreek = d.string(forKey: "voice.el") ?? VoiceOption.elevenLabs(for: .greek)[0].id
        voiceEnglish = d.string(forKey: "voice.en") ?? VoiceOption.elevenLabs(for: .english)[0].id
        memoryMinutes = d.object(forKey: "memoryMinutes") as? Int ?? 5
        pause = d.object(forKey: "pause") as? Double ?? 0.8
        lookWords = d.object(forKey: "lookWords") as? Bool ?? true
        cameraReady = d.object(forKey: "cameraReady") as? Bool ?? true
        widePhotos = d.object(forKey: "widePhotos") as? Bool ?? false
        alwaysOn = d.object(forKey: "alwaysOn") as? Bool ?? false
        talkOver = d.object(forKey: "talkOver") as? Bool ?? true
        phoneAudio = d.object(forKey: "phoneAudio") as? Bool ?? false
    }

    /// The voice for the current language.
    var voice: String {
        get { language == .greek ? voiceGreek : voiceEnglish }
        set { if language == .greek { voiceGreek = newValue } else { voiceEnglish = newValue } }
    }

    private func save(_ value: Any, _ key: String) { UserDefaults.standard.set(value, forKey: key) }
}

/// Text in the chosen language: `"English"`.
enum L {
    static var language: Language {
        UserDefaults.standard.string(forKey: "language").flatMap(Language.init) ?? .english
    }
    static func t(_ greek: String, _ english: String) -> String { language == .greek ? greek : english }
}

enum Keychain {
    private static let service = "aiglasses"

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, for account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(trimmed.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}
