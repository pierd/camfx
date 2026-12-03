import AppKit
import CoreText
import JavaScriptCore
import QuartzCore

/// A moment's `moment.json`.
struct MomentManifest: Codable, Equatable {
    var name: String
    var description: String?
    /// Seconds. The moment ends after this (or earlier, if `frame` returns false).
    var duration: Double?
    /// Optional letter: ⌃⌥<letter> triggers the moment.
    var hotkey: String?
    /// Whether the moment reads `m.face` (costs a face detection pass while it runs).
    var usesFace: Bool?
    /// Default text passed as `m.text`. The user can change it in Settings; agents can override it per trigger.
    var text: String?
    var params: [LookManifest.Param]?

    var allParams: [LookManifest.Param] { params ?? [] }
    var length: Double { min(max(duration ?? 4, 0.1), 120) }
    var needsFace: Bool { usesFace ?? false }
}

struct MomentError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One loaded `moment.js` in its own JavaScript context.
/// JavaScriptCore serializes access, but a script is meant to be driven from one thread at a time.
final class MomentScript: @unchecked Sendable {
    let manifest: MomentManifest
    private let context: JSContext
    private let run: JSValue
    private var exception: JSValue?

    static let width = CGFloat(CamFXShared.width)
    static let height = CGFloat(CamFXShared.height)

    init(source: String, manifest: MomentManifest) throws {
        self.manifest = manifest
        context = JSContext()
        context.name = manifest.name
        MomentScript.limitExecutionTime(context, seconds: 0.5)
        var caught: JSValue?
        context.exceptionHandler = { _, value in caught = value }
        let measure: @convention(block) (String, String, Double, Double, Bool) -> [Double] = { text, family, size, weight, italic in
            let line = MomentCanvas.line(text, font: MomentCanvas.font(family: family, size: size, weight: weight, italic: italic))
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            return [width, Double(ascent), Double(descent)]
        }
        context.setObject(measure, forKeyedSubscript: "__measure" as NSString)
        context.evaluateScript(MomentScript.prelude, withSourceURL: URL(string: "camfx-prelude.js"))
        if let caught { throw MomentError("Internal error in the moment runtime: \(caught)") }
        context.evaluateScript(source, withSourceURL: URL(string: "moment.js"))
        if let caught { throw MomentError(MomentScript.describe(caught)) }
        guard context.objectForKeyedSubscript("frame")?.isObject == true else {
            throw MomentError("moment.js must define function frame(g, t, m)")
        }
        run = context.objectForKeyedSubscript("__run")
        context.exceptionHandler = { [weak self] _, value in self?.exception = value }
    }

    /// Creates the `m` object for one run of the moment.
    func makeInstance(params: [String: Double], text: String?) -> JSValue {
        var values: [String: Double] = [:]
        for param in manifest.allParams { values[param.id] = params[param.id] ?? param.initial }
        let m = JSValue(newObjectIn: context)!
        m.setObject(Double(Self.width), forKeyedSubscript: "width" as NSString)
        m.setObject(Double(Self.height), forKeyedSubscript: "height" as NSString)
        m.setObject(manifest.length, forKeyedSubscript: "duration" as NSString)
        m.setObject(values, forKeyedSubscript: "params" as NSString)
        m.setObject(text ?? manifest.text ?? "", forKeyedSubscript: "text" as NSString)
        return m
    }

