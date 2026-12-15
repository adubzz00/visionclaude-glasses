import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera
import MWDATInputs

@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false
    /// Glasses battery percent and charging, live from the SDK (nil until known).
    @Published var batteryLevel: Int?
    @Published var isCharging: Bool = false
    private var batteryToken: (any AnyListenerToken)?

    // DAT SDK 1.x: DeviceSession -> Camera -> Stream
    private var deviceSession: DeviceSession?
    private var camera: Camera?
    private var inputs: Inputs?
    private var inputsTask: Task<Void, Never>?
    /// Called on the main actor when a glasses button or touchpad press should
    /// start listening (capture button press, touchpad tap, action button).
    var onTalkPressed: ((String) -> Void)?
    /// Called when the capture button is double-pressed: look (camera) and listen.
    var onLookPressed: ((String) -> Void)?
    /// The camera only runs on demand (double press, or a request that needs to see).
    @Published private(set) var cameraOn = false
    private var framesSinceStart = 0
    private var cameraStarting = false
    private var cameraAfterRestart = false
    private var lastCameraSessionRestart = Date.distantPast
    private var cameraStartBegan = Date.distantPast
    private var cameraIdleTimer: Timer?
    private var clip: ClipRecorder?
    private var photoWaiter: ((Data?) -> Void)?
    private var photoRequest = 0
    private static let cameraIdleSeconds: TimeInterval = 10
    private var deviceSelector: AutoDeviceSelector?
    private let sessionTokens = ListenerTokenBag()
    private let streamTokens = ListenerTokenBag()
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    /// start() was asked for before registration finished; resume once registered.
    private var startAfterRegistration = false

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                switch state {
                case .registered:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    print("[RayBan] Registration complete")
                    if self.startAfterRegistration {
                        self.startAfterRegistration = false
                        try? self.start()
                    }
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .available, .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
                @unknown default:
                    break
                }
            }
        }

        // Check current state
        let currentState = wearables.registrationState
        switch currentState {
        case .registered:
            isRegistered = true
            registrationState = "registered"
        case .registering:
            registrationState = "registering"
        case .available, .unavailable:
            registrationState = "unregistered"
        @unknown default:
            break
        }
    }

    func register() async {
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard !isRunning, deviceSelector == nil else { return }

        let wearables = Wearables.shared
        if wearables.registrationState == .registered {
            isRegistered = true
            registrationState = "registered"
        }
        guard isRegistered else {
            print("[RayBan] Not registered (state: \(wearables.registrationState)) — starting registration first")
            connectionStatus = .error("Approve VisionClaude in the Meta AI app (Settings → Connect Glasses via Meta AI).")
            startAfterRegistration = true
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        let selector = AutoDeviceSelector(wearables: wearables)
        deviceSelector = selector

        // Create the session only once the selector has an active device;
        // creating it earlier fails with noEligibleDevice.
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                self.hasActiveDevice = device != nil
                self.glassesName = device != nil ? "Ray-Ban Meta" : "No Device"
                print("[RayBan] Active device: \(device != nil)")
                if let id = device { self.logDevice(id); self.watchBattery(id) }
                if device != nil && self.deviceSession == nil {
                    await self.waitForAudioToSettle()
                    if self.deviceSession == nil, self.deviceSelector === selector {
                        self.startSession(with: selector)
                    }
                }
            }
        }
    }

    private var sessionAttempts = 0

    /// True when the app was built with VC_WIFI_STREAMING = YES (Config/Local.xcconfig). Xcode writes the
    /// value into Info.plist (VCWiFiStreaming) along with the `_bonjour._tcp` service Meta's SDK needs.
    static let usesWiFiStreaming: Bool =
        (Bundle.main.object(forInfoDictionaryKey: "VCWiFiStreaming") as? String)?.uppercased() == "YES"

    /// Meta: "the HFP route must be settled before the stream starts."
    /// Wait until the glasses mic is the input and the route has been quiet for 2s (max ~8s).
    private func waitForAudioToSettle() async {
        let audio = AudioSessionManager.shared
        for _ in 0..<16 {
            if audio.hasGlassesMic && Date().timeIntervalSince(audio.lastRouteChange) >= 2.0 { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        print("[RayBan] Audio settled (glasses mic: \(audio.hasGlassesMic)) — starting session")
    }

    private func watchBattery(_ id: DeviceIdentifier) {
        guard let d = Wearables.shared.deviceForIdentifier(id) else { return }
        batteryLevel = d.batteryLevel
        isCharging = d.chargingState == .charging
        print("[RayBan] Battery: \(d.batteryLevel.map { "\($0)%" } ?? "unknown")\(isCharging ? " (charging)" : "")")
        batteryToken = d.addDeviceStateListener { [weak self] state in
            Task { @MainActor [weak self] in
                self?.batteryLevel = state.batteryLevel
                self?.isCharging = state.chargingState == .charging
            }
        }
    }

    private func logDevice(_ id: DeviceIdentifier) {
        guard let d = Wearables.shared.deviceForIdentifier(id) else {
            print("[RayBan] Device \(id): no metadata"); return
        }
        let compat = d.compatibility()
        print("[RayBan] Device '\(d.nameOrId())' type=\(d.deviceType()) link=\(d.linkState) compatibility=\(compat)")
        switch compat {
        case .deviceUpdateRequired:
            connectionStatus = .error("Glasses firmware update required — update them in the Meta AI app.")
        case .sdkUpdateRequired:
            connectionStatus = .error("Meta SDK update required for these glasses.")
        default: break
        }
    }

    private func startSession(with selector: AutoDeviceSelector) {
        sessionAttempts += 1
        let wearables = Wearables.shared
        do {
            let session = try wearables.createSession(deviceSelector: selector)
            deviceSession = session
            session.statePublisher.listen { [weak self] (state: DeviceSessionState) in
                Task { @MainActor [weak self] in self?.handleSessionState(state) }
            }.store(in: sessionTokens)
            session.errorPublisher.listen { [weak self] (error: DeviceSessionError) in
                Task { @MainActor [weak self] in
                    print("[RayBan] Session error: \(error)")
                    if error == .datAppOnTheGlassesUpdateRequired {
                        self?.connectionStatus = .error("Your glasses need a Meta software update. Opening Meta AI…")
                        try? await Wearables.shared.openDATGlassesAppUpdate()
                    } else {
                        self?.connectionStatus = .error(error.localizedDescription)
                    }
                }
            }.store(in: sessionTokens)
            print("[RayBan] Starting device session...")
            try session.start()
        } catch {
            print("[RayBan] Could not start session: \(error)")
            connectionStatus = .error(error.localizedDescription)
            deviceSession = nil
            sessionTokens.clear()
        }
    }

    private func handleSessionState(_ state: DeviceSessionState) {
        print("[RayBan] Session state: \(state)")
        switch state {
        case .started:
            // Glasses are ready: buttons and mic on, camera off until it's needed.
            sessionAttempts = 0
            connectionStatus = .connected
            if let session = deviceSession { startInputs(session) }
            if cameraAfterRestart || keepCameraOn {
                cameraAfterRestart = false
                Task { await self.startCamera() }
            }
        case .stopped:
            streamTokens.clear()
            camera = nil
            cameraOn = false
            cameraIdleTimer?.invalidate()
            inputsTask?.cancel()
            inputsTask = nil
            inputs = nil
            deviceSession = nil
            sessionTokens.clear()
            isRunning = false
            if let sel = deviceSelector, sessionAttempts < 4 {
                connectionStatus = .connecting
                print("[RayBan] Session stopped; retrying (attempt \(sessionAttempts + 1)) in 3s")
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    await self.waitForAudioToSettle()
                    if self.deviceSession == nil, self.deviceSelector === sel { self.startSession(with: sel) }
                }
            } else {
                connectionStatus = .error("Glasses session keeps stopping. Turn the glasses off and on with the power switch, check Developer Mode in Meta AI, then reselect Meta Ray-Ban.")
            }
        default:
            break
        }
    }

    /// Turn the camera on (if needed) and return a fresh frame, or nil if none arrives in time.
    func captureFrame(timeout: TimeInterval = 6) async -> Data? {
        // Never await the start itself: its permission check can hang while the phone is locked.
        if camera == nil && cameraStarting && Date().timeIntervalSince(cameraStartBegan) > 10 {
            print("[RayBan] Last camera start hung for over 10 s; trying again")
            cameraStarting = false
        }
        if camera == nil && !cameraStarting { Task { await self.startCamera() } }
        let deadline = Date().addingTimeInterval(timeout)
        // Skip the first few frames while exposure settles.
        let settle = Self.usesWiFiStreaming ? 12 : 8
        var triedStill = false
        while Date() < deadline {
            if !triedStill, camera != nil, framesSinceStart >= settle, latestImage != nil {
                triedStill = true
                // A real still from the glasses camera is much sharper than a video frame.
                if let still = await captureStill() {
                    keepCameraAlive()
                    return still
                }
            }
            if camera != nil, framesSinceStart >= settle, let image = latestImage,
               let jpeg = image.jpegData(compressionQuality: jpegQuality) {
                print("[RayBan] Captured frame after \(framesSinceStart) frames, \(Int(image.size.width * image.scale))x\(Int(image.size.height * image.scale)) (\(jpeg.count) bytes)")
                keepCameraAlive()
                return jpeg
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        print("[RayBan] No frame within \(timeout)s (camera \(camera == nil ? "never started" : "started, \(framesSinceStart) frames"), starting: \(cameraStarting), app \(UIApplication.shared.applicationState == .background ? "in background" : "in foreground"))")
        keepCameraAlive()
        return latestFrame
    }

    /// Ask the glasses for a still photo (sharper than a stream frame). Returns JPEG data, or nil if
    /// the glasses refuse or nothing arrives within `timeout` (the caller then uses a video frame).
    @MainActor
    func captureStill(timeout: TimeInterval = 4) async -> Data? {
        guard let camera, photoWaiter == nil else { return nil }
        photoRequest += 1
        let request = photoRequest
        // Whoever takes photoWaiter first (the photo or the timeout) resumes the wait, exactly once.
        let photo: Data? = await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            photoWaiter = { data in cont.resume(returning: data) }
            guard camera.stream.capturePhoto(format: .jpeg) else {
                print("[RayBan] Still photo refused; using a video frame")
                photoWaiter = nil
                cont.resume(returning: nil)
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard let self, self.photoRequest == request, let waiter = self.photoWaiter else { return }
                print("[RayBan] No still photo within \(timeout)s; using a video frame")
                self.photoWaiter = nil
                waiter(nil)
            }
        }
        guard let photo else { return nil }
        // Keep it a size Claude and the dashboard handle quickly: longest side 2400 px.
        guard let image = UIImage(data: photo) else { return photo }
        let px = max(image.size.width * image.scale, image.size.height * image.scale)
        print("[RayBan] Still photo \(Int(image.size.width * image.scale))x\(Int(image.size.height * image.scale)) (\(photo.count) bytes)")
        if px <= 2400 { return photo }
        let scale = 2400 / px
        let size = CGSize(width: image.size.width * image.scale * scale, height: image.size.height * image.scale * scale)
        let format = UIGraphicsImageRendererFormat.default(); format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return small.jpegData(compressionQuality: 0.9) ?? photo
    }

    /// Record a short silent clip from the glasses camera (default 4 s). Returns the MP4 file, or nil.
    @MainActor
    func recordClip(seconds: TimeInterval = 4) async -> URL? {
        guard clip == nil else { return nil }  // one clip at a time
        if camera == nil && !cameraStarting { Task { await self.startCamera() } }
        cameraIdleTimer?.invalidate()
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline && (camera == nil || latestImage == nil) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard camera != nil, let first = latestImage, let recorder = ClipRecorder(firstFrame: first) else {
            print("[RayBan] Clip: glasses camera not ready")
            keepCameraAlive()
            return nil
        }
        clip = recorder
        try? await Task.sleep(for: .seconds(seconds))
        clip = nil
        keepCameraAlive()
        let url = await recorder.finish()
        print("[RayBan] Clip: \(recorder.frames) frames \(url == nil ? "(too few, dropped)" : "saved")")
        return url
    }

    /// Restart the idle countdown; the camera turns off after a quiet stretch to save battery.
    /// Filming mode: the camera stays on, so "turn this on" doesn't wait for it to start.
    var keepCameraOn = false {
        didSet {
            guard keepCameraOn != oldValue else { return }
            print("[RayBan] Filming mode \(keepCameraOn ? "on: camera stays on" : "off")")
            if keepCameraOn { cameraIdleTimer?.invalidate(); Task { await self.startCamera() } }
            else if camera != nil { keepCameraAlive() }
        }
    }

    func keepCameraAlive() {
        cameraIdleTimer?.invalidate()
        if keepCameraOn { return }
        cameraIdleTimer = Timer.scheduledTimer(withTimeInterval: Self.cameraIdleSeconds, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.stopCamera() }
        }
    }

    func stopCamera() {
        cameraIdleTimer?.invalidate()
        cameraIdleTimer = nil
        guard camera != nil else { return }
        print("[RayBan] Camera off (idle)")
        streamTokens.clear()
        camera?.stop()
        camera = nil
        cameraOn = false
        isRunning = false
        latestFrame = nil
        latestImage = nil
    }

    func startCamera() async {
        guard let session = deviceSession, session.state == .started, camera == nil, !cameraStarting else { return }
        cameraStarting = true
        cameraStartBegan = Date()
        defer { cameraStarting = false }
        framesSinceStart = 0
        let wearables = Wearables.shared
        print("[RayBan] Starting camera (app \(UIApplication.shared.applicationState == .background ? "in background" : "in foreground"))")
        do {
            let status = try await wearables.checkPermissionStatus(.camera)
            print("[RayBan] Camera permission: \(status)")
            if status != .granted {
                print("[RayBan] Requesting camera permission (opens Meta AI)...")
                guard try await wearables.requestPermission(.camera) == .granted else {
                    connectionStatus = .error("Camera permission denied. Grant it in the Meta AI app.")
                    return
                }
            }
        } catch {
            print("[RayBan] Permission error: \(error)")
            connectionStatus = .error(error.localizedDescription)
            return
        }

        // The top size Meta streams to apps: 720x1280. Wi-Fi build at 30fps; Bluetooth at 24fps.
        // (SDK 1.1.1 lifted a 500 kbps cap; the SDK still lowers quality on its own if the link can't keep up.)
        let config = Self.usesWiFiStreaming
            ? StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 30)
            : StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 24)
        print("[RayBan] Requesting 720x1280 @ \(Self.usesWiFiStreaming ? "30fps (Wi-Fi build)" : "24fps (Bluetooth build)")")
        do {
            guard let newCamera = try session.addCamera(config: config) else {
                connectionStatus = .error("Couldn't create the glasses camera. Try again.")
                return
            }
            camera = newCamera
            cameraOn = true
            keepCameraAlive()
            let stream = newCamera.stream

            stream.statePublisher.listen { [weak self] (state: StreamState) in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    print("[RayBan] Stream state: \(state)")
                    switch state {
                    case .streaming:
                        self.isRunning = true
                    case .stopped:
                        self.isRunning = false
                        self.streamTokens.clear()
                        self.camera?.stop()
                        self.camera = nil
                        self.cameraOn = false
                    default:
                        break
                    }
                }
            }.store(in: streamTokens)

            stream.videoFramePublisher.listen { [weak self] (frame: VideoFrame) in
                guard let image = frame.makeUIImage() else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.latestImage = image
                    self.frameCount += 1
                    self.framesSinceStart += 1
                    self.clip?.append(image)
                    let now = Date()
                    if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                        self.lastCaptureTime = now
                        if let jpeg = image.jpegData(compressionQuality: self.jpegQuality) {
                            self.latestFrame = jpeg
                            if self.frameCount < 5 || self.frameCount % 300 == 0 {
                                print("[RayBan] Frame \(self.frameCount) (\(jpeg.count) bytes)")
                            }
                        }
                    }
                }
            }.store(in: streamTokens)

            stream.photoDataPublisher.listen { [weak self] (photo: PhotoData) in
                let data = photo.data
                let isJPEG = photo.format == .jpeg
                Task { @MainActor [weak self] in
                    guard let self, let waiter = self.photoWaiter else { return }
                    self.photoWaiter = nil
                    // Asked for JPEG; convert just in case the glasses sent HEIC.
                    waiter(isJPEG ? data : (UIImage(data: data)?.jpegData(compressionQuality: 0.9) ?? data))
                }
            }.store(in: streamTokens)

            stream.errorPublisher.listen { [weak self] (error: StreamError) in
                Task { @MainActor [weak self] in
                    print("[RayBan] Stream error: \(error)")
                    guard let self else { return }
                    let neverStreamed = self.framesSinceStart == 0
                    self.stopCamera()
                    // The stream sometimes can't start again on the same session (seen on iPad):
                    // restart the glasses session once, then start the camera when it's back.
                    if neverStreamed, Date().timeIntervalSince(self.lastCameraSessionRestart) > 60 {
                        self.lastCameraSessionRestart = Date()
                        self.cameraAfterRestart = true
                        print("[RayBan] Camera wouldn't start; restarting the glasses session")
                        self.deviceSession?.stop()
                    }
                }
            }.store(in: streamTokens)

            print("[RayBan] Starting camera stream...")
            stream.start()
        } catch {
            print("[RayBan] addCamera failed: \(error)")
            connectionStatus = .error(error.localizedDescription)
        }
    }

    /// Experimental in DAT 1.1: button and touchpad events from the glasses.
    private func startInputs(_ session: DeviceSession) {
        guard inputs == nil else { return }
        do {
            let config = InputsConfiguration(sources: [.captouch, .captureButton, .actionButton], consumeBack: false)
            guard let newInputs = try session.addInputs(configuration: config) else {
                print("[RayBan] Inputs: not available on these glasses")
                return
            }
            inputs = newInputs
            newInputs.statePublisher.listen { state in
                print("[RayBan] Inputs state: \(state)")
            }.store(in: sessionTokens)
            newInputs.errorPublisher.listen { error in
                print("[RayBan] Inputs error: \(error)")
            }.store(in: sessionTokens)
            inputsTask = Task { @MainActor [weak self] in
                for await event in newInputs.events {
                    print("[RayBan] Input: \(event)")
                    if case .capture(.doublePress, _, _) = event {
                        self?.onLookPressed?("capture button double press")
                        continue
                    }
                    let label: String?
                    switch event {
                    case .capture(let press, _, _): label = press == .shortPress ? "capture button" : nil
                    case .select(let source, _): label = "\(source) tap"
                    case .button(let type, _, _): label = "\(type) button"
                    default: label = nil
                    }
                    if let label { self?.onTalkPressed?(label) }
                }
            }
        } catch {
            print("[RayBan] Inputs failed: \(error)")
        }
    }

    func stop() {
        inputsTask?.cancel()
        inputsTask = nil
        inputs = nil
        sessionAttempts = 0
        startAfterRegistration = false
        cameraIdleTimer?.invalidate()
        cameraIdleTimer = nil
        streamTokens.clear()
        camera?.stop()
        camera = nil
        cameraOn = false
        let session = deviceSession
        deviceSession = nil
        sessionTokens.clear()
        session?.stop()
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        deviceSelector = nil
        isRunning = false
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
        glassesName = "Not Connected"
        hasActiveDevice = false
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }
}
