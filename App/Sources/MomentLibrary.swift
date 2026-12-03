import AppKit
import Combine
import os.log

private let log = Logger(subsystem: "camfx.app", category: "moments")

/// Finds moments (built-in and in the user's Moments folder), loads their scripts, reloads them when
/// their files change, keeps their settings, and triggers them.
@MainActor
final class MomentLibrary: ObservableObject {
    struct Entry: Identifiable, Equatable {
        let id: String
        var directory: URL
        var builtIn: Bool
        var manifest: MomentManifest?
        var error: String?
        var name: String { manifest?.name ?? id }
        var hotkeyLetter: Character? { PluginFiles.hotkeyLetter(manifest?.hotkey) }
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var values: [String: [String: Double]] {
        didSet { defaults.set(values, forKey: "moments.values") }
    }
    /// Per-moment text that replaces the manifest's `text`.
    @Published private(set) var texts: [String: String] {
        didSet { defaults.set(texts, forKey: "moments.texts") }
    }

    /// ~/Library/Application Support/CamFX/Moments — moments here override built-ins with the same folder name.
    let userDirectory = PluginFiles.userDirectory("Moments")
    private let builtInDirectory = PluginFiles.builtInDirectory("Moments")
    private let overlay: OverlayRenderer
    private let defaults = UserDefaults.standard
    private let loadQueue = DispatchQueue(label: "camfx.moments.load", qos: .userInitiated)
    private var scripts: [String: MomentScript] = [:]
    private var fingerprints: [String: String] = [:]
    private var timer: Timer?

    init(overlay: OverlayRenderer) {
        self.overlay = overlay
        values = defaults.dictionary(forKey: "moments.values") as? [String: [String: Double]] ?? [:]
        texts = defaults.dictionary(forKey: "moments.texts") as? [String: String] ?? [:]
        overlay.onMomentFailure = { [weak self] id, message in
            Task { @MainActor in self?.fail(id, message) }
        }
        PluginFiles.installUserDirectory(userDirectory, readmeFrom: builtInDirectory)
        reload()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    // MARK: Using moments

    /// Starts a moment with its saved settings, optionally overridden for this run.
    func trigger(_ id: String, params overrides: [String: Double] = [:], text: String? = nil) throws {
        guard let entry = entries.first(where: { $0.id == id }) else { throw MomentError("No moment named “\(id)”") }
        guard let script = scripts[id] else {
            throw MomentError("“\(id)” can't run: \(entry.error ?? "it hasn't loaded yet")")
        }
        var params = values[id] ?? [:]
        for (key, value) in overrides { params[key] = value }
        overlay.trigger(id, script: script, params: params, text: text ?? self.text(id))
    }

    func stop(_ id: String? = nil) { overlay.stopMoments(id) }

    func value(_ id: String, _ param: LookManifest.Param) -> Double {
        values[id]?[param.id] ?? param.initial
    }

    func setValue(_ id: String, _ paramID: String, _ value: Double) {
        values[id, default: [:]][paramID] = value
    }

    func resetValues(_ id: String) {
        values[id] = nil
        texts[id] = nil
    }

    /// The moment's text: the user's, or the manifest's default. Nil if the moment has no text.
    func text(_ id: String) -> String? {
        guard let manifestText = entries.first(where: { $0.id == id })?.manifest?.text else { return nil }
        return texts[id] ?? manifestText
    }

    func setText(_ id: String, _ text: String) { texts[id] = text }

    func openFolder() { NSWorkspace.shared.open(userDirectory) }

    // MARK: Loading

    /// Rescans both folders and reloads moments whose files changed.
    func reload() {
        let found = PluginFiles.scan(builtIn: builtInDirectory, user: userDirectory, manifest: "moment.json")
        var next: [Entry] = []
        for (id, location) in found {
            let fingerprint = Self.fingerprint(location.url)
            if fingerprints[id] == fingerprint, let existing = entries.first(where: { $0.id == id }) {
                next.append(existing)
                continue
            }
            fingerprints[id] = fingerprint
            var entry = Entry(id: id, directory: location.url, builtIn: location.builtIn,
                              error: entries.first { $0.id == id }?.error)
            do {
                let (manifest, source) = try Self.read(location.url)
                entry.manifest = manifest
                load(id, source: source, manifest: manifest)
            } catch {
                entry.error = "Could not load: \(error.localizedDescription)"
            }
            next.append(entry)
        }
        for id in Set(entries.map(\.id)).subtracting(found.keys) {
            scripts[id] = nil
            fingerprints[id] = nil
        }
        next.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if next != entries { entries = next }
    }

    private func load(_ id: String, source: String, manifest: MomentManifest) {
        loadQueue.async { [weak self] in
            let result = Result { try MomentScript(source: source, manifest: manifest) }
            Task { @MainActor in self?.finishLoad(id, result) }
        }
    }

    private func finishLoad(_ id: String, _ result: Result<MomentScript, Error>) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        switch result {
        case .success(let script):
            scripts[id] = script
            entries[index].manifest = script.manifest
            entries[index].error = nil
            log.notice("moment \(id, privacy: .public) loaded")
        case .failure(let error):
            // The last good version (if any) stays usable while the error is shown.
            entries[index].error = error.localizedDescription
            log.error("moment \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func fail(_ id: String, _ message: String) {
        overlay.stopMoments(id)
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].error = message }
        log.error("moment \(id, privacy: .public): \(message, privacy: .public)")
    }

    // MARK: Editing (used by the MCP tools)

    func files(of id: String) throws -> (manifest: String, source: String, builtIn: Bool) {
        guard let entry = entries.first(where: { $0.id == id }) else { throw MomentError("No moment named “\(id)”") }
        let manifest = try String(contentsOf: entry.directory.appendingPathComponent("moment.json"), encoding: .utf8)
        let source = try String(contentsOf: entry.directory.appendingPathComponent("moment.js"), encoding: .utf8)
        return (manifest, source, entry.builtIn)
    }

    /// Saves a moment to the user folder, test-runs it offscreen for its whole duration, and loads it.
    /// Returns the error from loading or the test run (nil if it ran cleanly) and the slowest frame's time.
    func write(id: String, manifestData: Data, source: String) async throws -> (error: String?, slowestMs: Double) {
        guard PluginFiles.isValidID(id) else {
            throw MomentError("Invalid id “\(id)”: use lower-case letters, digits, - and _")
        }
        let manifest: MomentManifest
        do {
            manifest = try JSONDecoder().decode(MomentManifest.self, from: manifestData)
        } catch {
            throw MomentError("Invalid manifest: \(error)")
        }
        let directory = userDirectory.appendingPathComponent(id)
        try PluginFiles.write(directory, files: [("moment.json", manifestData), ("moment.js", Data(source.utf8))])
        fingerprints[id] = Self.fingerprint(directory)
        entries.removeAll { $0.id == id }
        entries.append(Entry(id: id, directory: directory, builtIn: false, manifest: manifest))
        entries.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let params = values[id] ?? [:], text = texts[id]
        let (loaded, test) = await withCheckedContinuation { continuation in
            loadQueue.async {
                let loaded = Result { try MomentScript(source: source, manifest: manifest) }
                let test = Result { try MomentScript.simulate(source: source, manifest: manifest, params: params, text: text) }
                continuation.resume(returning: (loaded, test))
            }
        }
        finishLoad(id, loaded)
        switch (loaded, test) {
        case (.failure(let error), _):
            return (error.localizedDescription, 0)
        case (_, .failure(let error)):
            if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].error = error.localizedDescription }
            return (error.localizedDescription, 0)
        case (.success, .success(let run)):
            return (nil, run.slowestMs)
        }
    }

