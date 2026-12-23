import AVFoundation

/// One audio engine for everything: the mic tap for speech recognition and the player for replies,
/// both routed to the glasses over Bluetooth (HFP) when they're connected.
@MainActor
final class Audio {
    static let shared = Audio()

    let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    /// ElevenLabs sends 16 kHz mono 16-bit PCM; the mixer converts to whatever the route wants.
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private(set) var lastRouteChange = Date()
    private var pending = 0
    private var drained: [CheckedContinuation<Void, Never>] = []

    var hasGlassesMic: Bool {
        AVAudioSession.sharedInstance().currentRoute.inputs.contains { $0.portType == .bluetoothHFP }
    }

    var routeName: String {
        AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? "—"
    }

    private init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                Audio.shared.lastRouteChange = Date()
                Audio.shared.preferGlassesMic()
            }
        }
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
            Task { @MainActor in try? Audio.shared.start() }
        }
    }

    func activate() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .defaultToSpeaker])
        try s.setActive(true)
        preferGlassesMic()
        try start()
    }

    /// Picks up a new input format (e.g. after a Bluetooth route change).
    func restart() throws {
        engine.stop()
        engine.reset()
        try start()
    }

    func start() throws {
        guard !engine.isRunning else { return }
        _ = engine.inputNode // the input has to exist before the engine starts
        engine.prepare()
        try engine.start()
        player.play()
    }

    func preferGlassesMic() {
        let s = AVAudioSession.sharedInstance()
        guard !hasGlassesMic, let glasses = s.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) else { return }
        try? s.setPreferredInput(glasses)
    }

    // MARK: Playback

    /// Queue 16-bit little-endian PCM at 16 kHz. Plays right after whatever is already queued.
    func enqueue(pcm16 data: Data) {
        let frames = data.count / 2
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        let out = buffer.floatChannelData![0]
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { out[i] = Float(Int16(littleEndian: samples[i])) / 32768 }
        }
        schedule(buffer)
    }

    /// A short beep: rising when listening starts, falling when it stops.
    func tone(rising: Bool) {
        let duration = 0.09, rate = format.sampleRate
        let frames = AVAudioFrameCount(duration * rate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        let out = buffer.floatChannelData![0]
        let (f0, f1) = rising ? (660.0, 990.0) : (990.0, 660.0)
        var phase = 0.0
        for i in 0..<Int(frames) {
            let t = Double(i) / Double(frames)
            phase += 2 * .pi * (f0 + (f1 - f0) * t) / rate
            out[i] = Float(sin(phase) * 0.25 * sin(.pi * t)) // soft fade in and out
        }
        schedule(buffer)
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        try? start()
        if !player.isPlaying { player.play() }
        pending += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
            Task { @MainActor in Audio.shared.bufferDone() }
        }
    }

    private func bufferDone() {
        pending = max(0, pending - 1)
        if pending == 0 { drained.forEach { $0.resume() }; drained.removeAll() }
    }

    /// Returns when everything queued so far has played.
    func waitUntilPlayed() async {
        if pending == 0 { return }
        await withCheckedContinuation { drained.append($0) }
    }

    /// Cut the reply off (the user pressed again).
    func stopPlayback() {
        player.stop()
        pending = 0
        drained.forEach { $0.resume() }
        drained.removeAll()
        player.play()
    }
}
