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
    private var latestImage: UIImage?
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
                status = .failed("Τα γυαλιά αποσυνδέονται. Κλείσ' τα και άνοιξέ τα από τον διακόπτη.")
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

    /// Start the camera ahead of time so a frame is ready by the time the user stops talking.
    func warmCamera() {
        guard camera == nil, let session, session.state == .started else { keepCameraAwake(); return }
        Task { await startCamera(session) }
    }

    /// The newest frame as JPEG, waiting up to `timeout` for the camera to start.
    func photo(timeout: TimeInterval = 5) async -> Data? {
        warmCamera()
        let deadline = Date().addingTimeInterval(timeout)
        let settle = Self.wifiVideo ? 12 : 8 // skip the first frames while exposure settles
        while Date() < deadline {
            if framesSinceStart >= settle, let image = latestImage {
                stopCamera() // one photo per press; the camera drains the battery
                return Self.jpeg(image)
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        return latestImage.flatMap(Self.jpeg)
    }

    private static func jpeg(_ image: UIImage) -> Data? {
        // Claude doesn't need more than ~1100 px on the long side.
        let maxSide: CGFloat = 1100
        let size = image.size
        let scale = min(1, maxSide / max(size.width, size.height))
        guard scale < 1 else { return image.jpegData(compressionQuality: 0.7) }
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        return UIGraphicsImageRenderer(size: target).image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
            .jpegData(compressionQuality: 0.7)
    }

    private func startCamera(_ session: DeviceSession) async {
        guard camera == nil else { return }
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
            camera.stream.videoFramePublisher.listen { [weak self] (frame: VideoFrame) in
                guard let image = frame.makeUIImage() else { return }
                Task { @MainActor in
                    self?.latestImage = image
                    self?.framesSinceStart += 1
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
        camera?.stop()
        camera = nil
        latestImage = nil
        framesSinceStart = 0
    }
}
