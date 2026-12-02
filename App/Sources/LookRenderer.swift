import CoreVideo
import Foundation
import Metal
import QuartzCore

/// A look's `look.json`.
struct LookManifest: Codable, Equatable {
    struct Param: Codable, Equatable {
        var id: String
        var name: String?
        var help: String?
        var min: Double?
        var max: Double?
        var `default`: Double?

        var title: String { name ?? id }
        var lower: Double { min ?? 0 }
        var upper: Double { Swift.max(max ?? 1, lower + 0.001) }
        var initial: Double { Swift.min(Swift.max(`default` ?? lower, lower), upper) }
    }

    var name: String
    var description: String?
    var params: [Param]?
    /// Whether the look reads the person mask (costs a segmentation pass). Defaults to true.
    var usesMask: Bool?
    /// Optional letter: ⌃⌥<letter> toggles the look.
    var hotkey: String?

    var allParams: [Param] { params ?? [] }
    var needsMask: Bool { usesMask ?? true }
}

/// A look whose shader compiled into a render pipeline.
final class CompiledLook: @unchecked Sendable {
    let manifest: LookManifest
    let pipeline: MTLRenderPipelineState

    init(manifest: LookManifest, pipeline: MTLRenderPipelineState) {
        self.manifest = manifest
        self.pipeline = pipeline
    }
}

/// A look that is switched on, with its current parameter values.
struct ActiveLook {
    let id: String
    let compiled: CompiledLook
    let params: [Float]
    /// `fx.time` counts from here.
    let start: CFTimeInterval
}

enum LookError: LocalizedError {
    case noMetal
    case badParamID(String)
    case compile(String)

    var errorDescription: String? {
        switch self {
        case .noMetal: "Metal is not available"
        case .badParamID(let id): "Parameter id “\(id)” must be a valid identifier (letters, digits, _)"
        case .compile(let message): message
        }
    }
}

/// Runs look shaders (Metal fragment shaders compiled at runtime) over the output frame.
final class LookRenderer: @unchecked Sendable {
    let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private var cache: CVMetalTextureCache?
    private var emptyMask: MTLTexture?
    private let lock = NSLock()
    private var _active: [ActiveLook] = []
    private var slowFrames: [String: Int] = [:]

    /// Called on the render thread when a look fails on the GPU or is too slow: (look id, message).
    var onFailure: ((String, String) -> Void)?

    /// A look's frames may take this long on the GPU (for a while) before it gets turned off.
    private let slowLimit: Double = 0.040
    private let slowFrameCount = 15

