import CoreImage
import QuartzCore
import Vision

/// Person segmentation + background replacement, all in Core Image.
final class Compositor: @unchecked Sendable {
    let context: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let request: VNGeneratePersonSegmentationRequest
    private let faceRequest = VNDetectFaceRectanglesRequest()
    private let handler = VNSequenceRequestHandler()
    private let lock = NSLock()
    private var _backgroundImage: CIImage?

    let size = CGSize(width: CamFXShared.width, height: CamFXShared.height)
    var rect: CGRect { CGRect(origin: .zero, size: size) }
    private lazy var fallbackBackground = CIImage(color: CIColor(red: 0.08, green: 0.09, blue: 0.12)).cropped(to: rect)

    init() {
        context = CIContext(options: [.workingColorSpace: colorSpace, .cacheIntermediates: false])
        request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }

    /// Loads, aspect-fills and caches the background image. Returns false if it can't be read.
    @discardableResult
    func setBackgroundImage(url: URL?) -> Bool {
        guard let url else {
            lock.withLock { _backgroundImage = nil }
            return true
        }
        guard let source = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return false }
        let filled = source.transformed(by: Self.fillTransform(from: source.extent, to: size)).cropped(to: rect)
        guard let cg = context.createCGImage(filled, from: rect) else { return false }
        lock.withLock { _backgroundImage = CIImage(cgImage: cg) }
        return true
    }

    /// Renders the composited frame into `output`. When given, also renders the plain
    /// (filled, mirrored) camera image into `cameraOut` and the person mask into `maskOut`,
    /// both full-frame, for looks to use. With `detectFace`, returns the tracked face in output space.
    @discardableResult
    func render(camera pixelBuffer: CVPixelBuffer, screen: CVPixelBuffer?, settings: RenderSettings, into output: CVPixelBuffer,
                cameraOut: CVPixelBuffer? = nil, maskOut: CVPixelBuffer? = nil, detectFace: Bool = false) -> FaceInfo {
        let camera = CIImage(cvPixelBuffer: pixelBuffer)
        var fill = Self.fillTransform(from: camera.extent, to: size)
        if settings.mirror {
            fill = fill.concatenating(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: size.width, ty: 0))
        }
        let person = camera.transformed(by: fill).cropped(to: rect)
        var result = person

        var personMask: CIImage?
        if settings.background != .none || maskOut != nil,
           let maskBuffer = segment(pixelBuffer, quality: settings.segmentationQuality) {
            let raw = smoothed(CIImage(cvPixelBuffer: maskBuffer), amount: settings.maskSmoothing)
            let toCamera = CGAffineTransform(scaleX: camera.extent.width / raw.extent.width,
                                             y: camera.extent.height / raw.extent.height)
            var mask = Self.threshold(raw.transformed(by: toCamera.concatenating(fill)), at: settings.maskThreshold)
                .cropped(to: rect)
            mask = applyZones(settings.maskZones, mirror: settings.mirror, to: mask)
            if settings.maskSoftness > 0.05 {
                mask = mask.clampedToExtent().applyingGaussianBlur(sigma: settings.maskSoftness)
            }
            personMask = mask.cropped(to: rect)
        }

        if settings.background != .none, var softMask = personMask {
            var foreground = person
            let background = backgroundImage(for: settings, person: person, screen: screen)

            if settings.layout != .full {
                let scale: CGFloat = 0.5
                let tx = settings.layout == .bottomLeft ? 0 : size.width * (1 - scale)
                let t = CGAffineTransform(scaleX: scale, y: scale).concatenating(CGAffineTransform(translationX: tx, y: 0))
                foreground = foreground.transformed(by: t)
                softMask = softMask.transformed(by: t)
            }

            result = foreground.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: background,
                kCIInputMaskImageKey: softMask,
            ]).cropped(to: rect)
        }

        context.render(result, to: output, bounds: rect, colorSpace: colorSpace)
        if let cameraOut {
            context.render(person, to: cameraOut, bounds: rect, colorSpace: colorSpace)
        }
        if let maskOut {
            context.render(personMask ?? CIImage(color: .black).cropped(to: rect), to: maskOut, bounds: rect, colorSpace: nil)
        }
        return detectFace ? trackFace(pixelBuffer, extent: camera.extent, transform: fill) : FaceInfo()
    }

    // MARK: Face tracking

    // Only touched from the camera queue.
    private var faceRect: CGRect?
    private var faceLastSeen: CFTimeInterval = 0
    private var faceVisible: Float = 0

    /// Detects the largest face and smooths its box over time, so things that follow it don't jitter.
    private func trackFace(_ pixelBuffer: CVPixelBuffer, extent: CGRect, transform: CGAffineTransform) -> FaceInfo {
        let now = CACurrentMediaTime()
        try? handler.perform([faceRequest], on: pixelBuffer, orientation: .up)
        let largest = faceRequest.results?.max { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }
        if let box = largest?.boundingBox {
            // Vision: normalized, bottom-left origin, in camera space → output pixels → 0…1.
            let pixels = CGRect(x: box.minX * extent.width, y: box.minY * extent.height,
                                width: box.width * extent.width, height: box.height * extent.height).applying(transform)
            let found = CGRect(x: pixels.minX / size.width, y: pixels.minY / size.height,
                               width: pixels.width / size.width, height: pixels.height / size.height)
            if let current = faceRect, now - faceLastSeen < 1 {
                let k: CGFloat = 0.25
                faceRect = CGRect(x: current.minX + (found.minX - current.minX) * k,
                                  y: current.minY + (found.minY - current.minY) * k,
                                  width: current.width + (found.width - current.width) * k,
                                  height: current.height + (found.height - current.height) * k)
            } else {
                faceRect = found
            }
            faceLastSeen = now
        }
        let target: Float = faceRect != nil && now - faceLastSeen < 0.75 ? 1 : 0
        faceVisible += (target - faceVisible) * 0.15
        return FaceInfo(rect: faceRect ?? .zero, visible: faceVisible)
    }

    private func backgroundImage(for settings: RenderSettings, person: CIImage, screen: CVPixelBuffer?) -> CIImage {
        switch settings.background {
        case .none:
            return person
        case .blur:
            // Blur at quarter resolution — much cheaper and visually identical.
            let down: CGFloat = 0.25
            return person
                .transformed(by: CGAffineTransform(scaleX: down, y: down))
                .clampedToExtent()
                .applyingGaussianBlur(sigma: settings.blurRadius * Double(down))
                .transformed(by: CGAffineTransform(scaleX: 1 / down, y: 1 / down))
                .cropped(to: rect)
        case .image:
            return lock.withLock { _backgroundImage } ?? fallbackBackground
        case .screen:
            guard let screen else { return fallbackBackground }
            let image = CIImage(cvPixelBuffer: screen)
            return image.transformed(by: Self.fitTransform(from: image.extent, to: size))
                .composited(over: fallbackBackground)
                .cropped(to: rect)
        }
    }

    // MARK: Mask processing

    /// Maps confidence through a steep ramp centred on `t`: below t-0.15 → background,
    /// above t+0.15 → person. Removes low-confidence ghosts that otherwise show through.
    private static func threshold(_ mask: CIImage, at t: Double) -> CIImage {
        let width = 0.3
        let low = min(max(t - width / 2, 0), 1 - width)
        let k = CGFloat(1 / width)
        let r = CIVector(x: k, y: 0, z: 0, w: 0)
        return mask
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": r, "inputGVector": r, "inputBVector": r,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: -low * k, y: -low * k, z: -low * k, w: 0),
            ])
            .applyingFilter("CIColorClamp")
    }

    /// Paints zones over the (output-space) mask: black = always background, white = always person.
    private func applyZones(_ zones: [MaskZone], mirror: Bool, to mask: CIImage) -> CIImage {
        var mask = mask
        for zone in zones {
            let r = zone.rect.standardized
            let x = mirror ? 1 - r.maxX : r.minX
            let zoneRect = CGRect(x: x * size.width, y: (1 - r.maxY) * size.height,
                                  width: r.width * size.width, height: r.height * size.height)
            let color: CIColor = zone.mode == .exclude ? .black : .white
            mask = CIImage(color: color).cropped(to: zoneRect).composited(over: mask)
        }
        return mask
    }

    // Temporal smoothing state — only touched from the camera queue.
    private var history: [CVPixelBuffer] = []
    private var historyIndex = 0
    private var historyValid = false
    private var lastMaskTime: CFTimeInterval = 0

    /// Exponential moving average of the raw mask across frames, which damps flicker.
    /// Kept in two ping-pong buffers at mask resolution so it stays cheap and bounded.
    private func smoothed(_ mask: CIImage, amount: Double) -> CIImage {
        let now = CACurrentMediaTime()
        defer { lastMaskTime = now }
        guard amount > 0.01 else { historyValid = false; return mask }

        let w = Int(mask.extent.width), h = Int(mask.extent.height)
        if history.first.map({ CVPixelBufferGetWidth($0) != w || CVPixelBufferGetHeight($0) != h }) ?? true {
            history = (0..<2).compactMap { _ in Self.makeMaskBuffer(width: w, height: h) }
            historyValid = false
        }
        guard history.count == 2 else { return mask }
        // After a pause (camera stopped, background off) start fresh rather than fade in a stale mask.
        if now - lastMaskTime > 0.5 { historyValid = false }

        let previous = history[historyIndex]
        let target = history[1 - historyIndex]
        let blended: CIImage
        if historyValid {
            // Keep `alpha` ≥ 0.1 so the mask always catches up within a few frames.
            let alpha = max(0.1, 1 - min(amount, 0.95))
            blended = CIImage(cvPixelBuffer: previous).applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: mask,
                kCIInputTimeKey: alpha,
            ])
        } else {
            blended = mask
        }
        context.render(blended, to: target, bounds: mask.extent, colorSpace: nil)
        historyIndex = 1 - historyIndex
        historyValid = true
        return CIImage(cvPixelBuffer: target)
    }

    private static func makeMaskBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_OneComponent8, attrs as CFDictionary, &buffer)
        return buffer
    }

    private func segment(_ pixelBuffer: CVPixelBuffer, quality: SegmentationQuality) -> CVPixelBuffer? {
        let level: VNGeneratePersonSegmentationRequest.QualityLevel = switch quality {
        case .fast: .fast
        case .balanced: .balanced
        case .accurate: .accurate
        }
        if request.qualityLevel != level { request.qualityLevel = level }
        do {
            try handler.perform([request], on: pixelBuffer, orientation: .up)
            return request.results?.first?.pixelBuffer
        } catch {
            return nil
        }
    }

    static func fillTransform(from extent: CGRect, to size: CGSize) -> CGAffineTransform {
        scaleTransform(extent, size, max)
    }

    static func fitTransform(from extent: CGRect, to size: CGSize) -> CGAffineTransform {
        scaleTransform(extent, size, min)
    }

    private static func scaleTransform(_ e: CGRect, _ size: CGSize, _ pick: (CGFloat, CGFloat) -> CGFloat) -> CGAffineTransform {
        let s = pick(size.width / e.width, size.height / e.height)
        let dx = (size.width - e.width * s) / 2 - e.minX * s
        let dy = (size.height - e.height * s) / 2 - e.minY * s
        return CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: dx, ty: dy)
    }
}
