import AVFoundation
import os.log

private let log = Logger(subsystem: "camfx.app", category: "camera")

struct CameraInfo: Identifiable, Hashable {
    let id: String
    let name: String
}

/// Wraps an AVCaptureSession for the real (physical) camera.
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "camfx.camera.session")
    private let frameQueue = DispatchQueue(label: "camfx.camera.frames", qos: .userInteractive)
    private var input: AVCaptureDeviceInput?

    var onFrame: ((CVPixelBuffer) -> Void)?

    override init() {
        super.init()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frameQueue)
        sessionQueue.async { [self] in
            session.beginConfiguration()
            if session.canAddOutput(output) { session.addOutput(output) }
            session.commitConfiguration()
        }
    }

    static func availableCameras() -> [CameraInfo] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices
            .filter { $0.uniqueID != CamFXShared.deviceUID && $0.localizedName != CamFXShared.deviceName }
            .map { CameraInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// Select the input camera; nil picks the system default (or first available).
    func select(cameraID: String?) {
        sessionQueue.async { [self] in selectOnQueue(cameraID: cameraID) }
    }

    private var selectedID: String?

    private func selectOnQueue(cameraID: String?) {
            selectedID = cameraID
            let device = cameraID.flatMap { AVCaptureDevice(uniqueID: $0) }
                ?? AVCaptureDevice.default(for: .video).flatMap { $0.uniqueID == CamFXShared.deviceUID ? nil : $0 }
                ?? Self.availableCameras().first.flatMap { AVCaptureDevice(uniqueID: $0.id) }
            guard let device, device.uniqueID != input?.device.uniqueID else { return }
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            if let input { session.removeInput(input) }
            input = nil
            do {
                let newInput = try AVCaptureDeviceInput(device: device)
                if session.canAddInput(newInput) {
                    session.addInput(newInput)
                    input = newInput
                }
                session.sessionPreset = session.canSetSessionPreset(.hd1280x720) ? .hd1280x720 : .high
                log.info("camera selected: \(device.localizedName)")
            } catch {
                log.error("cannot open camera \(device.localizedName): \(error.localizedDescription)")
            }
    }

    func start() {
        sessionQueue.async { [self] in
            if input == nil { selectOnQueue(cameraID: selectedID) }
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = sampleBuffer.imageBuffer else { return }
        onFrame?(pixelBuffer)
    }
}