    init() {
        device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
        if let device {
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
            emptyMask = device.makeTexture(descriptor: desc)
            var zero: UInt8 = 0
            emptyMask?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 1)
        }
    }

    var active: [ActiveLook] {
        get { lock.withLock { _active } }
        set { lock.withLock { _active = newValue } }
    }

    // MARK: Compiling

    func compile(source: String, manifest: LookManifest) throws -> CompiledLook {
        guard let device else { throw LookError.noMetal }
        let full = try Self.fullSource(user: source, manifest: manifest)
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: full, options: nil)
        } catch {
            throw LookError.compile(Self.cleanDiagnostics(error.localizedDescription))
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "camfx_vertex")
        desc.fragmentFunction = library.makeFunction(name: "camfx_fragment")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        do {
            return CompiledLook(manifest: manifest, pipeline: try device.makeRenderPipelineState(descriptor: desc))
        } catch {
            throw LookError.compile(error.localizedDescription)
        }
    }

    /// Prelude + generated `Params` + the look's source + the entry points.
    static func fullSource(user: String, manifest: LookManifest) throws -> String {
        for param in manifest.allParams {
            let valid = param.id.first.map { $0 == "_" || ($0.isASCII && $0.isLetter) } == true
                && param.id.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
            if !valid { throw LookError.badParamID(param.id) }
        }
        let fields = manifest.allParams.map { "    float \($0.id);\n" }.joined()
        return """
        \(prelude)
        #line 1 "params"
        struct Params {
        \(fields)};
        #line 1 "look.metal"
        \(user)
        #line 1 "camfx-entry"
        \(entry)
        """
    }

    /// Keeps the compiler's messages, minus the noise about the generated wrapper.
    private static func cleanDiagnostics(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let kept = lines.filter { !$0.hasPrefix("program_source:") }
        let result = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return String((result.isEmpty ? text : result).prefix(4000))
    }

    // MARK: Rendering

    /// Runs `looks` in order, each reading the previous one's output.
    /// Returns the final buffer (which is `frame` itself if nothing could run).
    func render(_ looks: [ActiveLook], frame: CVPixelBuffer, camera: CVPixelBuffer, mask: CVPixelBuffer?,
                pool: CVPixelBufferPool, now: CFTimeInterval) -> CVPixelBuffer {
        guard let queue, let cache, !looks.isEmpty else { return frame }
        var keep: [CVMetalTexture] = []
        defer { CVMetalTextureCacheFlush(cache, 0) }

        guard let cameraTexture = texture(camera, .bgra8Unorm, cache, &keep),
              let maskTexture = mask.flatMap({ texture($0, .r8Unorm, cache, &keep) }) ?? emptyMask
        else { return frame }

        let width = Float(CVPixelBufferGetWidth(frame)), height = Float(CVPixelBufferGetHeight(frame))
        var current = frame
        var submitted: [(id: String, buffer: MTLCommandBuffer)] = []

        for look in looks {
            var next: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &next)
            guard let next,
                  let source = texture(current, .bgra8Unorm, cache, &keep),
                  let target = texture(next, .bgra8Unorm, cache, &keep),
                  let commands = queue.makeCommandBuffer()
            else { break }

            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { break }
            encoder.setRenderPipelineState(look.compiled.pipeline)
            encoder.setFragmentTexture(source, index: 0)
            encoder.setFragmentTexture(cameraTexture, index: 1)
            encoder.setFragmentTexture(maskTexture, index: 2)
            var uniforms: [Float] = [width, height, Float(now - look.start), 0]
            encoder.setFragmentBytes(&uniforms, length: uniforms.count * 4, index: 0)
            var params = look.params.isEmpty ? [Float(0)] : look.params
            encoder.setFragmentBytes(&params, length: params.count * 4, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            commands.commit()
            submitted.append((look.id, commands))
            current = next
        }

        for (id, commands) in submitted {
            commands.waitUntilCompleted()
            if commands.status == .error {
                onFailure?(id, "Turned off: GPU error (\(commands.error?.localizedDescription ?? "unknown"))")
                continue
            }
            let seconds = commands.gpuEndTime - commands.gpuStartTime
            let count = seconds > slowLimit ? slowFrames[id, default: 0] + 1 : 0
            slowFrames[id] = count
            if count >= slowFrameCount {
                slowFrames[id] = 0
                onFailure?(id, "Turned off: too slow (\(Int(seconds * 1000)) ms per frame)")
            }
        }
        return current
    }

    private func texture(_ buffer: CVPixelBuffer, _ format: MTLPixelFormat, _ cache: CVMetalTextureCache,
                         _ keep: inout [CVMetalTexture]) -> MTLTexture? {
        var cvTexture: CVMetalTexture?
        let attributes = [kCVMetalTextureUsage: MTLTextureUsage([.shaderRead, .renderTarget]).rawValue] as CFDictionary
        guard CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, buffer, attributes, format,
            CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &cvTexture
        ) == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        keep.append(cvTexture)
        return texture
    }

    // MARK: Shader source

    /// Everything a look can use. Documented in Looks/README.md — keep the two in sync.
    static let prelude = """
    #line 1 "camfx-prelude"
    #include <metal_stdlib>
    using namespace metal;

    struct CamFX {
        float2 uv;          // 0…1, origin bottom-left (y up)
        float2 resolution;  // output size in pixels
        float time;         // seconds since the look was turned on
        float aspect;       // width / height
        texture2d<float> frameTex;
        texture2d<float> cameraTex;
        texture2d<float> maskTex;
        sampler smp;

        float4 frame(float2 p) const { return frameTex.sample(smp, float2(p.x, 1.0 - p.y)); }
        float4 camera(float2 p) const { return cameraTex.sample(smp, float2(p.x, 1.0 - p.y)); }
        float mask(float2 p) const { return maskTex.sample(smp, float2(p.x, 1.0 - p.y)).r; }
        float4 frame() const { return frame(uv); }
        float4 camera() const { return camera(uv); }
        float mask() const { return mask(uv); }
        float2 pixel() const { return uv * resolution; }
        float2 texel() const { return 1.0 / resolution; }
    };

    inline float fx_hash(float2 p) {
        p = fract(p * float2(123.34, 456.21));
        p += dot(p, p + 45.32);
        return fract(p.x * p.y);
    }

    inline float2 fx_hash2(float2 p) {
        float n = fx_hash(p);
        return float2(n, fx_hash(p + n + 17.17));
    }

    inline float fx_noise(float2 p) {
        float2 i = floor(p), f = fract(p);
        float2 u = f * f * (3.0 - 2.0 * f);
        float a = fx_hash(i), b = fx_hash(i + float2(1, 0));
        float c = fx_hash(i + float2(0, 1)), d = fx_hash(i + float2(1, 1));
        return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
    }

    inline float fx_fbm(float2 p, int octaves = 5) {
        float v = 0.0, a = 0.5;
        for (int i = 0; i < octaves; i++) {
            v += a * fx_noise(p);
            p = p * 2.03 + float2(17.3, 9.1);
            a *= 0.5;
        }
        return v;
    }

    inline float3 fx_hsv2rgb(float3 c) {
        float3 p = abs(fract(c.xxx + float3(0.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0);
        return c.z * mix(float3(1.0), saturate(p - 1.0), c.y);
    }

    inline float fx_luma(float3 c) { return dot(c, float3(0.299, 0.587, 0.114)); }
    """

    private static let entry = """
    struct CamFXVertexOut {
        float4 position [[position]];
        float2 uv;
    };

    struct CamFXUniforms {
        float2 resolution;
        float time;
        float pad;
    };

    vertex CamFXVertexOut camfx_vertex(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        CamFXVertexOut out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = p;
        return out;
    }

    fragment float4 camfx_fragment(CamFXVertexOut in [[stage_in]],
                                   texture2d<float> frameTex [[texture(0)]],
                                   texture2d<float> cameraTex [[texture(1)]],
                                   texture2d<float> maskTex [[texture(2)]],
                                   constant CamFXUniforms& u [[buffer(0)]],
                                   constant Params& params [[buffer(1)]]) {
        constexpr sampler smp(filter::linear, address::clamp_to_edge);
        CamFX fx = { in.uv, u.resolution, u.time, u.resolution.x / u.resolution.y, frameTex, cameraTex, maskTex, smp };
        float4 c = look(fx, params);
        return float4(saturate(c.rgb), 1.0);
    }
    """
}
