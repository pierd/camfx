import AppKit
import CoreText
import JavaScriptCore
import QuartzCore

// MARK: - Callouts (big banners shown in front of you, e.g. "TOO LOW LEVEL")

enum CalloutStyle: String, Codable, CaseIterable, Identifiable {
    case red, orange, yellow, green, blue, purple, black
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var color: CGColor {
        switch self {
        case .red: CGColor(red: 0.86, green: 0.13, blue: 0.18, alpha: 1)
        case .orange: CGColor(red: 0.95, green: 0.48, blue: 0.10, alpha: 1)
        case .yellow: CGColor(red: 0.98, green: 0.80, blue: 0.10, alpha: 1)
        case .green: CGColor(red: 0.15, green: 0.68, blue: 0.33, alpha: 1)
        case .blue: CGColor(red: 0.13, green: 0.44, blue: 0.90, alpha: 1)
        case .purple: CGColor(red: 0.55, green: 0.25, blue: 0.85, alpha: 1)
        case .black: CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1)
        }
    }
    var textColor: CGColor {
        self == .yellow ? CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1) : CGColor(red: 1, green: 1, blue: 1, alpha: 1)
    }
}

struct Callout: Codable, Identifiable, Hashable {
    var id = UUID()
    var text: String
    var style: CalloutStyle = .red

    static let defaults: [Callout] = [
        Callout(text: "TOO LOW LEVEL", style: .red),
        Callout(text: "LET'S TAKE IT OFFLINE", style: .orange),
        Callout(text: "+1", style: .green),
        Callout(text: "BRB ☕️", style: .blue),
        Callout(text: "YOU'RE ON MUTE", style: .purple),
    ]
}

// MARK: - Renderer

/// Draws banners, callouts and moments directly onto the output pixel buffer with Core Graphics.
final class OverlayRenderer: @unchecked Sendable {
    private struct MomentRun {
        let id: String
        let script: MomentScript
        let m: JSValue
        let start: CFTimeInterval
        var slowFrames = 0
    }

    private let lock = NSLock()
    private var moments: [MomentRun] = []
    /// Called on the render thread when a moment fails or is too slow: (moment id, message).
    var onMomentFailure: ((String, String) -> Void)?
    private var callout: (start: CFTimeInterval, callout: Callout)?
    private let size = CGSize(width: CamFXShared.width, height: CamFXShared.height)

    /// How long a callout stays on screen.
    var calloutDuration: Double = 5

    /// Starts a moment. Several can run at once (even the same one).
    func trigger(_ id: String, script: MomentScript, params: [String: Double], text: String?) {
        let m = script.makeInstance(params: params, text: text)
        lock.withLock {
            if moments.count >= 12 { moments.removeFirst() }
            moments.append(MomentRun(id: id, script: script, m: m, start: CACurrentMediaTime()))
        }
    }

    /// Stops all running instances of a moment (or all moments).
    func stopMoments(_ id: String? = nil) {
        lock.withLock { moments.removeAll { id == nil || $0.id == id } }
    }

    var needsFace: Bool {
        lock.withLock { moments.contains { $0.script.manifest.needsFace } }
    }

    /// Shows a callout. Triggering the one already on screen hides it.
    func toggle(_ newCallout: Callout) {
        lock.withLock {
            if let current = callout, current.callout.id == newCallout.id {
                callout = nil
            } else {
                callout = (CACurrentMediaTime(), newCallout)
            }
        }
    }

    /// Shows a callout (replacing any current one).
    func show(_ newCallout: Callout) {
        lock.withLock { callout = (CACurrentMediaTime(), newCallout) }
    }

    func hideCallout() {
        lock.withLock { callout = nil }
    }

    func render(on pixelBuffer: CVPixelBuffer, settings: RenderSettings, face: FaceInfo = FaceInfo()) {
        let now = CACurrentMediaTime()
        let duration = calloutDuration
        let (active, currentCallout) = lock.withLock { () -> ([MomentRun], (start: CFTimeInterval, callout: Callout)?) in
            moments.removeAll { now - $0.start > $0.script.manifest.length }
            if let c = callout, now - c.start > duration { callout = nil }
            return (moments, callout)
        }
        let showBanner = settings.showNameBanner && !(settings.bannerTitle.isEmpty && settings.bannerSubtitle.isEmpty)
        guard showBanner || !active.isEmpty || currentCallout != nil else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }
        ctx.textMatrix = .identity