    /// Runs `frame` for time `t` and draws the result into `ctx` (bottom-left origin, as CamFX's overlay uses).
    /// Returns false when the moment has finished. Throws on script errors.
    func draw(_ m: JSValue, t: Double, face: FaceInfo, in ctx: CGContext) throws -> Bool {
        let r = face.rect
        m.setObject([
            "x": Double(r.minX * Self.width),
            "y": Double((1 - r.maxY) * Self.height),
            "width": Double(r.width * Self.width),
            "height": Double(r.height * Self.height),
            "visible": Double(face.visible),
        ], forKeyedSubscript: "face" as NSString)
        exception = nil
        let result = run.call(withArguments: [m, t])
        if let exception { throw MomentError(Self.describe(exception)) }
        guard let count = context.objectForKeyedSubscript("__n")?.toInt32(), count > 0,
              let ops = context.objectForKeyedSubscript("__ops"),
              let raw = JSObjectGetTypedArrayBytesPtr(context.jsGlobalContextRef, ops.jsValueRef, nil)
        else { return result?.toBool() ?? true }
        let strings = context.objectForKeyedSubscript("__strs")?.toArray() as? [String] ?? []
        let buffer = UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Double.self), count: Int(count))
        MomentCanvas.replay(buffer, strings: strings, in: ctx, size: CGSize(width: Self.width, height: Self.height))
        return result?.toBool() ?? true
    }

    private static func describe(_ exception: JSValue) -> String {
        let line = exception.objectForKeyedSubscript("line")?.toInt32() ?? 0
        var message = exception.toString() ?? "Unknown error"
        if message.contains("execution terminated") {
            message = "Stopped after running for 0.5 s without returning (an endless loop?)"
        }
        let stack = exception.objectForKeyedSubscript("stack")?.toString() ?? ""
        let location = stack.split(separator: "\n").first { $0.contains("moment.js") }.map(String.init)
        if line > 0 { return "moment.js:\(line): \(message)" + (location.map { " (at \($0))" } ?? "") }
        return message
    }

    /// Stops runaway scripts (an endless loop would otherwise freeze the camera).
    /// JSContextGroupSetExecutionTimeLimit is exported by JavaScriptCore but not in the public headers.
    private static func limitExecutionTime(_ context: JSContext, seconds: Double) {
        typealias Callback = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
        typealias SetLimit = @convention(c) (JSContextGroupRef, Double, Callback?, UnsafeMutableRawPointer?) -> Void
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else { return }
        let setLimit = unsafeBitCast(symbol, to: SetLimit.self)
        setLimit(JSContextGetGroup(context.jsGlobalContextRef), seconds, nil, nil)
    }

    // MARK: Offscreen runs (tests and previews)

    /// Runs a moment from t = 0 at 30 fps on a stand-in scene, capturing frames at `captureTimes`.
    /// Throws on script errors. Returns the captured frames and the slowest frame's time.
    static func simulate(source: String, manifest: MomentManifest, params: [String: Double] = [:], text: String? = nil,
                         captureTimes: [Double] = [], until end: Double? = nil) throws -> (frames: [CGImage], slowestMs: Double) {
        let script = try MomentScript(source: source, manifest: manifest)
        let m = script.makeInstance(params: params, text: text)
        let w = Int(width), h = Int(height)
        guard let layer = makeContext(width: w, height: h) else { throw MomentError("Could not create a drawing context") }
        let captures = captureTimes.sorted()
        // A test run (no captures) covers at most 15 s, so a long moment can't stall it.
        let last = min(end ?? (captures.isEmpty ? 15 : captures.last!), manifest.length)
        let face = StandIn.face
        var frames: [CGImage] = []
        var slowest = 0.0
        var nextCapture = 0
        var frame = 0
        var running = true
        while true {
            let t = Double(frame) / 30
            if t > last + 1e-6 { break }
            layer.clear(CGRect(x: 0, y: 0, width: w, height: h))
            let start = CACurrentMediaTime()
            if running {
                do {
                    running = try script.draw(m, t: t, face: face, in: layer)
                } catch let error as MomentError {
                    throw MomentError("At t = \(String(format: "%.2f", t)) s: \(error.message)")
                }
            }
            let ms = (CACurrentMediaTime() - start) * 1000
            slowest = max(slowest, ms)
            if ms > 250 {
                throw MomentError(String(format: "At t = %.2f s: frame() took %.0f ms; it has to stay well under 30 ms", t, ms))
            }
            while nextCapture < captures.count, captures[nextCapture] <= t + 1e-6 {
                if let image = composite(layer, width: w, height: h, t: t) { frames.append(image) }
                nextCapture += 1
            }
            if nextCapture >= captures.count && !running { break }
            frame += 1
        }
        return (frames, slowest)
    }

    private static func makeContext(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    /// The moment's layer over a stand-in scene (a grey silhouette where a person would sit).
    private static func composite(_ layer: CGContext, width: Int, height: Int, t: Double) -> CGImage? {
        guard let ctx = makeContext(width: width, height: height), let overlay = layer.makeImage() else { return nil }
        StandIn.draw(in: ctx, size: CGSize(width: width, height: height))
        ctx.draw(overlay, in: CGRect(x: 0, y: 0, width: width, height: height))
        let label = MomentCanvas.line(String(format: "t = %.2f s · preview", t), font: MomentCanvas.font(family: "sans-serif", size: 18, weight: 500, italic: false))
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.7))
        ctx.textPosition = CGPoint(x: 14, y: 14)
        CTLineDraw(label, ctx)
        return ctx.makeImage()
    }

    /// A neutral scene with a person-shaped silhouette, for previews without the camera.
    enum StandIn {
        /// The silhouette's head, in look coordinates (bottom-left origin, 0…1).
        static let face = FaceInfo(rect: CGRect(x: 0.4375, y: 0.47, width: 0.125, height: 0.28), visible: 1)

        static func draw(in ctx: CGContext, size: CGSize) {
            let colors = [CGColor(srgbRed: 0.20, green: 0.23, blue: 0.28, alpha: 1), CGColor(srgbRed: 0.36, green: 0.39, blue: 0.44, alpha: 1)]
            let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil)!
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            ctx.setFillColor(CGColor(srgbRed: 0.55, green: 0.57, blue: 0.6, alpha: 1))
            let head = CGRect(x: face.rect.minX * size.width, y: face.rect.minY * size.height,
                              width: face.rect.width * size.width, height: face.rect.height * size.height).insetBy(dx: -8, dy: -12)
            ctx.fillEllipse(in: head)
            let body = CGMutablePath()
            body.move(to: CGPoint(x: size.width * 0.25, y: 0))
            body.addCurve(to: CGPoint(x: size.width * 0.44, y: size.height * 0.42),
                          control1: CGPoint(x: size.width * 0.28, y: size.height * 0.3), control2: CGPoint(x: size.width * 0.36, y: size.height * 0.4))
            body.addLine(to: CGPoint(x: size.width * 0.56, y: size.height * 0.42))
            body.addCurve(to: CGPoint(x: size.width * 0.75, y: 0),
                          control1: CGPoint(x: size.width * 0.64, y: size.height * 0.4), control2: CGPoint(x: size.width * 0.72, y: size.height * 0.3))
            ctx.addPath(body)
            ctx.fillPath()
        }
    }

    // MARK: JavaScript side

    /// Defines the canvas object `g`, which records drawing commands into a Float64Array that Swift replays
    /// (one bridge crossing per frame instead of one per call). Opcodes must match MomentCanvas.Op.
    static let prelude = #"""
    var __ops = new Float64Array(16384), __n = 0, __strs = [], __strIndex = {};
    function __reserve(k) {
      if (__n + k > __ops.length) {
        if (__n + k > 4000000) throw new Error('Too many drawing commands in one frame');
        var bigger = new Float64Array(Math.max(__ops.length * 2, __n + k));
        bigger.set(__ops); __ops = bigger;
      }
    }
    function __str(s) {
      s = String(s);
      var i = __strIndex[s];
      if (i === undefined) { i = __strs.length; __strs.push(s); __strIndex[s] = i; }
      return i;
    }
    function __push() { __reserve(arguments.length); for (var i = 0; i < arguments.length; i++) __ops[__n++] = +arguments[i] || 0; }

    var __named = { black:'#000', white:'#fff', red:'#f00', lime:'#0f0', green:'#008000', blue:'#00f', yellow:'#ff0',
      cyan:'#0ff', aqua:'#0ff', magenta:'#f0f', fuchsia:'#f0f', orange:'#ffa500', purple:'#800080', pink:'#ffc0cb',
      hotpink:'#ff69b4', deeppink:'#ff1493', gray:'#808080', grey:'#808080', silver:'#c0c0c0', gold:'#ffd700',
      brown:'#a52a2a', navy:'#000080', teal:'#008080', maroon:'#800000', olive:'#808000', skyblue:'#87ceeb',
      coral:'#ff7f50', salmon:'#fa8072', crimson:'#dc143c', indigo:'#4b0082', violet:'#ee82ee', turquoise:'#40e0d0',
      transparent:'rgba(0,0,0,0)' };
    var __colors = {}, __colorCount = 0;
    function __hsl(h, s, l) {
      h = (((h % 360) + 360) % 360) / 360;
      function f(n) { var k = (n + h * 12) % 12; var a = s * Math.min(l, 1 - l); return l - a * Math.max(-1, Math.min(k - 3, 9 - k, 1)); }
      return [f(0), f(8), f(4)];
    }
    function __color(c) {
      if (c && c.__gradient) return c.stops.length ? c.stops[0][1] : [0, 0, 0, 0];
      if (typeof c !== 'string') return [0, 0, 0, 1];
      var hit = __colors[c];
      if (hit) return hit;
      var s = c.trim().toLowerCase(), r = [0, 0, 0, 1];
      if (__named[s]) s = __named[s];
      if (s[0] === '#') {
        var h = s.slice(1);
        if (h.length === 3 || h.length === 4) h = h.split('').map(function (x) { return x + x; }).join('');
        r = [parseInt(h.slice(0, 2), 16) / 255, parseInt(h.slice(2, 4), 16) / 255, parseInt(h.slice(4, 6), 16) / 255,
             h.length >= 8 ? parseInt(h.slice(6, 8), 16) / 255 : 1];
      } else {
        var m = s.match(/^(rgba?|hsla?)\(([^)]*)\)$/);
        if (m) {
          var p = m[2].split(/[\s,\/]+/).filter(Boolean);
          var alpha = p.length > 3 ? (p[3].slice(-1) === '%' ? parseFloat(p[3]) / 100 : parseFloat(p[3])) : 1;
          if (m[1][0] === 'r') {
            var ch = function (x) { return x.slice(-1) === '%' ? parseFloat(x) / 100 : parseFloat(x) / 255; };
            r = [ch(p[0]), ch(p[1]), ch(p[2]), alpha];
          } else {
            var rgb = __hsl(parseFloat(p[0]), parseFloat(p[1]) / 100, parseFloat(p[2]) / 100);
            r = [rgb[0], rgb[1], rgb[2], alpha];
          }
        }
      }
      for (var i = 0; i < 4; i++) r[i] = isNaN(r[i]) ? 0 : Math.max(0, Math.min(1, r[i]));
      if (++__colorCount > 4096) { __colors = {}; __colorCount = 0; }
      __colors[c] = r;
      return r;
    }
    var __fonts = {};
    function __font(f) {
      var hit = __fonts[f];
      if (hit) return hit;
      var r = { size: 10, weight: 400, italic: 0, family: 'sans-serif' };
      var m = String(f).match(/([\d.]+)px\s+(.+)$/);
      if (m) {
        r.size = parseFloat(m[1]);
        r.family = m[2].split(',')[0].trim().replace(/^['"]|['"]$/g, '');
        var before = String(f).slice(0, m.index).toLowerCase().split(/\s+/);
        for (var i = 0; i < before.length; i++) {
          var w = before[i];
          if (w === 'italic' || w === 'oblique') r.italic = 1;
          else if (w === 'bold' || w === 'bolder') r.weight = 700;
          else if (w === 'lighter') r.weight = 300;
          else if (/^[1-9]00$/.test(w)) r.weight = parseInt(w, 10);
        }
      }
      __fonts[f] = r;
      return r;
    }
    function __Gradient(kind, a) { this.__gradient = true; this.kind = kind; this.a = a; this.stops = []; }
    __Gradient.prototype.addColorStop = function (offset, color) {
      this.stops.push([Math.max(0, Math.min(1, offset)), __color(color)]);
      this.stops.sort(function (x, y) { return x[0] - y[0]; });
    };

    var __blends = ['source-over', 'lighter', 'multiply', 'screen', 'overlay', 'darken', 'lighten', 'color-dodge',
      'color-burn', 'hard-light', 'soft-light', 'difference', 'exclusion', 'hue', 'saturation', 'color', 'luminosity',
      'destination-out', 'source-atop', 'copy'];
    var __caps = { butt: 0, round: 1, square: 2 }, __joins = { miter: 0, round: 1, bevel: 2 };
    var __aligns = { start: 0, left: 0, center: 1, end: 2, right: 2 };
    var __baselines = { alphabetic: 0, top: 1, hanging: 1, middle: 2, bottom: 3, ideographic: 3 };
    var __state = ['fillStyle', 'strokeStyle', 'lineWidth', 'globalAlpha', 'globalCompositeOperation', 'font',
      'textAlign', 'textBaseline', 'lineCap', 'lineJoin', 'miterLimit', 'shadowColor', 'shadowBlur', 'shadowOffsetX', 'shadowOffsetY'];

    function __G(w, h) { this.width = w; this.height = h; this.__reset(); }
    __G.prototype = {
      __reset: function () {
        this.fillStyle = '#000'; this.strokeStyle = '#000'; this.lineWidth = 1; this.globalAlpha = 1;
        this.globalCompositeOperation = 'source-over'; this.font = '10px sans-serif'; this.textAlign = 'start';
        this.textBaseline = 'alphabetic'; this.lineCap = 'butt'; this.lineJoin = 'miter'; this.miterLimit = 10;
        this.shadowColor = 'rgba(0,0,0,0)'; this.shadowBlur = 0; this.shadowOffsetX = 0; this.shadowOffsetY = 0;
        this.__stack = []; this.__blend = -1; this.__shadow = '';
      },
      __style: function () {
        var b = __blends.indexOf(this.globalCompositeOperation);
        if (b < 0) b = 0;
        if (b !== this.__blend) { __push(23, b); this.__blend = b; }
        var sc = __color(this.shadowColor);
        var key = this.shadowBlur + ',' + this.shadowOffsetX + ',' + this.shadowOffsetY + ',' + sc.join(',');
        if (key !== this.__shadow) {
          __push(24, this.shadowBlur, this.shadowOffsetX, this.shadowOffsetY, sc[0], sc[1], sc[2], sc[3] * this.globalAlpha);
          this.__shadow = key;
        }
      },
      __alpha: function (c) { return c[3] * Math.max(0, Math.min(1, this.globalAlpha)); },
      __gradient: function (gr, target, x, y, w, h) {
        var a = gr.a, n = gr.stops.length;
        __push(22, gr.kind, a[0], a[1], a[2], a[3], a[4], a[5], target, x || 0, y || 0, w || 0, h || 0, n);
        for (var i = 0; i < n; i++) {
          var s = gr.stops[i];
          __push(s[0], s[1][0], s[1][1], s[1][2], this.__alpha(s[1]));
        }
      },
      save: function () {
        var copy = {};
        for (var i = 0; i < __state.length; i++) copy[__state[i]] = this[__state[i]];
        this.__stack.push(copy);
        __push(1);
      },
      restore: function () {
        var s = this.__stack.pop();
        if (!s) return;
        for (var k in s) this[k] = s[k];
        __push(2);
        this.__blend = -1; this.__shadow = '';
      },
      translate: function (x, y) { __push(3, x, y); },
      rotate: function (a) { __push(4, a); },
      scale: function (x, y) { __push(5, x, y === undefined ? x : y); },
      transform: function (a, b, c, d, e, f) { __push(6, a, b, c, d, e, f); },
      setTransform: function (a, b, c, d, e, f) {
        if (a === undefined) { a = 1; b = 0; c = 0; d = 1; e = 0; f = 0; }
        __push(7, a, b, c, d, e, f);
      },
      resetTransform: function () { __push(7, 1, 0, 0, 1, 0, 0); },
      beginPath: function () { __push(8); },
      moveTo: function (x, y) { __push(9, x, y); },
      lineTo: function (x, y) { __push(10, x, y); },
      quadraticCurveTo: function (cx, cy, x, y) { __push(11, cx, cy, x, y); },
      bezierCurveTo: function (a, b, c, d, x, y) { __push(12, a, b, c, d, x, y); },
      arc: function (x, y, r, a0, a1, ccw) { __push(13, x, y, Math.max(0, r), a0, a1, ccw ? 1 : 0); },
      ellipse: function (x, y, rx, ry, rot, a0, a1, ccw) { __push(14, x, y, Math.max(0, rx), Math.max(0, ry), rot, a0, a1, ccw ? 1 : 0); },
      rect: function (x, y, w, h) { __push(15, x, y, w, h); },
      roundRect: function (x, y, w, h, r) { __push(27, x, y, w, h, Array.isArray(r) ? r[0] : (r || 0)); },
      closePath: function () { __push(16); },
      fill: function (rule) {
        this.__style();
        if (this.fillStyle && this.fillStyle.__gradient) { this.__gradient(this.fillStyle, 0); return; }
        var c = __color(this.fillStyle);
        __push(17, c[0], c[1], c[2], this.__alpha(c), rule === 'evenodd' ? 1 : 0);
      },
      stroke: function () {
        this.__style();
        var c = __color(this.strokeStyle);
        __push(18, c[0], c[1], c[2], this.__alpha(c), this.lineWidth, __caps[this.lineCap] || 0, __joins[this.lineJoin] || 0, this.miterLimit);
      },
      clip: function (rule) { __push(25, rule === 'evenodd' ? 1 : 0); },
      fillRect: function (x, y, w, h) {
        this.__style();
        if (this.fillStyle && this.fillStyle.__gradient) { this.__gradient(this.fillStyle, 1, x, y, w, h); return; }
        var c = __color(this.fillStyle);
        __push(19, x, y, w, h, c[0], c[1], c[2], this.__alpha(c));
      },
      strokeRect: function (x, y, w, h) {
        this.__style();
        var c = __color(this.strokeStyle);
        __push(20, x, y, w, h, c[0], c[1], c[2], this.__alpha(c), this.lineWidth);
      },
      clearRect: function () {},
      __text: function (text, x, y, maxWidth, strokeWidth, style) {
        this.__style();
        var f = __font(this.font), c = __color(style);
        __push(21, __str(text), x, y, __str(f.family), f.size, f.weight, f.italic, __aligns[this.textAlign] || 0,
          __baselines[this.textBaseline] || 0, c[0], c[1], c[2], this.__alpha(c), maxWidth || 0, strokeWidth);
      },
      fillText: function (text, x, y, maxWidth) { this.__text(text, x, y, maxWidth, 0, this.fillStyle); },
      strokeText: function (text, x, y, maxWidth) { this.__text(text, x, y, maxWidth, Math.max(0.01, this.lineWidth), this.strokeStyle); },
      measureText: function (text) {
        var f = __font(this.font);
        var r = __measure(String(text), f.family, f.size, f.weight, !!f.italic);
        return { width: r[0], actualBoundingBoxAscent: r[1], actualBoundingBoxDescent: r[2],
                 fontBoundingBoxAscent: r[1], fontBoundingBoxDescent: r[2] };
      },
      createLinearGradient: function (x0, y0, x1, y1) { return new __Gradient(0, [x0, y0, 0, x1, y1, 0]); },
      createRadialGradient: function (x0, y0, r0, x1, y1, r1) { return new __Gradient(1, [x0, y0, r0, x1, y1, r1]); },
      setLineDash: function () {},
      getLineDash: function () { return []; },
      drawImage: function () { throw new Error('drawImage is not supported in CamFX moments'); },
    };

    var g = new __G(1280, 720);
    function __run(m, t) {
      __n = 0; __strs = []; __strIndex = {};
      g.__reset();
      m.t = t;
      m.progress = Math.min(1, t / m.duration);
      if (!m.__started) {
        m.__started = true;
        if (typeof start === 'function') start(m);
      }
      return frame(g, t, m) !== false;
    }
    function random(a, b) {
      if (Array.isArray(a)) return a[Math.floor(Math.random() * a.length)];
      if (b === undefined) { b = a === undefined ? 1 : a; a = 0; }
      return a + Math.random() * (b - a);
    }
    function clamp(x, lo, hi) { return Math.max(lo, Math.min(hi, x)); }
    function lerp(a, b, k) { return a + (b - a) * k; }
    var ease = {
      inQuad: function (k) { return k * k; },
      outQuad: function (k) { return k * (2 - k); },
      inOutQuad: function (k) { return k < 0.5 ? 2 * k * k : -1 + (4 - 2 * k) * k; },
      outCubic: function (k) { return 1 - Math.pow(1 - k, 3); },
      outBack: function (k) { var c = 1.70158; return 1 + (c + 1) * Math.pow(k - 1, 3) + c * Math.pow(k - 1, 2); },
      outElastic: function (k) { return k === 0 || k === 1 ? k : Math.pow(2, -10 * k) * Math.sin((k * 10 - 0.75) * (2 * Math.PI) / 3) + 1; },
    };
    """#
}

/// Replays the drawing commands recorded by the JavaScript canvas onto a CGContext.
enum MomentCanvas {
    static let blendModes: [CGBlendMode] = [
        .normal, .plusLighter, .multiply, .screen, .overlay, .darken, .lighten, .colorDodge,
        .colorBurn, .hardLight, .softLight, .difference, .exclusion, .hue, .saturation, .color, .luminosity,
        .destinationOut, .sourceAtop, .copy,
    ]

    static func replay(_ ops: UnsafeBufferPointer<Double>, strings: [String], in ctx: CGContext, size: CGSize) {
        ctx.saveGState()
        // Canvas coordinates: origin top-left, y down.
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        let base = ctx.ctm
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        var depth = 0
        var i = 0
        let n = ops.count
        func next() -> Double {
            defer { i += 1 }
            return i < n ? ops[i] : 0
        }
        func cg() -> CGFloat { CGFloat(next()) }
        func point() -> CGPoint { CGPoint(x: cg(), y: cg()) }
        func color() -> CGColor { CGColor(srgbRed: cg(), green: cg(), blue: cg(), alpha: cg()) }
        /// fill/stroke/clip consume CG's current path; canvas keeps it, so put it back.
        func keepingPath(_ body: () -> Void) {
            let path = ctx.isPathEmpty ? nil : ctx.path
            body()
            if let path { ctx.addPath(path) }
        }

        while i < n {
            let op = Int(next())
            switch op {
            case 1:
                ctx.saveGState(); depth += 1
            case 2:
                if depth > 0 { ctx.restoreGState(); depth -= 1 }
            case 3:
                ctx.translateBy(x: cg(), y: cg())
            case 4:
                ctx.rotate(by: cg())
            case 5:
                ctx.scaleBy(x: cg(), y: cg())
            case 6:
                ctx.concatenate(CGAffineTransform(a: cg(), b: cg(), c: cg(), d: cg(), tx: cg(), ty: cg()))
            case 7:
                let t = CGAffineTransform(a: cg(), b: cg(), c: cg(), d: cg(), tx: cg(), ty: cg())
                ctx.concatenate(ctx.ctm.inverted())
                ctx.concatenate(base)
                ctx.concatenate(t)
            case 8:
                ctx.beginPath()
            case 9:
                ctx.move(to: point())
            case 10:
                let p = point()
                if ctx.isPathEmpty { ctx.move(to: p) } else { ctx.addLine(to: p) }
            case 11:
                let c = point(), p = point()
                if ctx.isPathEmpty { ctx.move(to: c) }
                ctx.addQuadCurve(to: p, control: c)
            case 12:
                let c1 = point(), c2 = point(), p = point()
                if ctx.isPathEmpty { ctx.move(to: c1) }
                ctx.addCurve(to: p, control1: c1, control2: c2)
            case 13:
                let c = point(), r = cg(), a0 = cg(), a1 = cg(), ccw = next() != 0
                ctx.addArc(center: c, radius: r, startAngle: a0, endAngle: a1, clockwise: ccw)
            case 14:
                let c = point(), rx = cg(), ry = cg(), rot = cg(), a0 = cg(), a1 = cg(), ccw = next() != 0
                if rx > 0, ry > 0 {
                    let t = CGAffineTransform(translationX: c.x, y: c.y).rotated(by: rot).scaledBy(x: rx, y: ry)
                    let path = CGMutablePath()
                    path.addArc(center: .zero, radius: 1, startAngle: a0, endAngle: a1, clockwise: ccw, transform: t)
                    ctx.addPath(path)
                }
            case 15:
                ctx.addRect(CGRect(x: cg(), y: cg(), width: cg(), height: cg()))
            case 27:
                let rect = CGRect(x: cg(), y: cg(), width: cg(), height: cg()).standardized
                let r = max(0, min(cg(), min(rect.width, rect.height) / 2))
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
            case 16:
                if !ctx.isPathEmpty { ctx.closePath() }
            case 17:
                let c = color(), evenOdd = next() != 0
                keepingPath {
                    ctx.setFillColor(c)
                    ctx.fillPath(using: evenOdd ? .evenOdd : .winding)
                }
            case 18:
                let c = color(), width = cg(), cap = Int(next()), join = Int(next()), miter = cg()
                keepingPath {
                    ctx.setStrokeColor(c)
                    ctx.setLineWidth(width)
                    ctx.setLineCap([.butt, .round, .square][min(max(cap, 0), 2)])
                    ctx.setLineJoin([.miter, .round, .bevel][min(max(join, 0), 2)])
                    ctx.setMiterLimit(miter)
                    ctx.strokePath()
                }
            case 19:
                let rect = CGRect(x: cg(), y: cg(), width: cg(), height: cg()), c = color()
                keepingPath {
                    ctx.setFillColor(c)
                    ctx.fill(rect)
                }
            case 20:
                let rect = CGRect(x: cg(), y: cg(), width: cg(), height: cg()), c = color(), width = cg()
                keepingPath {
                    ctx.setStrokeColor(c)
                    ctx.setLineWidth(width)
                    ctx.stroke(rect)
                }
            case 21:
                drawText(ctx, strings: strings, next: next)
            case 22:
                drawGradient(ctx, next: next)
            case 23:
                let index = Int(next())
                ctx.setBlendMode(blendModes.indices.contains(index) ? blendModes[index] : .normal)
            case 24:
                let blur = cg(), ox = cg(), oy = cg(), c = color()
                // Shadow offsets are in device space, where y points up.
                ctx.setShadow(offset: CGSize(width: ox, height: -oy), blur: blur, color: c.alpha > 0 ? c : nil)
            case 25:
                let evenOdd = next() != 0
                if !ctx.isPathEmpty {
                    let path = ctx.path
                    ctx.clip(using: evenOdd ? .evenOdd : .winding)
                    if let path { ctx.addPath(path) }
                }
            default:
                i = n  // Unknown opcode: the buffer is out of step, stop.
            }
        }
        while depth > 0 { ctx.restoreGState(); depth -= 1 }
        ctx.restoreGState()
    }

    private static func drawText(_ ctx: CGContext, strings: [String], next: () -> Double) {
        let textIndex = Int(next()), x = CGFloat(next()), y = CGFloat(next()), familyIndex = Int(next())
        let size = next(), weight = next(), italic = next() != 0
        let align = Int(next()), baseline = Int(next())
        let c = CGColor(srgbRed: CGFloat(next()), green: CGFloat(next()), blue: CGFloat(next()), alpha: CGFloat(next()))
        let maxWidth = CGFloat(next()), strokeWidth = CGFloat(next())
        guard strings.indices.contains(textIndex), size > 0 else { return }
        let family = strings.indices.contains(familyIndex) ? strings[familyIndex] : "sans-serif"
        let font = font(family: family, size: size, weight: weight, italic: italic)
        let line = line(strings[textIndex], font: font)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        let squeeze = maxWidth > 0 && width > maxWidth ? maxWidth / width : 1
        let drawn = width * squeeze
        let dx: CGFloat = align == 1 ? -drawn / 2 : align == 2 ? -drawn : 0
        let dy: CGFloat = switch baseline {
        case 1: ascent
        case 2: (ascent - descent) / 2
        case 3: -descent
        default: 0
        }
        ctx.saveGState()
        ctx.translateBy(x: x + dx, y: y + dy)
        ctx.scaleBy(x: squeeze, y: 1)
        if strokeWidth > 0 {
            ctx.setTextDrawingMode(.stroke)
            ctx.setStrokeColor(c)
            ctx.setLineWidth(strokeWidth)
        } else {
            ctx.setTextDrawingMode(.fill)
            ctx.setFillColor(c)
        }
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private static func drawGradient(_ ctx: CGContext, next: () -> Double) {
        let kind = Int(next())
        let a = (0..<6).map { _ in CGFloat(next()) }
        let target = Int(next())
        let rect = CGRect(x: CGFloat(next()), y: CGFloat(next()), width: CGFloat(next()), height: CGFloat(next()))
        let count = Int(next())
        var locations: [CGFloat] = [], colors: [CGColor] = []
        for _ in 0..<max(count, 0) {
            locations.append(CGFloat(next()))
            colors.append(CGColor(srgbRed: CGFloat(next()), green: CGFloat(next()), blue: CGFloat(next()), alpha: CGFloat(next())))
        }
        guard count > 0, let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: locations)
        else { return }
        let path = ctx.isPathEmpty ? nil : ctx.path
        ctx.saveGState()
        if target == 1 { ctx.clip(to: rect) } else if path != nil { ctx.clip() } else { ctx.restoreGState(); return }
        let options: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        if kind == 1 {
            ctx.drawRadialGradient(gradient, startCenter: CGPoint(x: a[0], y: a[1]), startRadius: a[2],
                                   endCenter: CGPoint(x: a[3], y: a[4]), endRadius: a[5], options: options)
        } else {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: a[0], y: a[1]), end: CGPoint(x: a[3], y: a[4]), options: options)
        }
        ctx.restoreGState()
        if let path { ctx.addPath(path) }
    }

    // MARK: Text

    private static let fontLock = NSLock()
    nonisolated(unsafe) private static var fonts: [String: CTFont] = [:]

    nonisolated(unsafe) private static var lines: [String: CTLine] = [:]

    /// Laid-out text, cached: moments typically draw the same few strings every frame.
    static func line(_ text: String, font: CTFont) -> CTLine {
        let key = "\(text)|\(CTFontCopyPostScriptName(font))|\(CTFontGetSize(font))"
        if let cached = fontLock.withLock({ lines[key] }) { return cached }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        fontLock.withLock {
            if lines.count > 512 { lines.removeAll() }
            lines[key] = line
        }
        return line
    }

    /// CSS-like font lookup: generic families, family names or PostScript names, with weight and italic.
    static func font(family: String, size: Double, weight: Double, italic: Bool) -> CTFont {
        let key = "\(family)|\(size)|\(weight)|\(italic)"
        if let cached = fontLock.withLock({ fonts[key] }) { return cached }
        let size = CGFloat(min(max(size, 1), 2000))
        let nsWeight: NSFont.Weight = switch weight {
        case ..<150: .ultraLight
        case ..<250: .thin
        case ..<350: .light
        case ..<450: .regular
        case ..<550: .medium
        case ..<650: .semibold
        case ..<750: .bold
        case ..<850: .heavy
        default: .black
        }
        var font: CTFont
        switch family.lowercased() {
        case "sans-serif", "system-ui", "-apple-system", "ui-sans-serif", "blinkmacsystemfont":
            font = NSFont.systemFont(ofSize: size, weight: nsWeight) as CTFont
        case "monospace", "ui-monospace":
            font = NSFont.monospacedSystemFont(ofSize: size, weight: nsWeight) as CTFont
        case "serif", "ui-serif":
            let descriptor = NSFont.systemFont(ofSize: size, weight: nsWeight).fontDescriptor.withDesign(.serif)
            font = (descriptor.flatMap { NSFont(descriptor: $0, size: size) } ?? NSFont.systemFont(ofSize: size, weight: nsWeight)) as CTFont
        case "rounded", "ui-rounded":
            let descriptor = NSFont.systemFont(ofSize: size, weight: nsWeight).fontDescriptor.withDesign(.rounded)
            font = (descriptor.flatMap { NSFont(descriptor: $0, size: size) } ?? NSFont.systemFont(ofSize: size, weight: nsWeight)) as CTFont
        default:
            let traits: [CFString: Any] = [kCTFontWeightTrait: nsWeight.rawValue]
            let byFamily = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family, kCTFontTraitsAttribute: traits] as CFDictionary)
            let byName = CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute: family] as CFDictionary)
            if let match = CTFontDescriptorCreateMatchingFontDescriptor(byName, nil) {
                font = CTFontCreateWithFontDescriptor(match, size, nil)
            } else if let match = CTFontDescriptorCreateMatchingFontDescriptor(byFamily, nil) {
                font = CTFontCreateWithFontDescriptor(match, size, nil)
            } else {
                font = NSFont.systemFont(ofSize: size, weight: nsWeight) as CTFont
            }
        }
        if italic, let slanted = CTFontCreateCopyWithSymbolicTraits(font, size, nil, .traitItalic, .traitItalic) {
            font = slanted
        }
        fontLock.withLock {
            if fonts.count > 256 { fonts.removeAll() }
            fonts[key] = font
        }
        return font
    }
}
