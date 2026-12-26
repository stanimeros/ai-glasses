import AVFoundation
import Speech

/// Speech to text (Greek or English) with Apple's recognizer, streaming from the glasses mic.
/// Ends after a short pause, on a second press, or if nothing is said.
@MainActor
final class Listener {
    enum Failure: LocalizedError {
        case unavailable, notAuthorized
        var errorDescription: String? {
            switch self {
            case .unavailable: return "Speech recognition isn't available right now."
            case .notAuthorized: return "Allow microphone and speech recognition in Settings."
            }
        }
    }

    var onPartial: ((String) -> Void)?
    /// Silence after speech that ends the request.
    var pause: TimeInterval = 0.8
    /// Time to start talking before it gives up.
    var patience: TimeInterval = 7

    var language: Language = .english
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var timer: Task<Void, Never>?
    private var continuation: CheckedContinuation<String, Never>?
    private var text = ""

    static func authorize() async -> Bool {
        let speech = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        return speech && mic
    }

    var isListening: Bool { continuation != nil }
    /// Something was said since listening started.
    var hasHeard: Bool { isListening && !text.isEmpty }

    /// Listen until the user stops talking. Returns "" if nothing was said.
    func listen() async throws -> String {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { throw Failure.notAuthorized }
        if recognizer?.locale.identifier != language.locale {
            recognizer = SFSpeechRecognizer(locale: Locale(identifier: language.locale))
        }
        guard let recognizer, recognizer.isAvailable else { throw Failure.unavailable }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        self.request = request
        text = ""

        let audio = Audio.shared
        try audio.start()
        var input = audio.engine.inputNode
        input.removeTap(onBus: 0)
        // The capture button starts the glasses camera, which can change the Bluetooth mic's sample rate.
        // A tap in the old format raises an Objective-C exception that kills the app, so restart the engine first.
        // Echo cancellation resamples by itself, so then only the node's own two sides have to agree.
        let hardwareRate = audio.engine.inputNode.isVoiceProcessingEnabled
            ? input.inputFormat(forBus: 0).sampleRate : AVAudioSession.sharedInstance().sampleRate
        if input.outputFormat(forBus: 0).sampleRate != hardwareRate {
            guard !audio.isPlaying else { throw Failure.unavailable } // restarting would cut the reply
            Log.turn("Mic format changed (\(input.outputFormat(forBus: 0).sampleRate) → \(hardwareRate) Hz), restarting audio")
            try audio.restart()
            input = audio.engine.inputNode
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.sampleRate == input.inputFormat(forBus: 0).sampleRate else { throw Failure.unavailable }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let heard = result?.bestTranscription.formattedString
            let final = result?.isFinal ?? false
            Task { @MainActor in
                // A cancelled task still reports back; it must not end the next one.
                guard let self, self.request === request else { return }
                if let heard, !heard.isEmpty {
                    self.text = heard
                    self.onPartial?(heard)
                    self.restartTimer(self.pause)
                }
                if final || error != nil { self.finish() }
            }
        }

        return await withCheckedContinuation { c in
            continuation = c
            restartTimer(patience)
        }
    }

    /// End now and use what was heard so far.
    func finish() {
        timer?.cancel()
        timer = nil
        Audio.shared.engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        let c = continuation
        continuation = nil
        c?.resume(returning: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func restartTimer(_ seconds: TimeInterval) {
        timer?.cancel()
        timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.finish() }
        }
    }
}
