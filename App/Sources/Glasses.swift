import Accelerate
import Foundation
import UIKit
import MWDATCore
import MWDATCamera
import MWDATInputs

/// The glasses through Meta's Wearables SDK (DAT 1.1): registration, buttons and the camera.
/// Audio doesn't go through the SDK: the glasses are a normal Bluetooth headset for that.
@MainActor
final class Glasses: ObservableObject {
    enum Status: Equatable { case off, needsApproval, connecting, connected, failed(String) }

    @Published private(set) var status: Status = .off { didSet { if status != oldValue { print("[AG] Glasses: \(status)") } } }
    @Published private(set) var battery: Int?

    /// Touchpad tap or action button: talk.
    var onTalk: (() -> Void)?
    /// Capture button: look and talk.
    var onLook: (() -> Void)?

    private var selector: AutoDeviceSelector?
    private var session: DeviceSession?
    private var inputs: Inputs?
    private var camera: Camera?
    /// The last camera while it shuts down; the glasses refuse a new one until it has.
    private var closingCamera: Camera?
    private var startingCamera = false
    /// The last second or so of video, oldest first.
    private var recentFrames: [UIImage] = []
    private var framesSinceStart = 0
    private var cameraIdle: Task<Void, Never>?
    private var tasks: [Task<Void, Never>] = []
    private let sessionTokens = ListenerTokenBag()
    private let cameraTokens = ListenerTokenBag()
    private var batteryToken: (any AnyListenerToken)?
    private var attempts = 0

    static let wifiVideo = (Bundle.main.object(forInfoDictionaryKey: "AGWiFiStreaming") as? String)?.uppercased() == "YES"

    var isRegistered: Bool { Wearables.shared.registrationState == .registered }

    /// Connect, registering with the Meta AI app first if needed.
    func connect() {
        guard selector == nil else { return }
        guard isRegistered else {
            status = .needsApproval
            tasks.append(Task {
                for await state in Wearables.shared.registrationStateStream() where state == .registered {
                    self.status = .off
                    self.connect()
                    break
                }
            })
            Task { try? await Wearables.shared.startRegistration() } // opens Meta AI to approve
            return
        }
        status = .connecting
        let selector = AutoDeviceSelector(wearables: Wearables.shared)
        self.selector = selector
        tasks.append(Task {
            for await device in selector.activeDeviceStream() {
                guard let device else { continue }
                self.watchBattery(device)
                if self.session == nil {
                    await self.waitForAudio()
                    if self.session == nil, self.selector === selector { self.startSession(selector) }
                }
            }
        })
    }

