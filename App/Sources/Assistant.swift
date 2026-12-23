import Foundation
import UIKit

/// One press → listen → ask Claude → speak. A press while it's busy interrupts and listens again.
@MainActor
final class Assistant: ObservableObject {
    enum Phase: Equatable { case idle, listening, thinking, speaking }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var heard = ""
    @Published private(set) var answer = ""
    @Published private(set) var problem: String?
    /// The photo sent with the current question, and what has happened so far, for the screen.
    @Published private(set) var photo: UIImage?
    @Published private(set) var steps: [String] = []

    let settings = Settings()
    let glasses = Glasses()
    private let listener = Listener()
    private let voice = Voice()
    private var turn: Task<Void, Never>?
    /// Earlier turns as plain text; forgotten after a few quiet minutes.
    private var history: [[String: Any]] = []
    private var lastTurn = Date.distantPast
    private var lastLanguage: Language?

    /// Words that mean "look at this", so the camera is used even after a plain tap.
    private static func lookWords(_ language: Language) -> [String] {
        switch language {
        case .greek: return ["κοίτα", "βλέπω", "βλέπεις", "αυτό εδώ", "τι είναι αυτό", "διάβασε", "μετάφρασε", "αυτή η", "αυτός ο"]
        case .english: return ["look", "see", "this one", "what is this", "what's this", "read this", "translate", "in front of me"]
        }
    }

    init() {
        glasses.onTalk = { [weak self] in self?.press(look: false) }
        glasses.onLook = { [weak self] in self?.press(look: true) }
        listener.onPartial = { [weak self] in self?.heard = $0 }
        Task {
            if !(await Listener.authorize()) { problem = Listener.Failure.notAuthorized.errorDescription }
            do { try Audio.shared.activate() } catch { problem = "Audio" + ": \(error.localizedDescription)" }
            if glasses.isRegistered { glasses.connect() }
        }
    }

    func press(look: Bool = false) {
        switch phase {
        case .listening:
            listener.finish() // second press: done talking
        case .thinking, .speaking:
            turn?.cancel()
            voice.cancel()
            start(look: look)
        case .idle:
            start(look: look)
        }
    }

    private func start(look: Bool) {
        turn = Task { await run(look: look) }
    }

    private func run(look: Bool) async {
        problem = nil
        heard = ""
        answer = ""
        photo = nil
        steps = []
        let language = settings.language
        listener.language = language
        listener.pause = settings.pause
        // Capture button: take the photo now, at the moment of the press, while the user is still talking.
        let snapshot: Task<Data?, Never>? = look && glasses.status == .connected ? Task { await glasses.photo() } : nil
        phase = .listening
        Audio.shared.tone(rising: true)

        let text: String
        do { text = try await listener.listen() } catch {
            problem = error.localizedDescription
            phase = .idle
            return
        }
        Audio.shared.tone(rising: false)
        let t0 = Date()
        Log.turn("Heard: «\(text)»")
        if !text.isEmpty { steps.append("Heard") }
        guard !Task.isCancelled else { return }
        guard !text.isEmpty else { phase = .idle; return }

        phase = .thinking
        let lower = text.lowercased()
        let wantsImage = look || (settings.lookWords && Self.lookWords(language).contains { lower.contains($0) })
        var image = await snapshot?.value
        if image == nil && wantsImage && glasses.status == .connected { image = await glasses.photo() }
        if let image { photo = UIImage(data: image); steps.append("Photo" + " \(image.count / 1024) KB") }
        if wantsImage { Log.turn("Photo: \(image.map { "\($0.count / 1024) KB" } ?? "none") after \(Log.ms(t0))") }

        // A language switch also starts a fresh conversation.
        if Date().timeIntervalSince(lastTurn) > Double(settings.memoryMinutes) * 60 || language != lastLanguage { history.removeAll() }
        lastLanguage = language
        let claude = Claude(apiKey: settings.anthropicKey, model: settings.model, language: language,
                            effort: settings.effort, webSearch: settings.webSearch)
        voice.elevenLabsKey = settings.elevenLabsKey
        voice.voiceID = settings.voice
        voice.language = language
        voice.begin()
        voice.firstAudio = { Log.turn("First audio after \(Log.ms(t0))") }
        var firstText = true
        let usePC = settings.usePC
        steps.append(usePC ? "Sent to PC" : "Sent to Claude")
        let onText: @MainActor (String) -> Void = { [weak self] chunk in
            guard let self, !Task.isCancelled else { return }
            if firstText {
                firstText = false
                Log.turn("First text after \(Log.ms(t0)) (\(usePC ? "PC" : claude.model.rawValue))")
                self.steps.append("Answering" + " (\(Log.ms(t0)))")
            }
            self.answer += chunk
            self.voice.add(chunk)
            if self.phase == .thinking { self.phase = .speaking }
        }

        do {
            let reply: String
            if usePC {
                // The session on the computer keeps its own context, so no history here.
                reply = try await PC(address: settings.pcAddress, token: settings.pcToken, language: language)
                    .reply(text: text, image: image, onText: onText)
            } else {
                reply = try await claude.reply(history: history, text: text, image: image, onSearch: { [weak self] in
                    self?.steps.append("Searching the web")
                }, onText: onText)
            }
            guard !Task.isCancelled else { return }
            // Keep the photo out of history: it's large and only mattered for this question.
            if !usePC { history += [["role": "user", "content": text], ["role": "assistant", "content": reply]] }
            lastTurn = Date()
            Log.turn("Reply done after \(Log.ms(t0)): \(reply)")
            phase = .speaking
            await voice.end()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            history.removeAll()
            Log.turn("Error: \(error)")
            problem = error.localizedDescription
            voice.cancel()
            voice.begin()
            voice.add(usePC
                      ? L.t("Δεν βρίσκω το Claude Code στον υπολογιστή.", "I can't reach Claude Code on the computer.")
                      : settings.anthropicKey.isEmpty
                      ? L.t("Δεν έχεις βάλει κλειδί για το Claude.", "You haven't added a Claude API key.")
                      : L.t("Κάτι πήγε στραβά, δοκίμασε ξανά.", "Something went wrong, try again."))
            await voice.end()
        }
        if !Task.isCancelled { phase = .idle }
    }
}

enum Log {
    static func turn(_ message: String) { print("[AG] \(message)") }
    static func ms(_ since: Date) -> String { "\(Int(Date().timeIntervalSince(since) * 1000)) ms" }
}
