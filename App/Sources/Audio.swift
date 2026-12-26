import AVFoundation

/// One audio engine for everything: the mic tap for speech recognition and the player for replies,
/// both routed to the glasses over Bluetooth (HFP) when they're connected, or both on the iPhone.
@MainActor
final class Audio {
    static let shared = Audio()

    let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    /// ElevenLabs sends 16 kHz mono 16-bit PCM; the mixer converts to whatever the route wants.
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private(set) var lastRouteChange = Date()
    /// iPhone speaker and mic. iOS can't split them: Bluetooth HFP carries the glasses' mic and speakers together.
    private(set) var usePhone = false
    /// Removes the app's own voice from the mic, so it can listen while it talks.
    private(set) var cancelEcho = false
    var isPlaying: Bool { pending > 0 }
    /// Paused mid-reply; more audio can still be queued.
    var held = false {
        didSet {
            guard held != oldValue, engine.isRunning else { return }
            if held { player.pause() } else { player.play() }
        }
    }
    var onRouteChange: (() -> Void)?
    private var pending = 0
    private var drained: [CheckedContinuation<Void, Never>] = []

    var hasGlassesMic: Bool {
        AVAudioSession.sharedInstance().currentRoute.inputs.contains { $0.portType == .bluetoothHFP }
    }

    var routeName: String {
        guard let input = AVAudioSession.sharedInstance().currentRoute.inputs.first else { return "No mic" }
        return input.portType == .builtInMic ? "iPhone" : Self.isGlasses(input) ? "Glasses" : input.portName
    }

    private init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                Audio.shared.lastRouteChange = Date()
                Audio.shared.preferGlassesMic()
                Audio.shared.onRouteChange?()
            }
        }
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
            Task { @MainActor in try? Audio.shared.start() }
        }
    }

    func activate() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .voiceChat,
                          options: usePhone ? [.defaultToSpeaker] : [.allowBluetoothHFP, .defaultToSpeaker])
        try s.setActive(true)
        preferGlassesMic()
        if engine.inputNode.isVoiceProcessingEnabled != cancelEcho {
            engine.stop() // it can only change while stopped
            try engine.inputNode.setVoiceProcessingEnabled(cancelEcho)
            if cancelEcho {
                // Apple's voice plays outside the engine and would be turned down as "other audio".
                engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            }
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil) // the output format changed too
        }
        try start()
    }

    /// Change where sound goes and echo cancellation. Nothing may be listening or playing.
    func activate(usePhone: Bool, cancelEcho: Bool) throws {
        self.usePhone = usePhone
        self.cancelEcho = cancelEcho
        engine.stop()
        engine.reset()
        if usePhone { try? AVAudioSession.sharedInstance().setPreferredInput(nil) }
        try activate()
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

    /// The glasses among the Bluetooth headsets, so AirPods don't take over. Any headset if none looks like glasses.
    private static func isGlasses(_ port: AVAudioSessionPortDescription) -> Bool {
        let name = port.portName.lowercased()
        return port.portType == .bluetoothHFP && ["ray-ban", "rayban", "meta", "oakley"].contains { name.contains($0) }
    }

    func preferGlassesMic() {
        let s = AVAudioSession.sharedInstance()
        let inputs = s.availableInputs ?? []
        guard !usePhone, let glasses = inputs.first(where: Self.isGlasses) ?? inputs.first(where: { $0.portType == .bluetoothHFP }),
              s.currentRoute.inputs.first?.uid != glasses.uid else { return }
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
        if !held && !player.isPlaying { player.play() }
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
        held = false
        player.stop()
        pending = 0
        drained.forEach { $0.resume() }
        drained.removeAll()
        player.play()
    }
}
