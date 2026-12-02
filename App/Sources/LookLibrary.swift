import AppKit
import Combine
import QuartzCore
import os.log

private let log = Logger(subsystem: "camfx.app", category: "looks")

/// Finds looks (built-in and in the user's Looks folder), compiles them, reloads them when
/// their files change, and keeps track of which are on and their parameter values.
@MainActor
final class LookLibrary: ObservableObject {
    struct Entry: Identifiable, Equatable {
        let id: String
        var directory: URL
        var builtIn: Bool
        var manifest: LookManifest?
        var error: String?
        var name: String { manifest?.name ?? id }

        /// The manifest's hotkey letter, unless it's missing, invalid or taken by a built-in shortcut.
        var hotkeyLetter: Character? {
            guard let key = manifest?.hotkey?.uppercased(), key.count == 1, let letter = key.first,
                  HotKeys.letterKeyCodes[letter] != nil, !LookLibrary.reservedHotkeys.contains(letter)
            else { return nil }
            return letter
        }
    }

    /// Letters already used by ⌃⌥ shortcuts (confetti, fireworks, hide callout).
    nonisolated static let reservedHotkeys: Set<Character> = ["C", "F", "H"]

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var enabled: [String] {
        didSet { defaults.set(enabled, forKey: "looks.enabled") }
    }
    @Published private(set) var values: [String: [String: Double]] {
        didSet { defaults.set(values, forKey: "looks.values") }
    }
    /// Per-look text that replaces the manifest's `text`.
    @Published private(set) var texts: [String: String] {
        didSet { defaults.set(texts, forKey: "looks.texts") }
    }

    /// ~/Library/Application Support/CamFX/Looks — looks here override built-ins with the same folder name.
    let userDirectory: URL
    private let builtInDirectory = Bundle.main.resourceURL?.appendingPathComponent("Looks")
    private let renderer: LookRenderer
    private let defaults = UserDefaults.standard
    private let compileQueue = DispatchQueue(label: "camfx.looks.compile", qos: .userInitiated)
    private var compiled: [String: CompiledLook] = [:]
    private var fingerprints: [String: String] = [:]
    private var startTimes: [String: CFTimeInterval] = [:]
    private var renderedTexts: [String: (key: String, text: LookText?)] = [:]
    private var timer: Timer?

