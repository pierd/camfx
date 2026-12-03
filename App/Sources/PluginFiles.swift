import Foundation

/// File handling shared by looks and moments: each is a folder with a manifest and a source file,
/// built into the app or in the user's Application Support folder (which wins on a name clash).
enum PluginFiles {
    /// Letters already used by fixed ⌃⌥ shortcuts (hide callout).
    static let reservedHotkeys: Set<Character> = ["H"]

    static func userDirectory(_ name: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CamFX/\(name)")
    }

    static func builtInDirectory(_ name: String) -> URL? {
        Bundle.main.resourceURL?.appendingPathComponent(name)
    }

    /// Folder names for user plugins: lower-case letters, digits, - and _.
    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.first != "-"
            && id.allSatisfy { ($0.isASCII && ($0.isLowercase || $0.isNumber)) || $0 == "-" || $0 == "_" }
    }

    /// The plugin folders (those containing `manifest`), by id. User folders override built-in ones.
    static func scan(builtIn: URL?, user: URL, manifest: String) -> [String: (url: URL, builtIn: Bool)] {
        var found: [String: (url: URL, builtIn: Bool)] = [:]
        for (directory, isBuiltIn) in [(builtIn, true), (user, false)] {
            guard let directory,
                  let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            else { continue }
            for item in items where FileManager.default.fileExists(atPath: item.appendingPathComponent(manifest).path) {
                found[item.lastPathComponent] = (item, isBuiltIn)
            }
        }
        return found
    }

    /// Changes whenever one of the files is edited.
    static func fingerprint(_ directory: URL, files: [String]) -> String {
        files.map { name in
            let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)
            let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let size = attributes?[.size] as? Int ?? -1
            return "\(date):\(size)"
        }.joined(separator: "|")
    }

    /// Creates the user folder and keeps the bundled API reference (README.md) in it current.
    static func installUserDirectory(_ user: URL, readmeFrom builtIn: URL?) {
        try? FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        guard let readme = builtIn?.appendingPathComponent("README.md"), let data = try? Data(contentsOf: readme) else { return }
        let target = user.appendingPathComponent("README.md")
        if (try? Data(contentsOf: target)) != data { try? data.write(to: target) }
    }

    /// A manifest's hotkey letter, unless it's missing, invalid or reserved.
    static func hotkeyLetter(_ hotkey: String?) -> Character? {
        guard let key = hotkey?.uppercased(), key.count == 1, let letter = key.first,
              HotKeys.letterKeyCodes[letter] != nil, !reservedHotkeys.contains(letter)
        else { return nil }
        return letter
    }

    /// Writes a plugin's two files into its user folder.
    static func write(_ directory: URL, files: [(name: String, data: Data)]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in files {
            try file.data.write(to: directory.appendingPathComponent(file.name), options: .atomic)
        }
    }
}
