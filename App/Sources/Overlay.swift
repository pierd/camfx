import AppKit
import CoreText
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

enum EffectKind {
    case fireworks, confetti
}

// MARK: - Renderer

/// Draws banners and animated effects directly onto the output pixel buffer with Core Graphics.
final class OverlayRenderer {
    private let lock = NSLock()
    private var effects: [(start: CFTimeInterval, effect: Effect)] = []
    private var callout: (start: CFTimeInterval, callout: Callout)?
    private let size = CGSize(width: CamFXShared.width, height: CamFXShared.height)

    /// How long a callout stays on screen.
    var calloutDuration: Double = 5

    func trigger(_ kind: EffectKind) {
        let effect: Effect = switch kind {
        case .fireworks: Fireworks(size: size)
        case .confetti: Confetti(size: size)
        }
        lock.withLock { effects.append((CACurrentMediaTime(), effect)) }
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

    func render(on pixelBuffer: CVPixelBuffer, settings: RenderSettings) {
        let now = CACurrentMediaTime()
        let duration = calloutDuration
        let (active, currentCallout) = lock.withLock { () -> ([(start: CFTimeInterval, effect: Effect)], (start: CFTimeInterval, callout: Callout)?) in
            effects.removeAll { now - $0.start > $0.effect.duration }
            if let c = callout, now - c.start > duration { callout = nil }
            return (effects, callout)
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
        for item in active {
            ctx.saveGState()
            item.effect.draw(in: ctx, size: size, t: now - item.start)
            ctx.restoreGState()
        }
        if let currentCallout {
            ctx.saveGState()
            drawCallout(ctx, currentCallout.callout, t: now - currentCallout.start, duration: duration)
            ctx.restoreGState()
        }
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

// MARK: - Effects

protocol Effect {
    var duration: Double { get }
    func draw(in ctx: CGContext, size: CGSize, t: Double)
}

private func randomColor(saturation: CGFloat = 0.85) -> CGColor {
    let c = NSColor(hue: .random(in: 0...1), saturation: saturation, brightness: 1, alpha: 1).usingColorSpace(.sRGB)!
    return CGColor(srgbRed: c.redComponent, green: c.greenComponent, blue: c.blueComponent, alpha: 1)
}

struct Fireworks: Effect {
    struct Burst {
        let origin: CGPoint
        let launchX: CGFloat
        let start: Double
        let color: CGColor
        let velocities: [CGVector]
    }

    let duration = 4.5
    let bursts: [Burst]
    private let launchTime = 0.55, burstTime = 1.8, gravity: CGFloat = 160, drag: CGFloat = 1.6

    init(size: CGSize) {
        bursts = (0..<7).map { i in
            let origin = CGPoint(x: .random(in: size.width * 0.12...size.width * 0.88),
                                 y: .random(in: size.height * 0.5...size.height * 0.88))
            let velocities = (0..<90).map { _ -> CGVector in
                let angle = CGFloat.random(in: 0..<(2 * .pi))
                let speed = CGFloat.random(in: 120...340)
                return CGVector(dx: cos(angle) * speed, dy: sin(angle) * speed)
            }
            return Burst(origin: origin,
                         launchX: origin.x + .random(in: -60...60),
                         start: Double(i) * 0.38 + .random(in: 0...0.15),
                         color: randomColor(),
                         velocities: velocities)
        }
    }

    func draw(in ctx: CGContext, size: CGSize, t: Double) {
        ctx.setBlendMode(.plusLighter)
        for b in bursts {
            let tb = t - b.start
            guard tb >= 0 else { continue }
            if tb < launchTime {
                // Rocket rising
                let p = CGFloat(1 - pow(1 - tb / launchTime, 2))
                let x = b.launchX + (b.origin.x - b.launchX) * p
                let y = b.origin.y * p
                ctx.setFillColor(CGColor(red: 1, green: 0.9, blue: 0.7, alpha: 0.9))
                ctx.fillEllipse(in: CGRect(x: x - 3, y: y - 3, width: 6, height: 6))
                ctx.setFillColor(CGColor(red: 1, green: 0.7, blue: 0.3, alpha: 0.35))
                ctx.fillEllipse(in: CGRect(x: x - 2, y: y - 22, width: 4, height: 18))
                continue
            }
            let tau = CGFloat(tb - launchTime)
            guard tau < CGFloat(burstTime) else { continue }
            let fade = 1 - tau / CGFloat(burstTime)
            for (i, v) in b.velocities.enumerated() {
                let flicker = 0.75 + 0.25 * sin(Double(i) * 1.7 + Double(tau) * 30)
                ctx.setFillColor(b.color.copy(alpha: fade * CGFloat(flicker))!)
                for (dt, r) in [(0.0, 3.2), (0.05, 2.2), (0.10, 1.4)] as [(CGFloat, CGFloat)] {
                    let tt = max(0, tau - dt)
                    let k = (1 - exp(-drag * tt)) / drag
                    let x = b.origin.x + v.dx * k
                    let y = b.origin.y + v.dy * k - 0.5 * gravity * tt * tt
                    ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
                }
            }
        }
    }
}

struct Confetti: Effect {
    struct Piece {
        let x: CGFloat, speed: CGFloat, delay: Double
        let swayAmp: CGFloat, swayFreq: Double, phase: Double
        let rotSpeed: Double, w: CGFloat, h: CGFloat
        let color: CGColor
    }

    let duration = 5.5
    let pieces: [Piece]

    init(size: CGSize) {
        pieces = (0..<180).map { _ in
            Piece(x: .random(in: 0...size.width), speed: .random(in: 160...320), delay: .random(in: 0...1.5),
                  swayAmp: .random(in: 10...40), swayFreq: .random(in: 1.5...4), phase: .random(in: 0...6.28),
                  rotSpeed: .random(in: -8...8), w: .random(in: 8...13), h: .random(in: 12...20),
                  color: randomColor(saturation: 0.75))
        }
    }

    func draw(in ctx: CGContext, size: CGSize, t: Double) {
        let fade = t > duration - 0.7 ? CGFloat((duration - t) / 0.7) : 1
        for p in pieces {
            let tp = t - p.delay
            guard tp > 0 else { continue }
            let y = size.height + 20 - p.speed * CGFloat(tp)
            guard y > -30 else { continue }
            let x = p.x + p.swayAmp * CGFloat(sin(p.swayFreq * tp + p.phase))
            ctx.saveGState()
            ctx.translateBy(x: x, y: y)
            ctx.rotate(by: CGFloat(p.rotSpeed * tp))
            // Fake 3D flip by squashing width.
            ctx.scaleBy(x: CGFloat(abs(cos(tp * 3 + p.phase))) * 0.8 + 0.2, y: 1)
            ctx.setFillColor(p.color.copy(alpha: fade)!)
            ctx.fill(CGRect(x: -p.w / 2, y: -p.h / 2, width: p.w, height: p.h))
            ctx.restoreGState()
        }
    }
}
