import AVFoundation
import Foundation

enum CameraChoice: String, CaseIterable, Identifiable {
    case wide = "Wide"
    case ultraWide = "Ultra Wide"
    case front = "Front"
    var id: String { rawValue }

    var device: AVCaptureDevice? {
        switch self {
        case .wide: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .ultraWide: return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case .front: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }
}

enum ResolutionChoice: String, CaseIterable, Identifiable {
    case p540 = "540p"
    case p720 = "720p"
    case p1080 = "1080p"
    var id: String { rawValue }

    var preset: AVCaptureSession.Preset {
        switch self {
        case .p540: return .iFrame960x540
        case .p720: return .hd1280x720
        case .p1080: return .hd1920x1080
        }
    }

    /// JPEG quality: lower at higher resolutions to keep the stream a sensible size.
    var jpegQuality: CGFloat {
        switch self {
        case .p540: return 0.75
        case .p720: return 0.7
        case .p1080: return 0.6
        }
    }
}

/// Rotation of the outgoing video, as an AVFoundation rotation angle, named by how the phone is held:
/// 90° upright, 0° with its top pointing left, 270° upside down, 180° with its top pointing right.
enum RotationChoice: Int, CaseIterable, Identifiable {
    case r0 = 0, r90 = 90, r180 = 180, r270 = 270
    var id: Int { rawValue }

    /// Quarter turns clockwise that put the app's screen the right way up with the phone held this way.
    var screenTurns: Int { ((90 - rawValue) + 360) % 360 / 90 }

    /// The rotation after turning the app's screen a further quarter turn clockwise.
    var turnedClockwise: RotationChoice { RotationChoice(rawValue: (rawValue + 270) % 360)! }
}

final class CameraManager: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let port: UInt16 = 5000
    static let fps: Int32 = 30

    @Published var camera: CameraChoice { didSet { persist(); applyConfiguration() } }
    @Published var resolution: ResolutionChoice { didSet { persist(); applyConfiguration() } }
    /// Only re-angles the existing connection: rebuilding the session reopens the camera, which is slow.
    @Published var rotation: RotationChoice { didSet { persist(); applyRotation() } }
    /// Off by default: the server is then only reachable over USB.
    @Published var wifiEnabled: Bool { didSet { persist(); configureServer() } }
    /// Wi-Fi clients must send this; USB clients don't need it.
    @Published private(set) var accessCode: String

