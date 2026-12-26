import Combine
import Foundation
import UIKit

/// One press → listen → ask Claude → speak. A press while it's busy interrupts and listens again.
/// With `talkOver`, talking during a reply does the same, and what was said becomes the next question.
/// With `alwaysOn` it goes back to listening after every reply; a press while nobody is talking pauses it.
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
    /// Photo from the capture button for the current question.
    private var snapshot: Task<Data?, Never>?
    /// Listens during a reply; its value is what the user said over it.
    private var overheard: Task<String, Never>?
    /// The reply is paused while it's unclear whether the user is talking.
    private var holding = false
    /// An interrupted reply that can still carry on, if it turns out nobody was talking to Claude.
    private var paused: (turn: Task<Void, Never>, answer: String)?
    /// The question being answered, until it's in `history`.
    private var asking: String?
    /// A photo held on the phone in case Claude asks for one; dropped if it doesn't.
    private var spare: Task<Data?, Never>?
    private var watchers: Set<AnyCancellable> = []

    private enum Outcome { case done, silent, failed, denied, resumed }

    /// Words that mean "look at this", so the camera is used even after a plain tap.
    /// Both languages always count: people mix them, whatever the app is set to.
    /// Only the fast path: with the API, Claude can also ask for a photo itself.
    private static let lookWords = [
        "δες", "δεις", "δείτε", "αυτό εδώ", "τι είναι αυτό", "μπροστά μου", "αυτή η", "αυτός ο",
        "see", "this one", "what is this", "what's this", "read this", "in front of me",
    ].map(plainWords)
    private static let whatIs = ["τι είναι", "τι ειν", "what is", "what's", "what are"].map(plainWords)
    private static let pointers = ["αυτό", "αυτή", "αυτός", "αυτά", "εδώ", "εκεί", "this", "that", "these", "those"].map(plainWords)
    /// Beginnings of words, for all their forms (κοίτα, κοιτάξεις…).
    private static let lookStems = ["κοιτ", "βλέπ", "εικόν", "φωτογραφ", "διάβασ", "μετάφρασ", "look", "picture", "photo", "translat"]
        .map { String(plainWords($0).dropLast()) }

    /// Lowercase, no accents or punctuation, a space around every word, so only whole words match.
    private static func plainWords(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return " " + folded.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
    }

    static func asksToLook(_ text: String) -> Bool {
        let words = plainWords(text)
        if (lookWords + lookStems).contains(where: { words.contains($0) }) { return true }
        // "What is" and "this" in any order: «αυτό τι είναι», «τι είναι λίγο αυτό».
        return whatIs.contains { words.contains($0) } && pointers.contains { words.contains($0) }
    }

    init() {
        glasses.onTalk = { [weak self] in self?.press(look: false) }
        glasses.onLook = { [weak self] in self?.press(look: true) }
        listener.onPartial = { [weak self] in self?.partial($0) }
        Task {
            if !(await Listener.authorize()) { problem = Listener.Failure.notAuthorized.errorDescription }
            do { try Audio.shared.activate(usePhone: settings.phoneAudio, cancelEcho: settings.talkOver) } catch { problem = "Audio" + ": \(error.localizedDescription)" }
            if glasses.isRegistered { glasses.connect() }
            if settings.alwaysOn && phase == .idle { start(look: false) }
        }
        // Published values arrive just before they're stored, so hop once before reading settings.
        settings.$alwaysOn.dropFirst().removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.alwaysOnChanged() }
        }.store(in: &watchers)
        settings.$phoneAudio.dropFirst().removeDuplicates().merge(with: settings.$talkOver.dropFirst().removeDuplicates())
            .sink { [weak self] _ in
                Task { @MainActor in self?.audioChanged() }
            }.store(in: &watchers)
    }

    private func alwaysOnChanged() {
        if settings.alwaysOn {
            if phase == .idle { start(look: false) }
        } else if phase == .listening {
            stop()
        }
    }

    private func audioChanged() {
        stop()
        do { try Audio.shared.activate(usePhone: settings.phoneAudio, cancelEcho: settings.talkOver) } catch { problem = "Audio: \(error.localizedDescription)" }
        if settings.alwaysOn { start(look: false) }
    }

    private func stop() {
        turn?.cancel()
        dropPaused()
        stopOverhearing()
        listener.finish()
        voice.cancel()
        phase = .idle
    }

    // MARK: Talking over a reply

    private static let stopWords = ["stop", "enough", "στοπ", "σταμάτα", "σταμάτησε", "φτάνει"].map(plainWords)
    private static let shortInterruptions = stopWords + ["wait", "no", "hey", "περίμενε", "όχι", "άκου", "άκουσε"].map(plainWords)

    /// The reply coming back through the mic: the same words in the same order. The last word may be half heard.
    static func isEcho(_ heard: String, reply: String) -> Bool {
        plainWords(reply).contains(plainWords(heard).dropLast())
    }

    /// Clearly the user: two words or more that aren't an echo, or one like "stop".
    static func isInterruption(_ heard: String, reply: String) -> Bool {
        guard !isEcho(heard, reply: reply) else { return false }
        let words = plainWords(heard)
        return words.split(separator: " ").count >= 2 || shortInterruptions.contains(words)
    }

    private func partial(_ text: String) {
        if phase == .speaking {
            guard overheard != nil else { return }
            if Self.isInterruption(text, reply: answer) {
                interrupt(text)
            } else if !holding, !Self.isEcho(text, reply: answer) {
                // Maybe the user: go quiet at the first word, then decide.
                Log.turn("Paused by: «\(text)»")
                holding = true
                voice.hold(true)
                warmCamera(for: text)
            }
            return
        }
        heard = text
        if phase == .listening { warmCamera(for: text) }
    }

    /// The camera needs about two seconds, so start it while the user is still talking.
    private func warmCamera(for text: String) {
        guard snapshot == nil, settings.lookWords, settings.cameraReady || Self.asksToLook(text) else { return }
        glasses.warmCamera()
    }

    private func interrupt(_ text: String) {
        guard let overheard else { return }
        Log.turn("Interrupted by: «\(text)»")
        if asking == nil, let turn {
            // The whole reply is here and only being spoken: pause it until Claude has decided.
            paused = (turn, answer)
            holding = true
            voice.hold(true)
        } else {
            holding = false
            keepPartialAnswer()
            voice.cancel()
        }
        phase = .listening
        start(look: false, hearing: overheard)
        partial(text)
    }

    private func overhear() {
        guard settings.talkOver, overheard == nil else { return }
        listener.patience = 50
        overheard = Task {
            while !Task.isCancelled {
                let began = Date()
                do {
                    let text = try await listener.listen()
                    if phase != .speaking || Task.isCancelled { return text }
                    // It went quiet for this, so never drop it, even one word like "why?". Claude decides if it was for it.
                    if holding, !text.isEmpty {
                        interrupt(text)
                        return text
                    }
                } catch {
                    Log.turn("Can't listen during the reply: \(error.localizedDescription)")
                    return ""
                }
                // Only silence or echo: carry on talking, and start clean.
                release()
                if Date().timeIntervalSince(began) < 1 { try? await Task.sleep(for: .seconds(1)) }
            }
            return ""
        }
    }

    /// The interruption was real: the paused reply is over.
    private func dropPaused() {
        guard let paused else { return }
        self.paused = nil
        holding = false
        paused.turn.cancel()
        voice.cancel()
    }

    /// It wasn't: carry on from the same word.
    private func resumePaused() -> Outcome {
        guard let paused else { return .silent }
        self.paused = nil
        turn = paused.turn
        answer = paused.answer
        asking = nil
        problem = nil
        phase = .speaking
        release()
        overhear()
        return .resumed
    }

    private func release() {
        guard holding else { return }
        holding = false
        voice.hold(false)
    }

    private func stopOverhearing() {
        guard let task = overheard else { return }
        overheard = nil
        task.cancel()
        listener.finish()
        release()
    }

    /// An interrupted answer still counts, so "no, I meant…" makes sense to Claude.
    private func keepPartialAnswer() {
        guard let asking, !answer.isEmpty, !settings.usePC else { return }
        history += [["role": "user", "content": asking], ["role": "assistant", "content": answer]]
        lastTurn = Date()
        self.asking = nil
    }

    func press(look: Bool = false) {
        switch phase {
        case .listening where settings.alwaysOn && look:
            takePhoto() // goes with the question being asked
        case .listening where settings.alwaysOn && !listener.hasHeard:
            stop() // pause; the next press listens again
        case .listening:
            listener.finish() // second press: done talking
        case .thinking, .speaking:
            keepPartialAnswer()
            voice.cancel()
            start(look: look)
        case .idle:
            start(look: look)
        }
    }

    /// `hearing`: the user is already talking, over the last reply.
    private func start(look: Bool, hearing: Task<String, Never>? = nil) {
        if hearing == nil { dropPaused(); stopOverhearing() } else { overheard = nil }
        if paused == nil { turn?.cancel() }
        asking = nil
        turn = Task {
            var began = Date()
            var outcome = await run(look: look, continuing: hearing != nil, beep: hearing == nil, hearing: hearing)
            if outcome == .resumed { return } // the earlier turn goes on, with its own loop
            while settings.alwaysOn, !Task.isCancelled, outcome != .denied {
                if outcome == .failed {
                    // For example a phone call took the mic.
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    try? Audio.shared.activate()
                } else if outcome == .silent, Date().timeIntervalSince(began) < 1 {
                    try? await Task.sleep(for: .seconds(1)) // the recognizer gave up at once: don't spin
                }
                guard !Task.isCancelled, settings.alwaysOn else { break }
                began = Date()
                outcome = await run(look: false, continuing: true, beep: outcome == .done)
                if outcome == .resumed { return }
            }
            if !Task.isCancelled { phase = .idle }
        }
    }

    private func takePhoto() {
        guard snapshot == nil, glasses.status == .connected else { return }
        snapshot = Task { await glasses.photo(wide: true) } // the user is still talking, so there's time
    }

    private func clearScreen() {
        problem = nil
        answer = ""
        photo = nil
        steps = []
    }

    /// `continuing`: listening again by itself, so the last answer stays on screen until something is said.
    private func run(look: Bool, continuing: Bool = false, beep: Bool = true,
                     hearing: Task<String, Never>? = nil) async -> Outcome {
        guard !Task.isCancelled else { return .silent }
        if !continuing {
            clearScreen()
            heard = ""
        }
        let language = settings.language
        listener.language = language
        listener.pause = settings.pause
        // Under a minute: Apple's limit for recognition that isn't on the device.
        listener.patience = settings.alwaysOn ? 50 : 7
        // Capture button: take the photo now, at the moment of the press, while the user is still talking.
        snapshot = nil
        spare?.cancel()
        spare = nil
        if look { takePhoto() }
        phase = .listening
        if beep { Audio.shared.tone(rising: true) }

        let text: String
        do {
            if let hearing { text = await hearing.value } else { text = try await listener.listen() }
        } catch {
            guard !Task.isCancelled else { return .silent }
            problem = error.localizedDescription
            phase = .idle
            if case Listener.Failure.notAuthorized = error { return .denied }
            return .failed
        }
        guard !Task.isCancelled else { return .silent }
        if text.isEmpty && paused != nil { return resumePaused() }
        if text.isEmpty && settings.alwaysOn { return .silent }
        if hearing != nil, Self.stopWords.contains(Self.plainWords(text)) { // just "stop": nothing to ask
            dropPaused()
            phase = .idle
            return .silent
        }
        if continuing { clearScreen() }
        if paused == nil { Audio.shared.tone(rising: false) } // a paused reply would hold it back
        let t0 = Date()
        Log.turn("Heard: «\(text)»")
        if !text.isEmpty { steps.append("Heard") }
        guard !text.isEmpty else { phase = .idle; return .silent }

        phase = .thinking
        let wantsImage = look || snapshot != nil || (settings.lookWords && Self.asksToLook(text))
        var image = await snapshot?.value
        if image == nil && wantsImage && glasses.status == .connected { image = await glasses.photo(wide: settings.widePhotos) }
        guard !Task.isCancelled else { return .silent } // pressed again while the camera was starting
        if let image { photo = UIImage(data: image); steps.append("Photo" + " \(image.count / 1024) KB") }
        if wantsImage { Log.turn("Photo: \(image.map { "\($0.count / 1024) KB" } ?? "none") after \(Log.ms(t0))") }

        // A language switch also starts a fresh conversation.
        if Date().timeIntervalSince(lastTurn) > Double(settings.memoryMinutes) * 60 || language != lastLanguage { history.removeAll() }
        lastLanguage = language
        let claude = Claude(apiKey: settings.anthropicKey, model: settings.model, language: language,
                            effort: settings.effort, webSearch: settings.webSearch)
        // Say so when the camera failed, or Claude answers as if nothing was asked of it.
        let question = wantsImage && image == nil ? text + "\n[The glasses camera gave no photo. Tell the user the camera failed.]" : text
        // Photos aren't kept in history, so say there was one; otherwise Claude later denies having seen it.
        let photoNote = "\n[A photo from the glasses came with this message.]"
        asking = image == nil ? text : text + photoNote
        answer = ""
        // Not before there's something to say: until then a paused reply may still carry on.
        let beginVoice: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.dropPaused()
            self.voice.elevenLabsKey = self.settings.elevenLabsKey
            self.voice.voiceID = self.settings.voice
            self.voice.language = language
            self.voice.begin()
            self.voice.firstAudio = { Log.turn("First audio after \(Log.ms(t0))") }
        }
        var firstText = true
        let usePC = settings.usePC
        let canLook = settings.lookWords && glasses.status == .connected && !wantsImage
        steps.append(usePC ? "Sent to PC" : "Sent to Claude")
        if canLook && settings.cameraReady && !usePC { spare = Task { await glasses.photo(wide: settings.widePhotos) } }
        defer { if !Task.isCancelled { spare = nil } } // not needed after all
        let takePhoto: @MainActor () async -> Data? = { [weak self] in
            guard let self else { return nil }
            Log.turn("Claude asked for a photo")
            var data = await self.spare?.value
            if data == nil && !Task.isCancelled { data = await self.glasses.photo(wide: self.settings.widePhotos) }
            guard !Task.isCancelled else { return nil }
            if let data {
                self.photo = UIImage(data: data)
                self.steps.append("Photo \(data.count / 1024) KB")
                self.asking = text + photoNote
            }
            Log.turn("Photo: \(data.map { "\($0.count / 1024) KB" } ?? "none") after \(Log.ms(t0))")
            return data
        }
        let onText: @MainActor (String) -> Void = { [weak self] chunk in
            guard let self, !Task.isCancelled else { return }
            if firstText {
                firstText = false
                beginVoice()
                Log.turn("First text after \(Log.ms(t0)) (\(usePC ? "PC" : claude.model.rawValue))")
                self.steps.append("Answering" + " (\(Log.ms(t0)))")
            }
            self.answer += chunk
            self.voice.add(chunk)
            if self.phase == .thinking {
                self.phase = .speaking
                self.overhear()
            }
        }

        do {
            let reply: String
            if usePC {
                // The session on the computer keeps its own context, so no history here.
                reply = try await PC(address: settings.pcAddress, token: settings.pcToken, language: language)
                    .reply(text: question, image: image, onText: onText)
            } else {
                reply = try await claude.reply(history: history, text: question, image: image, mayIgnore: continuing, takePhoto: canLook ? takePhoto : nil, onSearch: { [weak self] in
                    self?.steps.append("Searching the web")
                }, onText: onText)
            }
            guard !Task.isCancelled else { return .silent }
            // Keep the photo out of history: it's large and only mattered for this question.
            if !usePC { history += [["role": "user", "content": asking ?? text], ["role": "assistant", "content": reply]] }
            asking = nil
            lastTurn = Date()
            if firstText { beginVoice() } // an empty reply
            Log.turn("Reply done after \(Log.ms(t0)): \(reply)")
            phase = .speaking
            await voice.end()
        } catch is CancellationError {
            return .silent
        } catch is Claude.NotForMe {
            guard !Task.isCancelled else { return .silent }
            Log.turn("Not for Claude, \(paused == nil ? "ignored" : "carrying on") after \(Log.ms(t0))")
            asking = nil
            if paused != nil { return resumePaused() }
            steps.append("Ignored")
            phase = .idle
            return .silent
        } catch {
            guard !Task.isCancelled else { return .silent }
            history.removeAll()
            asking = nil
            Log.turn("Error: \(error)")
            problem = error.localizedDescription
            beginVoice()
            voice.add(usePC
                      ? L.t("Δεν βρίσκω το Claude Code στον υπολογιστή.", "I can't reach Claude Code on the computer.")
                      : settings.anthropicKey.isEmpty
                      ? L.t("Δεν έχεις βάλει κλειδί για το Claude.", "You haven't added a Claude API key.")
                      : L.t("Κάτι πήγε στραβά, δοκίμασε ξανά.", "Something went wrong, try again."))
            await voice.end()
        }
        if !Task.isCancelled {
            stopOverhearing()
            phase = .idle
        }
        return .done
    }
}

enum Log {
    static func turn(_ message: String) { print("[AG] \(message)") }
    static func ms(_ since: Date) -> String { "\(Int(Date().timeIntervalSince(since) * 1000)) ms" }
}
