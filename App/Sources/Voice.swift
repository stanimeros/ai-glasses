import AVFoundation

/// Speaks the reply sentence by sentence while Claude is still writing it.
/// ElevenLabs v4 Turbo (multilingual, low latency) when there's a key and an ElevenLabs voice is chosen,
/// otherwise Apple's voice for the language.
@MainActor
final class Voice: NSObject, AVSpeechSynthesizerDelegate {
    var elevenLabsKey = ""
    /// "apple" or an ElevenLabs voice ID (see `VoiceOption`).
    var voiceID = VoiceOption.apple.id
    var language: Language = .english
    /// Called once per reply when the first sound is queued (for timing logs).
    var firstAudio: (() -> Void)?

    private var buffer = ""
    /// The first piece of a reply is cut at the first comma, so the voice starts sooner.
    private var firstPiece = true
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var finished = false
    private var done: CheckedContinuation<Void, Never>?
    private let apple = AVSpeechSynthesizer()
    private var appleDone: CheckedContinuation<Void, Never>?

    override init() {
        super.init()
        apple.delegate = self
    }

    /// Start a new reply.
    func begin() {
        cancel()
        finished = false
        firstPiece = true
        worker = Task { await run() }
    }

    /// Feed streamed text; whole sentences go to the speech queue.
    func add(_ text: String) {
        buffer += text
        while let cut = Self.sentenceEnd(in: buffer, commaAfter: firstPiece ? 18 : 90) {
            firstPiece = false
            enqueue(String(buffer[..<cut]))
            buffer = String(buffer[cut...])
        }
    }

    /// No more text is coming; returns when everything has been spoken.
    func end() async {
        enqueue(buffer)
        buffer = ""
        finished = true
        await worker?.value
    }

    /// Pause or resume mid-sentence.
    func hold(_ on: Bool) {
        Audio.shared.held = on
        if on { apple.pauseSpeaking(at: .immediate) } else { apple.continueSpeaking() }
    }

    /// Stop talking now.
    func cancel() {
        worker?.cancel()
        worker = nil
        queue.removeAll()
        buffer = ""
        finished = true
        apple.stopSpeaking(at: .immediate)
        Audio.shared.stopPlayback()
    }

    private func enqueue(_ s: String) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { queue.append(t) }
    }

    private func run() async {
        while !Task.isCancelled {
            if queue.isEmpty {
                if finished { break }
                try? await Task.sleep(for: .milliseconds(30))
                continue
            }
            let sentence = queue.removeFirst()
            if elevenLabsKey.isEmpty || voiceID == VoiceOption.apple.id {
                await speakApple(sentence)
            } else if !(await streamElevenLabs(sentence)) {
                await speakApple(sentence) // network or quota problem: don't go silent
            }
        }
        if !Task.isCancelled { await Audio.shared.waitUntilPlayed() }
    }

    /// Streams PCM into the player as it arrives, so the first words play within a few hundred ms.
    /// Returns without waiting for playback, so the next sentence is fetched while this one plays.
    /// Eleven v4 Turbo: native-sounding accent in Greek, ~100 ms. Flash v2.5 if v4 Turbo is refused.
    private static var models = ["eleven_v4_turbo", "eleven_flash_v2_5"]

    private func streamElevenLabs(_ text: String) async -> Bool {
        if await streamElevenLabs(text, model: Self.models[0]) { return true }
        guard Self.models.count > 1, !Task.isCancelled else { return false }
        print("[AG] ElevenLabs \(Self.models[0]) failed, using \(Self.models[1])")
        Self.models.removeFirst()
        return await streamElevenLabs(text, model: Self.models[0])
    }

    private func streamElevenLabs(_ text: String, model: String) async -> Bool {
        var request = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceID)/stream?output_format=pcm_16000")!)
        request.httpMethod = "POST"
        request.setValue(elevenLabsKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "text": text, "model_id": model, "language_code": language.rawValue,
        ])
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                var raw = ""
                for try await line in bytes.lines { raw += line }
                print("[AG] ElevenLabs HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0): \(raw.prefix(300))")
                return false
            }
            var chunk = Data()
            chunk.reserveCapacity(4800)
            for try await byte in bytes {
                if Task.isCancelled { return true }
                chunk.append(byte)
                if chunk.count >= 4800 { // 0.15 s of audio
                    firstAudio?(); firstAudio = nil
                    Audio.shared.enqueue(pcm16: chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            if chunk.count >= 2 { Audio.shared.enqueue(pcm16: chunk.prefix(chunk.count & ~1)) }
            return true
        } catch {
            print("[Voice] ElevenLabs failed: \(error)")
            return false
        }
    }

    private func speakApple(_ text: String) async {
        await Audio.shared.waitUntilPlayed()
        let u = AVSpeechUtterance(string: text)
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == language.locale }
        u.voice = voices.max(by: { $0.quality.rawValue < $1.quality.rawValue }) ?? AVSpeechSynthesisVoice(language: language.locale)
        firstAudio?(); firstAudio = nil
        await withCheckedContinuation { c in
            appleDone = c
            apple.speak(u)
        }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        Task { @MainActor in self.appleDone?.resume(); self.appleDone = nil }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        Task { @MainActor in self.appleDone?.resume(); self.appleDone = nil }
    }

    /// End of the first sentence worth speaking on its own: ". ", "! ", "; " (Greek question mark), "? ",
    /// a newline, or a comma once the text is long enough that waiting would add delay.
    static func sentenceEnd(in s: String, commaAfter: Int) -> String.Index? {
        var i = s.startIndex
        var count = 0
        while i < s.endIndex {
            let c = s[i]
            let next = s.index(after: i)
            count += 1
            if c == "\n" && count > 1 { return next }
            if ".!?;·".contains(c), next < s.endIndex, s[next] == " ", count > 3 { return next }
            if c == ",", next < s.endIndex, s[next] == " ", count > commaAfter { return next }
            i = next
        }
        return nil
    }
}
