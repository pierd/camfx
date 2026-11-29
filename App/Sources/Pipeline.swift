import CoreImage
import CoreVideo
import QuartzCore

/// camera frame → segmentation/background → overlays → virtual camera (+ preview)
final class Pipeline {
    let camera = CameraCapture()
    let screen = ScreenCapture()
    let compositor = Compositor()
    let overlay = OverlayRenderer()
    let sink = VirtualCameraSink()

    private var pool: CVPixelBufferPool?
    private let lock = NSLock()
    private var _settings = RenderSettings()
    private var _previewHandler: ((CGImage) -> Void)?
    private var lastPreview: CFTimeInterval = 0

    var settings: RenderSettings {
        get { lock.withLock { _settings } }
        set { lock.withLock { _settings = newValue } }
    }

    /// Set to receive ~15 fps preview frames (on the main queue); nil disables preview.
    var previewHandler: ((CGImage) -> Void)? {
        get { lock.withLock { _previewHandler } }
        set { lock.withLock { _previewHandler = newValue } }
    }

    init() {
        let attrs: [CFString: Any] = [
            kCVPixelBufferWidthKey: CamFXShared.width,
            kCVPixelBufferHeightKey: CamFXShared.height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
        camera.onFrame = { [weak self] in self?.process($0) }
    }

    private func process(_ cameraFrame: CVPixelBuffer) {
        autoreleasepool {
            guard let pool else { return }
            var out: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out)
            guard let out else { return }

            let s = settings
            compositor.render(camera: cameraFrame, screen: s.background == .screen ? screen.latest : nil, settings: s, into: out)
            overlay.render(on: out, settings: s)
            sink.send(out)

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
}
