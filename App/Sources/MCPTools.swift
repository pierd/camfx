import CoreImage
import Foundation
import QuartzCore

/// The tools CamFX offers agents over MCP: write looks, switch them, and look at the result.
@MainActor
enum CamFXTools {
    static let instructions = """
    CamFX is the user's virtual camera (macOS). "Looks" are Metal fragment shaders applied live to their video.
    Workflow: call get_look_api once to learn the shader API and manifest format. Create or update a look with \
    write_look (it compiles straight away and returns compiler errors to fix). Check the result with snapshot, \
    which returns frames of the live camera output, and iterate. Use set_look to switch looks and tune parameters.
    Create new looks under new ids rather than editing built-in ones. Writing a built-in's id makes a user copy \
    that replaces it.
    """

    private static let ciContext = CIContext()

    static func make(state: AppState) -> [MCPTool] {
        let looks = state.looks
        return [
            MCPTool(
                name: "get_look_api",
                description: "Returns the reference for writing looks: folder layout, look.json manifest format, the look() entry point, the CamFX inputs (frame, camera, person mask, time) and helper functions. Read this before writing a look.",
                inputSchema: schema([:])
            ) { _ in
                guard let url = Bundle.main.resourceURL?.appendingPathComponent("Looks/README.md"),
                      let text = try? String(contentsOf: url, encoding: .utf8) else {
                    throw MCPToolError("The look reference is missing from the app bundle")
                }
                return [textBlock(text)]
            },

            MCPTool(
                name: "list_looks",
                description: "Lists all looks (built-in and user), whether each is on, its parameters with current values, and any compile error. Also returns the camera status.",
                inputSchema: schema([:])
            ) { _ in
                let list: [[String: Any]] = looks.entries.map { entry in
                    var item: [String: Any] = [
                        "id": entry.id,
                        "name": entry.name,
                        "builtIn": entry.builtIn,
                        "enabled": looks.isEnabled(entry.id),
                    ]
                    if let description = entry.manifest?.description { item["description"] = description }
                    if let letter = entry.hotkeyLetter { item["hotkey"] = "ctrl+option+\(letter)" }
                    if let error = entry.error { item["error"] = error }
                    if let text = looks.text(entry.id) { item["text"] = text }
                    item["params"] = entry.manifest?.allParams.map { param in
                        ["id": param.id, "name": param.title, "min": param.lower, "max": param.upper,
                         "default": param.initial, "value": looks.value(entry.id, param)]
                    } ?? []
                    return item
                }
                return [try jsonBlock(["camera": state.statusText, "looks": list])]
            },

            MCPTool(
                name: "read_look",
                description: "Returns a look's look.json and look.metal.",
                inputSchema: schema(["id": ["type": "string", "description": "Look id (folder name)."]], required: ["id"])
            ) { args in
                let files = try looks.files(of: try string(args, "id"))
                return [textBlock("look.json\(files.builtIn ? " (built-in)" : ""):\n\(files.manifest)\n\nlook.metal:\n\(files.source)")]
            },

            MCPTool(
                name: "write_look",
                description: "Creates or replaces a user look and compiles it immediately. Returns compiler errors if it doesn't compile (the files are still saved and the last good version keeps running). By default the look is also switched on.",
                inputSchema: schema([
                    "id": ["type": "string", "description": "Folder name: lower-case letters, digits, - and _. E.g. \"underwater\"."],
                    "manifest": ["type": "object", "description": "The look.json contents: {name, description?, hotkey?, usesMask?, params?: [{id, name?, min?, max?, default?, help?}]}."],
                    "source": ["type": "string", "description": "The look.metal source, defining float4 look(thread const CamFX& fx, constant Params& p)."],
                    "enable": ["type": "boolean", "description": "Switch the look on after writing it. Default true."],
                ], required: ["id", "manifest", "source"])
            ) { args in
                let id = try string(args, "id")
                guard let manifest = args["manifest"] as? [String: Any] else { throw MCPToolError("manifest must be an object") }
                let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                let source = try string(args, "source")
                let overridesBuiltIn = looks.entries.contains { $0.id == id && $0.builtIn }
                let error = try await looks.write(id: id, manifestData: data, source: source)
                if let error {
                    return [textBlock("Saved, but it doesn't compile:\n\(error)")]
                }
                if args["enable"] as? Bool ?? true { looks.setEnabled(id, true) }
                var message = "Compiled. Look “\(id)” is \(looks.isEnabled(id) ? "on" : "off")."
                if overridesBuiltIn { message += " (This user copy replaces the built-in look with the same id.)" }
                return [textBlock(message)]
            },

            MCPTool(
                name: "set_look",
                description: "Switches a look on or off and/or sets its parameters or text. Several looks can be on at once; they run in the order they were switched on.",
                inputSchema: schema([
                    "id": ["type": "string"],
                    "enabled": ["type": "boolean"],
                    "params": ["type": "object", "description": "Parameter id → number.", "additionalProperties": ["type": "number"]],
                    "text": ["type": "string", "description": "For looks with a `text` in their manifest: the text to show (\\n for new lines)."],
                    "reset_params": ["type": "boolean", "description": "Reset all parameters (and text) to their defaults first."],
                ], required: ["id"])
            ) { args in
                let id = try string(args, "id")
                guard let entry = looks.entries.first(where: { $0.id == id }) else { throw MCPToolError("No look named “\(id)”") }
                if args["reset_params"] as? Bool == true { looks.resetValues(id) }
                if let params = args["params"] as? [String: Any] {
                    let known = Set(entry.manifest?.allParams.map(\.id) ?? [])
                    for (key, value) in params {
                        guard known.contains(key) else { throw MCPToolError("“\(id)” has no parameter “\(key)”. It has: \(known.sorted().joined(separator: ", "))") }
                        guard let number = value as? NSNumber else { throw MCPToolError("Parameter “\(key)” must be a number") }
                        looks.setValue(id, key, number.doubleValue)
                    }
                }
                if let text = args["text"] as? String {
                    guard entry.manifest?.text != nil else { throw MCPToolError("“\(id)” has no text (add \"text\" to its manifest)") }
                    looks.setText(id, text)
                }
                if let enabled = args["enabled"] as? Bool { looks.setEnabled(id, enabled) }
                return [textBlock("Look “\(id)” is \(looks.isEnabled(id) ? "on" : "off").")]
            },

            MCPTool(
                name: "delete_look",
                description: "Moves a user look to the Trash. Built-in looks can't be deleted.",
                inputSchema: schema(["id": ["type": "string"]], required: ["id"])
            ) { args in
                let id = try string(args, "id")
                try looks.delete(id: id)
                return [textBlock("Moved “\(id)” to the Trash.")]
            },

            MCPTool(
                name: "snapshot",
                description: "Returns frames of the live virtual-camera output (what people in a call see, with looks, backgrounds and overlays), as JPEG. This is the user's real camera. If no app is using the camera, it is switched on for a short while. Looks animate from the moment they are switched on, so use delay_seconds to let intros play, and several frames to judge motion.",
                inputSchema: schema([
                    "delay_seconds": ["type": "number", "description": "Wait this long before the first frame. Default 0.5, max 10."],
                    "frames": ["type": "integer", "description": "Number of frames, 1–4. Default 1."],
                    "interval_seconds": ["type": "number", "description": "Time between frames. Default 0.5."],
                    "width": ["type": "integer", "description": "Image width in pixels, 160–1280. Default 640."],
                ])
            ) { args in
                try await snapshot(state: state, args: args)
            },
        ]
    }