    func disconnect() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        stopCamera()
        inputs = nil
        sessionTokens.clear()
        session?.stop()
        session = nil
        selector = nil
        attempts = 0
        status = .off
    }

    /// Meta: the Bluetooth (HFP) audio route has to settle before the session starts.
    private func waitForAudio() async {
        if Audio.shared.usePhone { return }
        for _ in 0..<16 {
            if Audio.shared.hasGlassesMic && Date().timeIntervalSince(Audio.shared.lastRouteChange) >= 2 { return }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func watchBattery(_ id: DeviceIdentifier) {
        guard let device = Wearables.shared.deviceForIdentifier(id) else { return }
        battery = device.batteryLevel
        batteryToken = device.addDeviceStateListener { [weak self] state in
            Task { @MainActor in self?.battery = state.batteryLevel }
        }
    }

    private func startSession(_ selector: AutoDeviceSelector) {
        attempts += 1
        do {
            let session = try Wearables.shared.createSession(deviceSelector: selector)
            self.session = session
            session.statePublisher.listen { [weak self] (state: DeviceSessionState) in
                Task { @MainActor in self?.sessionChanged(state) }
            }.store(in: sessionTokens)
            session.errorPublisher.listen { [weak self] (error: DeviceSessionError) in
                Task { @MainActor in
                    if error == .datAppOnTheGlassesUpdateRequired {
                        try? await Wearables.shared.openDATGlassesAppUpdate()
                    }
                    self?.status = .failed(error.localizedDescription)
                }
            }.store(in: sessionTokens)
            try session.start()
        } catch {
            session = nil
            sessionTokens.clear()
            status = .failed(error.localizedDescription)
        }
    }

    private func sessionChanged(_ state: DeviceSessionState) {
        switch state {
        case .started:
            attempts = 0
            status = .connected
            if let session { startInputs(session) }
        case .stopped:
            stopCamera()
            inputs = nil
            session = nil
            sessionTokens.clear()
            guard let selector, attempts < 4 else {
                status = .failed("The glasses keep disconnecting. Switch them off and on again.")
                return
            }
            status = .connecting
            Task {
                try? await Task.sleep(for: .seconds(3))
                await self.waitForAudio()
                if self.session == nil, self.selector === selector { self.startSession(selector) }
            }
        default:
            break
        }
    }

    private func startInputs(_ session: DeviceSession) {
        guard inputs == nil else { return }
        do {
            let config = InputsConfiguration(sources: [.captouch, .captureButton, .actionButton], consumeBack: false)
            guard let inputs = try session.addInputs(configuration: config) else { return }
            self.inputs = inputs
            tasks.append(Task {
                for await event in inputs.events {
                    print("[AG] Button: \(event)")
                    switch event {
                    case .capture(.shortPress, _, _), .capture(.doublePress, _, _): self.onLook?()
                    case .select, .button: self.onTalk?()
                    default: break
                    }
                }
            })
        } catch {
            print("[Glasses] Buttons unavailable: \(error)")
        }
    }

    // MARK: Camera (on demand; it drains the battery)

    /// What the user sees, as JPEG. Starts the camera, and again if it fails, for up to `timeout`.
    /// Normally a video frame, which is quick but cuts 12% off the left and right. `wide` takes a real photo: about 2 s more.
    func photo(wide: Bool = false, timeout: TimeInterval = 10) async -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        let settle = Self.wifiVideo ? 12 : 8 // skip the first frames while exposure settles
        var starts = 0
        while Date() < deadline, !Task.isCancelled {
            if framesSinceStart >= settle, let frame = sharpestFrame() {
                let image = wide ? await still() ?? frame : frame
                guard !Task.isCancelled else { return nil }
                stopCamera() // one photo per press; the camera drains the battery
                return Self.jpeg(image)
            }
            if camera == nil, !startingCamera {
                guard let session, session.state == .started, starts < 5 else { break }
                if starts > 0 {
                    print("[AG] Camera: trying again (\(starts))")
                    try? await Task.sleep(for: .milliseconds(500))
                }
                starts += 1
                await startCamera(session)
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        let image = sharpestFrame()
        if !Task.isCancelled { stopCamera() }
        return image.flatMap(Self.jpeg)
    }

    /// A real photo while the video runs, or nil if it doesn't come in time.
    private func still() async -> UIImage? {
        guard let camera else { return nil }
        var data: Data?
        let token = ListenerTokenBag()
        defer { token.clear() }
        camera.stream.photoDataPublisher.listen { (photo: PhotoData) in
            Task { @MainActor in data = photo.data }
        }.store(in: token)
        guard camera.stream.capturePhoto(format: .jpeg) else { return nil }
        let deadline = Date().addingTimeInterval(4)
        while data == nil, Date() < deadline, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(30)) }
        if data == nil { print("[AG] Camera: no wide photo, using the video") }
        return data.flatMap(UIImage.init)
    }

    /// Start the camera while the user is still talking, so `photo()` has a fresh frame at once.
    func warmCamera() {
        guard camera == nil, !startingCamera, let session, session.state == .started else { return }
        Task { await startCamera(session) }
    }

    /// Frames blur while the head or hand moves and clear up again within half a second, so don't just take the last one.
    private func sharpestFrame() -> UIImage? {
        // The first ones are from before the exposure settled.
        let settled = framesSinceStart < 24 ? recentFrames.suffix(2) : recentFrames.suffix(6)
        return settled.max { Self.sharpness($0) < Self.sharpness($1) }
    }

    /// How much neighbouring pixels differ. Only good for comparing frames of the same scene.
    private static func sharpness(_ image: UIImage) -> Float {
        let w = 360, h = 640
        var gray = [UInt8](repeating: 0, count: w * h)
        guard let cg = image.cgImage, let context = CGContext(
            data: &gray, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = vDSP.integerToFloatingPoint(gray, floatingPointType: Float.self)
        let across = vDSP.subtract(p[1...], p[..<(p.count - 1)])
        let down = vDSP.subtract(p[w...], p[..<(p.count - w)])
        return vDSP.meanSquare(across) + vDSP.meanSquare(down)
    }

    private static func jpeg(_ image: UIImage) -> Data? {
        let maxSide: CGFloat = 1280 // the camera's own size over Wi-Fi; small text needs all of it
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let scale = min(1, maxSide / max(pixels.width, pixels.height))
        // Real photos arrive on their side with a rotation flag, so those are always redrawn upright.
        guard scale < 1 || image.imageOrientation != .up else { return image.jpegData(compressionQuality: 0.7) }
        let target = CGSize(width: pixels.width * scale, height: pixels.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1 // the default is the screen's 3x, which made photos nine times too big
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
            .jpegData(compressionQuality: 0.7)
    }

    private func startCamera(_ session: DeviceSession) async {
        guard camera == nil, !startingCamera else { return }
        startingCamera = true
        defer { startingCamera = false }
        for _ in 0..<30 {
            guard let closingCamera, closingCamera.state != .stopped else { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        closingCamera = nil
        do {
            if try await Wearables.shared.checkPermissionStatus(.camera) != .granted {
                guard try await Wearables.shared.requestPermission(.camera) == .granted else { return }
            }
            let config = Self.wifiVideo
                ? StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 30)
                : StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 15)
            guard camera == nil, let camera = try session.addCamera(config: config) else { return }
            self.camera = camera
            framesSinceStart = 0
            recentFrames.removeAll()
            camera.stream.videoFramePublisher.listen { [weak self] (frame: VideoFrame) in
                guard let image = frame.makeUIImage() else { return }
                Task { @MainActor in
                    guard let self else { return }
                    self.framesSinceStart += 1
                    // Six frames, about 0.13 s apart.
                    guard self.framesSinceStart % (Self.wifiVideo ? 4 : 2) == 0 else { return }
                    self.recentFrames.append(image)
                    if self.recentFrames.count > 6 { self.recentFrames.removeFirst() }
                }
            }.store(in: cameraTokens)
            camera.stream.errorPublisher.listen { [weak self] (error: StreamError) in
                print("[Glasses] Camera error: \(error)")
                Task { @MainActor in self?.stopCamera() }
            }.store(in: cameraTokens)
            camera.stream.start()
            keepCameraAwake()
        } catch {
            print("[Glasses] Camera failed: \(error)")
        }
    }

    private func keepCameraAwake() {
        cameraIdle?.cancel()
        cameraIdle = Task {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { self.stopCamera() }
        }
    }

    private func stopCamera() {
        cameraIdle?.cancel()
        cameraTokens.clear()
        if let camera {
            camera.stop()
            closingCamera = camera
        }
        camera = nil
        recentFrames.removeAll()
        framesSinceStart = 0
    }
}