    init(renderer: LookRenderer) {
        self.renderer = renderer
        enabled = defaults.stringArray(forKey: "looks.enabled") ?? []
        values = defaults.dictionary(forKey: "looks.values") as? [String: [String: Double]] ?? [:]
        texts = defaults.dictionary(forKey: "looks.texts") as? [String: String] ?? [:]
        userDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CamFX/Looks")
        let now = CACurrentMediaTime()
        for id in enabled { startTimes[id] = now }

        renderer.onFailure = { [weak self] id, message in
            Task { @MainActor in self?.fail(id, message) }
        }
        installUserDirectory()
        reload()
        // Polling is simple and cheap for a handful of small files, and catches edits inside subfolders.
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    var needsMask: Bool {
        enabled.contains { id in entries.first { $0.id == id }?.manifest?.needsMask ?? false }
    }

    func isEnabled(_ id: String) -> Bool { enabled.contains(id) }

    func setEnabled(_ id: String, _ on: Bool) {
        guard on != isEnabled(id) else { return }
        if on {
            startTimes[id] = CACurrentMediaTime()
            enabled.append(id)
        } else {
            enabled.removeAll { $0 == id }
        }
        push()
    }

    func toggle(_ id: String) { setEnabled(id, !isEnabled(id)) }

    func value(_ id: String, _ param: LookManifest.Param) -> Double {
        values[id]?[param.id] ?? param.initial
    }

    func setValue(_ id: String, _ paramID: String, _ value: Double) {
        values[id, default: [:]][paramID] = value
        push()
    }

    func resetValues(_ id: String) {
        values[id] = nil
        texts[id] = nil
        push()
    }

    /// The text a look shows: the user's, or the manifest's default. Nil if the look has no text.
    func text(_ id: String) -> String? {
        guard let manifestText = entries.first(where: { $0.id == id })?.manifest?.text else { return nil }
        return texts[id] ?? manifestText
    }

    func setText(_ id: String, _ text: String) {
        texts[id] = text
        push()
    }

    func openFolder() {
        NSWorkspace.shared.open(userDirectory)
    }

    /// Rescans both folders; recompiles looks whose files changed (or all, with `force`).
    func reload(force: Bool = false) {
        var found: [String: (url: URL, builtIn: Bool)] = [:]
        for (directory, builtIn) in [(builtInDirectory, true), (userDirectory, false)] {
            guard let directory,
                  let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            else { continue }
            for item in items where FileManager.default.fileExists(atPath: item.appendingPathComponent("look.json").path) {
                found[item.lastPathComponent] = (item, builtIn)
            }
        }

        var next: [Entry] = []
        for (id, location) in found {
            let fingerprint = Self.fingerprint(location.url)
            if !force, fingerprints[id] == fingerprint, let existing = entries.first(where: { $0.id == id }) {
                next.append(existing)
                continue
            }
            fingerprints[id] = fingerprint
            var entry = Entry(id: id, directory: location.url, builtIn: location.builtIn)
            do {
                let data = try Data(contentsOf: location.url.appendingPathComponent("look.json"))
                entry.manifest = try JSONDecoder().decode(LookManifest.self, from: data)
                let source = try String(contentsOf: location.url.appendingPathComponent("look.metal"), encoding: .utf8)
                entry.error = entries.first { $0.id == id }?.error
                compile(id, source: source, manifest: entry.manifest!)
            } catch {
                entry.error = "Could not load: \(error.localizedDescription)"
                log.error("look \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            next.append(entry)
        }

        let removed = Set(entries.map(\.id)).subtracting(found.keys)
        for id in removed {
            compiled[id] = nil
            fingerprints[id] = nil
        }
        next.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if next != entries { entries = next }
        if !removed.isEmpty { push() }
    }

    // MARK: Editing (used by the MCP tools)

    /// Folder names for user looks: lower-case letters, digits, - and _.
    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.first != "-"
            && id.allSatisfy { ($0.isASCII && ($0.isLowercase || $0.isNumber)) || $0 == "-" || $0 == "_" }
    }

    /// Reads a look's manifest and shader from disk.
    func files(of id: String) throws -> (manifest: String, source: String, builtIn: Bool) {
        guard let entry = entries.first(where: { $0.id == id }) else { throw MCPToolError("No look named “\(id)”") }
        let manifest = try String(contentsOf: entry.directory.appendingPathComponent("look.json"), encoding: .utf8)
        let source = try String(contentsOf: entry.directory.appendingPathComponent("look.metal"), encoding: .utf8)
        return (manifest, source, entry.builtIn)
    }

    /// Writes a look into the user folder and compiles it straight away.
    /// Returns the compiler's error, or nil if it compiled. A failed version is still saved,
    /// and the last good version (if any) keeps running.
    func write(id: String, manifestData: Data, source: String) async throws -> String? {
        guard Self.isValidID(id) else {
            throw MCPToolError("Invalid id “\(id)”: use lower-case letters, digits, - and _")
        }
        let manifest: LookManifest
        do {
            manifest = try JSONDecoder().decode(LookManifest.self, from: manifestData)
        } catch {
            throw MCPToolError("Invalid manifest: \(error)")
        }
        let directory = userDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try manifestData.write(to: directory.appendingPathComponent("look.json"), options: .atomic)
        try Data(source.utf8).write(to: directory.appendingPathComponent("look.metal"), options: .atomic)
        // Record the new files so the poller doesn't compile them a second time.
        fingerprints[id] = Self.fingerprint(directory)
        let entry = Entry(id: id, directory: directory, builtIn: false, manifest: manifest,
                          error: entries.first { $0.id == id }?.error)
        entries.removeAll { $0.id == id }
        entries.append(entry)
        entries.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let renderer = renderer
        let result: Result<CompiledLook, Error> = await withCheckedContinuation { continuation in
            compileQueue.async {
                continuation.resume(returning: Result { try renderer.compile(source: source, manifest: manifest) })
            }
        }
        finishCompile(id, result)
        if case .failure(let error) = result { return error.localizedDescription }
        return nil
    }

    /// Moves a user look to the Trash. Built-in looks can't be deleted.
    func delete(id: String) throws {
        guard let entry = entries.first(where: { $0.id == id }) else { throw MCPToolError("No look named “\(id)”") }
        guard !entry.builtIn else { throw MCPToolError("“\(id)” is built in and can't be deleted") }
        setEnabled(id, false)
        try FileManager.default.trashItem(at: entry.directory, resultingItemURL: nil)
        reload()
    }

    // MARK: Internals

    private func compile(_ id: String, source: String, manifest: LookManifest) {
        let renderer = renderer
        compileQueue.async { [weak self] in
            let result = Result { try renderer.compile(source: source, manifest: manifest) }
            Task { @MainActor in self?.finishCompile(id, result) }
        }
    }

    private func finishCompile(_ id: String, _ result: Result<CompiledLook, Error>) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        switch result {
        case .success(let look):
            // Keep the manifest that was compiled in sync with the entry (they're read together).
            compiled[id] = look
            entries[index].manifest = look.manifest
            entries[index].error = nil
            log.notice("look \(id, privacy: .public) compiled")
        case .failure(let error):
            // The last good version (if any) keeps running while the error is shown.
            entries[index].error = error.localizedDescription
            log.error("look \(id, privacy: .public) failed to compile: \(error.localizedDescription, privacy: .public)")
        }
        push()
    }

    private func fail(_ id: String, _ message: String) {
        setEnabled(id, false)
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].error = message }
        log.error("look \(id, privacy: .public): \(message, privacy: .public)")
    }

    /// Hands the enabled, compiled looks (in the order they were turned on) to the renderer.
    private func push() {
        let now = CACurrentMediaTime()
        renderer.active = enabled.compactMap { id in
            guard let look = compiled[id] else { return nil }
            let params = look.manifest.allParams.map { Float(values[id]?[$0.id] ?? $0.initial) }
            return ActiveLook(id: id, compiled: look, params: params, start: startTimes[id] ?? now, text: renderedText(id, look.manifest))
        }
    }

    /// Re-renders a look's text texture only when its text or font changes.
    private func renderedText(_ id: String, _ manifest: LookManifest) -> LookText? {
        guard let defaultText = manifest.text else { return nil }
        let string = texts[id] ?? defaultText
        let key = "\(manifest.textFont ?? "")|\(string)"
        if let cached = renderedTexts[id], cached.key == key { return cached.text }
        let text = renderer.makeText(string, fontName: manifest.textFont)
        renderedTexts[id] = (key, text)
        return text
    }

    private static func fingerprint(_ directory: URL) -> String {
        ["look.json", "look.metal"].map { name in
            let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)
            let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let size = attributes?[.size] as? Int ?? -1
            return "\(date):\(size)"
        }.joined(separator: "|")
    }

    /// Creates the user folder and keeps the API reference in it current.
    private func installUserDirectory() {
        let fm = FileManager.default
        try? fm.createDirectory(at: userDirectory, withIntermediateDirectories: true)
        guard let readme = builtInDirectory?.appendingPathComponent("README.md"),
              let data = try? Data(contentsOf: readme) else { return }
        let target = userDirectory.appendingPathComponent("README.md")
        if (try? Data(contentsOf: target)) != data { try? data.write(to: target) }
    }
}