        if showBanner {
            ctx.saveGState()
            drawNameBanner(ctx, title: settings.bannerTitle, subtitle: settings.bannerSubtitle)
            ctx.restoreGState()
        }
        var finished: [(id: String, start: CFTimeInterval, slow: Bool)] = []
        for run in active {
            let began = CACurrentMediaTime()
            do {
                if try !run.script.draw(run.m, t: now - run.start, face: face, in: ctx) {
                    finished.append((run.id, run.start, false))
                }
            } catch {
                finished.append((run.id, run.start, false))
                onMomentFailure?(run.id, error.localizedDescription)
            }
            if CACurrentMediaTime() - began > 0.030 { finished.append((run.id, run.start, true)) }
        }
        if !finished.isEmpty { settle(finished) }
        if let currentCallout {
            ctx.saveGState()
            drawCallout(ctx, currentCallout.callout, t: now - currentCallout.start, duration: duration)
            ctx.restoreGState()
        }
    }

    /// Removes finished moments; one that is too slow for 10 frames is stopped.
    private func settle(_ results: [(id: String, start: CFTimeInterval, slow: Bool)]) {
        var tooSlow: [String] = []
        lock.withLock {
            for result in results {
                guard let index = moments.firstIndex(where: { $0.id == result.id && $0.start == result.start }) else { continue }
                if !result.slow {
                    moments.remove(at: index)
                } else {
                    moments[index].slowFrames += 1
                    if moments[index].slowFrames >= 10 {
                        moments.remove(at: index)
                        tooSlow.append(result.id)
                    }
                }
            }
        }
        for id in tooSlow { onMomentFailure?(id, "Stopped: frame() took over 30 ms per frame") }
    }

    // MARK: Name banner (lower third)

    private func drawNameBanner(_ ctx: CGContext, title: String, subtitle: String) {
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let titleLine = title.isEmpty ? nil : makeLine(title, size: 34, weight: .bold, color: white)
        let subLine = subtitle.isEmpty ? nil : makeLine(subtitle, size: 22, weight: .medium, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.85))
        let tm = metrics(titleLine), sm = metrics(subLine)
        let pad: CGFloat = 16, gap: CGFloat = (titleLine != nil && subLine != nil) ? 6 : 0, bar: CGFloat = 8
        let rect = CGRect(x: 40, y: 48,
                          width: max(tm.width, sm.width) + pad * 2 + bar,
                          height: tm.height + gap + sm.height + pad * 2)

        let path = CGPath(roundedRect: rect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.addPath(path)
        ctx.clip()
        ctx.setFillColor(CGColor(red: 0.07, green: 0.08, blue: 0.12, alpha: 0.85))
        ctx.fill(rect)
        ctx.setFillColor(CalloutStyle.blue.color)
        ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: bar, height: rect.height))

        var y = rect.maxY - pad
        if let titleLine {
            y -= tm.ascent
            ctx.textPosition = CGPoint(x: rect.minX + bar + pad, y: y)
            CTLineDraw(titleLine, ctx)
            y -= tm.descent + gap
        }
        if let subLine {
            y -= sm.ascent
            ctx.textPosition = CGPoint(x: rect.minX + bar + pad, y: y)
            CTLineDraw(subLine, ctx)
        }
    }

    // MARK: Callout

    private func drawCallout(_ ctx: CGContext, _ callout: Callout, t: Double, duration: Double) {
        let appear = 0.25, fade = 0.4
        let p = min(1, t / appear)
        let scale = 1 + 1.4 * pow(1 - p, 3)  // slams in from big to normal
        var alpha = p
        if t > duration - fade { alpha = max(0, (duration - t) / fade) }
        var shake: CGFloat = 0
        if t > appear && t < appear + 0.3 {
            shake = CGFloat(sin(t * 80) * 9 * (1 - (t - appear) / 0.3))
        }

        // Fit text to ~85% of the frame width.
        var fontSize: CGFloat = 84
        var line = makeLine(callout.text, size: fontSize, weight: .black, color: callout.style.textColor)
        var m = metrics(line)
        let maxWidth = size.width * 0.85 - 80
        if m.width > maxWidth {
            fontSize *= maxWidth / m.width
            line = makeLine(callout.text, size: fontSize, weight: .black, color: callout.style.textColor)
            m = metrics(line)
        }

        let padX: CGFloat = 40, padY: CGFloat = 22
        let box = CGRect(x: -(m.width / 2 + padX), y: -(m.height / 2 + padY), width: m.width + padX * 2, height: m.height + padY * 2)

        ctx.setAlpha(alpha)
        ctx.translateBy(x: size.width / 2 + shake, y: size.height * 0.30)
        ctx.rotate(by: 0.06)
        ctx.scaleBy(x: scale, y: scale)

        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 18, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.5))
        ctx.addPath(CGPath(roundedRect: box, cornerWidth: 18, cornerHeight: 18, transform: nil))
        ctx.setFillColor(callout.style.color)
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)

        ctx.addPath(CGPath(roundedRect: box.insetBy(dx: 8, dy: 8), cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.setStrokeColor(callout.style.textColor.copy(alpha: 0.6)!)
        ctx.setLineWidth(3)
        ctx.strokePath()

        ctx.textPosition = CGPoint(x: -m.width / 2, y: -m.height / 2 + m.descent)
        CTLineDraw(line, ctx)
    }
}

// MARK: - Text helpers

private struct LineMetrics {
    var width: CGFloat = 0, ascent: CGFloat = 0, descent: CGFloat = 0
    var height: CGFloat { ascent + descent }
}

private func makeLine(_ text: String, size: CGFloat, weight: NSFont.Weight, color: CGColor) -> CTLine {
    let font = NSFont.systemFont(ofSize: size, weight: weight)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
    ]
    return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
}

private func metrics(_ line: CTLine?) -> LineMetrics {
    guard let line else { return LineMetrics() }
    var m = LineMetrics()
    m.width = CGFloat(CTLineGetTypographicBounds(line, &m.ascent, &m.descent, nil))
    return m
}