    @Published private(set) var clientCount = 0
    @Published private(set) var serverStatus = "Starting…"
    @Published private(set) var errorMessage: String?
    /// Bumped after every session reconfiguration so the preview can refresh its rotation.
    @Published private(set) var configGeneration = 0

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "camera.session")
    private let videoQueue = DispatchQueue(label: "camera.video")
    private let videoOutput = AVCaptureVideoDataOutput()
    private let encoder = JPEGEncoder()
    private let server = MJPEGServer(port: CameraManager.port)
    private var started = false

    private let qualityLock = NSLock()
    private var _jpegQuality: CGFloat = 0.6

    override init() {
        let d = UserDefaults.standard
        camera = CameraChoice(rawValue: d.string(forKey: "camera") ?? "") ?? .wide
        resolution = ResolutionChoice(rawValue: d.string(forKey: "resolution") ?? "") ?? .p720
        rotation = RotationChoice(rawValue: d.integer(forKey: "rotation")) ?? .r0
        wifiEnabled = d.bool(forKey: "wifiEnabled")
        accessCode = d.string(forKey: "accessCode") ?? Self.makeAccessCode()
        super.init()
        persist()

        _jpegQuality = resolution.jpegQuality
        configureServer()
        server.onClientsChanged = { [weak self] n in
            DispatchQueue.main.async { self?.clientCount = n }
        }
        server.onStatus = { [weak self] s in
            DispatchQueue.main.async { self?.serverStatus = s }
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(sessionRuntimeError),
            name: AVCaptureSession.runtimeErrorNotification, object: session
        )
    }

    func start() {
        guard !started else { return }
        started = true
        server.start()

        let cam = camera, res = resolution, rot = rotation
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self else { return }
            guard granted else {
                DispatchQueue.main.async {
                    self.errorMessage = "Camera access denied. Enable it in Settings › Webcam."
                }
                return
            }
            self.sessionQueue.async {
                self.configureSession(camera: cam, resolution: res, rotation: rot)
                self.session.startRunning()
                DispatchQueue.main.async { self.configGeneration += 1 }
            }
        }
    }

    private func persist() {
        let d = UserDefaults.standard
        d.set(camera.rawValue, forKey: "camera")
        d.set(resolution.rawValue, forKey: "resolution")
        d.set(rotation.rawValue, forKey: "rotation")
        d.set(wifiEnabled, forKey: "wifiEnabled")
        d.set(accessCode, forKey: "accessCode")
    }

    /// Replaces the access code; Wi-Fi clients using the old one are disconnected.
    func regenerateAccessCode() {
        accessCode = Self.makeAccessCode()
        persist()
        configureServer()
    }

    private func configureServer() {
        server.configure(wifiEnabled: wifiEnabled, accessCode: accessCode)
    }

    /// 8 characters from 31 unambiguous ones (~40 bits), from the system's secure RNG.
    private static func makeAccessCode() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        var rng = SystemRandomNumberGenerator()
        return String((0..<8).map { _ in alphabet.randomElement(using: &rng)! })
    }

    private func applyConfiguration() {
        guard started else { return }
        let cam = camera, res = resolution, rot = rotation
        qualityLock.lock(); _jpegQuality = res.jpegQuality; qualityLock.unlock()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureSession(camera: cam, resolution: res, rotation: rot)
            DispatchQueue.main.async { self.configGeneration += 1 }
        }
    }

    private func applyRotation() {
        guard started else { return }
        let rot = rotation
        sessionQueue.async { [weak self] in self?.setOutputRotation(rot) }
    }

    /// Runs on `sessionQueue`.
    private func setOutputRotation(_ rotation: RotationChoice) {
        guard let conn = videoOutput.connection(with: .video) else { return }
        let angle = CGFloat(rotation.rawValue)
        if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
    }

    /// Runs on `sessionQueue`.
    private func configureSession(camera: CameraChoice, resolution: ResolutionChoice, rotation: RotationChoice) {
        guard let device = camera.device else {
            setError("\(camera.rawValue) camera is not available on this device.")
            return
        }

        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) { session.addInput(input) }
        } catch {
            session.commitConfiguration()
            setError("Could not open camera: \(error.localizedDescription)")
            return
        }

        if session.outputs.isEmpty {
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        }

        session.sessionPreset = session.canSetSessionPreset(resolution.preset) ? resolution.preset : .high

        setOutputRotation(rotation)
        if let conn = videoOutput.connection(with: .video) {
            // A real webcam is not mirrored; video-call apps mirror the self-view themselves.
            if conn.isVideoMirroringSupported {
                conn.automaticallyAdjustsVideoMirroring = false
                conn.isVideoMirrored = false
            }
        }
        session.commitConfiguration()

        // Lock to 30 fps (after the preset has picked the active format).
        do {
            try device.lockForConfiguration()
            let fps = Self.fps
            let supported = device.activeFormat.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps)
            }
            if supported {
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: fps)
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: fps)
            }
            device.unlockForConfiguration()
        } catch {
            // Non-fatal: fall back to the format's default frame rate.
        }

        setError(nil)
    }

    private func setError(_ message: String?) {
        DispatchQueue.main.async { self.errorMessage = message }
    }

    @objc private func sessionRuntimeError(_ note: Notification) {
        sessionQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Don't burn battery encoding when nobody is connected.
        guard server.hasClients, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        qualityLock.lock(); let quality = _jpegQuality; qualityLock.unlock()
        // If encoding falls behind, AVFoundation drops frames for us (alwaysDiscardsLateVideoFrames).
        if let jpeg = encoder.encode(pixelBuffer, quality: quality) {
            server.broadcast(jpeg: jpeg)
        }
    }
}