    /// Renders frames of a moment offscreen, over a stand-in scene, without showing it on the camera.
    func preview(_ id: String, times: [Double], params overrides: [String: Double] = [:], text: String? = nil) async throws -> [CGImage] {
        let files = try files(of: id)
        let manifest = try JSONDecoder().decode(MomentManifest.self, from: Data(files.manifest.utf8))
        var params = values[id] ?? [:]
        for (key, value) in overrides { params[key] = value }
        let text = text ?? self.text(id)
        let result = await withCheckedContinuation { continuation in
            loadQueue.async {
                continuation.resume(returning: Result {
                    try MomentScript.simulate(source: files.source, manifest: manifest, params: params, text: text, captureTimes: times)
                })
            }
        }
        return try result.get().frames
    }

    /// Moves a user moment to the Trash. Built-in moments can't be deleted.
    func delete(id: String) throws {
        guard let entry = entries.first(where: { $0.id == id }) else { throw MomentError("No moment named “\(id)”") }
        guard !entry.builtIn else { throw MomentError("“\(id)” is built in and can't be deleted") }
        overlay.stopMoments(id)
        try FileManager.default.trashItem(at: entry.directory, resultingItemURL: nil)
        reload()
    }

    // MARK: Files

    private static func read(_ directory: URL) throws -> (MomentManifest, String) {
        let data = try Data(contentsOf: directory.appendingPathComponent("moment.json"))
        let manifest = try JSONDecoder().decode(MomentManifest.self, from: data)
        let source = try String(contentsOf: directory.appendingPathComponent("moment.js"), encoding: .utf8)
        return (manifest, source)
    }

    private static func fingerprint(_ directory: URL) -> String {
        PluginFiles.fingerprint(directory, files: ["moment.json", "moment.js"])
    }
}
