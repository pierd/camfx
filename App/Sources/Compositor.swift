import CoreImage
import Vision

/// Person segmentation + background replacement, all in Core Image.
final class Compositor: @unchecked Sendable {
    let context: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let request: VNGeneratePersonSegmentationRequest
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

    func render(camera pixelBuffer: CVPixelBuffer, screen: CVPixelBuffer?, settings: RenderSettings, into output: CVPixelBuffer) {
        let camera = CIImage(cvPixelBuffer: pixelBuffer)
        var fill = Self.fillTransform(from: camera.extent, to: size)
        if settings.mirror {
            fill = fill.concatenating(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: size.width, ty: 0))
        }
        let person = camera.transformed(by: fill).cropped(to: rect)
        var result = person

        if settings.background != .none, let maskBuffer = segment(pixelBuffer) {
            let mask = CIImage(cvPixelBuffer: maskBuffer)
            let toCamera = CGAffineTransform(scaleX: camera.extent.width / mask.extent.width,
                                             y: camera.extent.height / mask.extent.height)
            var softMask = mask.transformed(by: toCamera.concatenating(fill))
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 1.5)
                .cropped(to: rect)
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

    private func segment(_ pixelBuffer: CVPixelBuffer) -> CVPixelBuffer? {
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
