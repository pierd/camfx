import CoreImage
import CoreVideo
import QuartzCore

/// camera frame → segmentation/background → looks (shaders) → overlays → virtual camera (+ preview)
final class Pipeline {
    let camera = CameraCapture()
    let screen = ScreenCapture()
    let compositor = Compositor()
    let looks = LookRenderer()
    let overlay = OverlayRenderer()
    let sink = VirtualCameraSink()

    private var pool: CVPixelBufferPool?
    private var maskPool: CVPixelBufferPool?
    private let lock = NSLock()
    private var _settings = RenderSettings()
    private var _previewHandler: ((CGImage) -> Void)?
    private var lastPreview: CFTimeInterval = 0
    private var _latest: (buffer: CVPixelBuffer, time: CFTimeInterval)?

    var settings: RenderSettings {
        get { lock.withLock { _settings } }
        set { lock.withLock { _settings = newValue } }
    }

    /// Set to receive ~15 fps preview frames (on the main queue); nil disables preview.
    var previewHandler: ((CGImage) -> Void)? {
        get { lock.withLock { _previewHandler } }
        set { lock.withLock { _previewHandler = newValue } }
    }

    /// The last frame sent to the virtual camera, and when it was made (CACurrentMediaTime).
    var latestFrame: (buffer: CVPixelBuffer, time: CFTimeInterval)? {
        lock.withLock { _latest }
    }

    init() {
        func attributes(_ format: OSType) -> CFDictionary {
            [
                kCVPixelBufferWidthKey: CamFXShared.width,
                kCVPixelBufferHeightKey: CamFXShared.height,
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                kCVPixelBufferMetalCompatibilityKey: true,
            ] as CFDictionary
        }
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes(kCVPixelFormatType_32BGRA), &pool)
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes(kCVPixelFormatType_OneComponent8), &maskPool)
        camera.onFrame = { [weak self] in self?.process($0) }
    }

    private func process(_ cameraFrame: CVPixelBuffer) {
        autoreleasepool {
            guard let pool else { return }
            guard let composited = Self.makeBuffer(pool) else { return }

            let s = settings
            let activeLooks = looks.active
            let cameraCopy = activeLooks.isEmpty ? nil : Self.makeBuffer(pool)
            let mask = activeLooks.contains(where: { $0.compiled.manifest.needsMask }) ? maskPool.flatMap(Self.makeBuffer) : nil
            let face = compositor.render(camera: cameraFrame, screen: s.background == .screen ? screen.latest : nil, settings: s,
                                         into: composited, cameraOut: cameraCopy, maskOut: mask,
                                         detectFace: activeLooks.contains(where: { $0.compiled.manifest.needsFace }) || overlay.needsFace)

            var out = composited
            if let cameraCopy {
                out = looks.render(activeLooks, frame: composited, camera: cameraCopy, mask: mask, face: face,
                                   pool: pool, now: CACurrentMediaTime())
            }
            overlay.render(on: out, settings: s, face: face)
            sink.send(out)
            lock.withLock { _latest = (out, CACurrentMediaTime()) }

            if let handler = previewHandler {
                let now = CACurrentMediaTime()
                if now - lastPreview > 1.0 / 15 {
                    lastPreview = now
                    if let cg = compositor.context.createCGImage(CIImage(cvPixelBuffer: out), from: compositor.rect) {
                        DispatchQueue.main.async { handler(cg) }
                    }
                }
            }
        }
    }

    private static func makeBuffer(_ pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        return buffer
    }
}