    // MARK: Snapshot

    private static func snapshot(state: AppState, args: [String: Any]) async throws -> [[String: Any]] {
        let delay = min(max(number(args, "delay_seconds") ?? 0.5, 0), 10)
        let frames = min(max(Int(number(args, "frames") ?? 1), 1), 4)
        let interval = min(max(number(args, "interval_seconds") ?? 0.5, 0.05), 5)
        let width = min(max(Int(number(args, "width") ?? 640), 160), 1280)

        let wasRunning = state.cameraRunning
        state.keepCameraAwake(for: 15 + delay + Double(frames) * interval)
        guard state.cameraRunning else { throw MCPToolError("The camera isn't running: \(state.statusText)") }
        // A camera that just started needs a moment for exposure to settle.
        try await sleep(delay + (wasRunning ? 0 : 1.5))

        var content: [[String: Any]] = []
        for index in 0..<frames {
            if index > 0 { try await sleep(interval) }
            let after = CACurrentMediaTime()
            guard let frame = try await nextFrame(state: state, after: after - 0.04, timeout: 3) else {
                throw MCPToolError("No frames from the camera: \(state.statusText)")
            }
            guard let jpeg = encode(frame, width: width) else { throw MCPToolError("Could not encode the frame") }
            content.append(["type": "image", "data": jpeg, "mimeType": "image/jpeg"])
        }
        let on = state.looks.enabled.compactMap { id in state.looks.entries.first { $0.id == id }?.name }
        content.append(textBlock("Looks on: \(on.isEmpty ? "none" : on.joined(separator: ", ")). Background: \(state.background.title)."))
        return content
    }

    private static func nextFrame(state: AppState, after: CFTimeInterval, timeout: Double) async throws -> CVPixelBuffer? {
        let deadline = CACurrentMediaTime() + timeout
        while CACurrentMediaTime() < deadline {
            if let latest = state.pipeline.latestFrame, latest.time > after { return latest.buffer }
            try await sleep(0.03)
        }
        return nil
    }

    private static func encode(_ buffer: CVPixelBuffer, width: Int) -> String? {
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = CGFloat(width) / image.extent.width
        let scaled = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        let options = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.8]
        return ciContext.jpegRepresentation(of: scaled, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: options)?
            .base64EncodedString()
    }

    // MARK: Helpers

    private static func sleep(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func schema(_ properties: [String: Any], required: [String] = []) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { schema["required"] = required }
        return schema
    }

    private static func string(_ args: [String: Any], _ key: String) throws -> String {
        guard let value = args[key] as? String else { throw MCPToolError("“\(key)” is required and must be a string") }
        return value
    }

    private static func number(_ args: [String: Any], _ key: String) -> Double? {
        (args[key] as? NSNumber)?.doubleValue
    }

    private static func textBlock(_ text: String) -> [String: Any] {
        ["type": "text", "text": text]
    }

    private static func jsonBlock(_ object: Any) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return textBlock(String(decoding: data, as: UTF8.self))
    }
}
