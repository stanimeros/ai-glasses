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

    /// Words that mean "look at this", so the camera is used even after a plain tap.
    private static let lookWords = ["κοίτα", "βλέπω", "βλέπεις", "αυτό εδώ", "τι είναι αυτό", "διάβασε", "μετάφρασε", "αυτή η", "αυτός ο"]

    init() {
        glasses.onTalk = { [weak self] in self?.press(look: false) }
        glasses.onLook = { [weak self] in self?.press(look: true) }
        listener.onPartial = { [weak self] in self?.heard = $0 }
        Task {
            if !(await Listener.authorize()) { problem = Listener.Failure.notAuthorized.errorDescription }
            do { try Audio.shared.activate() } catch { problem = "Ήχος: \(error.localizedDescription)" }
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
        if !text.isEmpty { steps.append("Άκουσα") }
        guard !Task.isCancelled else { return }
        guard !text.isEmpty else { phase = .idle; return }

        phase = .thinking
        let lower = text.lowercased()
        let wantsImage = look || Self.lookWords.contains { lower.contains($0) }
        var image = await snapshot?.value
        if image == nil && wantsImage && glasses.status == .connected { image = await glasses.photo() }
        if let image { photo = UIImage(data: image); steps.append("Φωτογραφία \(image.count / 1024) KB") }
        if wantsImage { Log.turn("Photo: \(image.map { "\($0.count / 1024) KB" } ?? "none") after \(Log.ms(t0))") }

        if Date().timeIntervalSince(lastTurn) > 5 * 60 { history.removeAll() }
        let claude = Claude(apiKey: settings.anthropicKey)
        voice.elevenLabsKey = settings.elevenLabsKey
        voice.begin()
        voice.firstAudio = { Log.turn("First audio after \(Log.ms(t0))") }
        var firstText = true
        steps.append("Στάλθηκε στο Claude")

        do {
            let reply = try await claude.reply(history: history, text: text, image: image, onSearch: { [weak self] in
                self?.steps.append("Ψάχνει στο web")
            }) { [weak self] chunk in
                guard let self, !Task.isCancelled else { return }
                if firstText {
                    firstText = false
                    Log.turn("First text after \(Log.ms(t0)) (\(Claude.model))")
                    self.steps.append("Απαντά (\(Log.ms(t0)))")
                }
                self.answer += chunk
                self.voice.add(chunk)
                if self.phase == .thinking { self.phase = .speaking }
            }
            guard !Task.isCancelled else { return }
            // Keep the photo out of history: it's large and only mattered for this question.
            history += [["role": "user", "content": text], ["role": "assistant", "content": reply]]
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
            voice.add(settings.anthropicKey.isEmpty ? "Δεν έχεις βάλει κλειδί για το Claude." : "Κάτι πήγε στραβά, δοκίμασε ξανά.")
            await voice.end()
        }
        if !Task.isCancelled { phase = .idle }
    }
}

enum Log {
    static func turn(_ message: String) { print("[AG] \(message)") }
    static func ms(_ since: Date) -> String { "\(Int(Date().timeIntervalSince(since) * 1000)) ms" }
}
