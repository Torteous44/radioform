import Foundation

/// Errors surfaced by preset loading/saving.
public enum PresetError: Error, LocalizedError {
    case invalidPreset

    public var errorDescription: String? {
        switch self {
        case .invalidPreset:
            return "The preset is invalid or its name is not allowed."
        }
    }
}

public struct StoredUserPreset {
    public let preset: EQPreset
    public let url: URL

    public init(preset: EQPreset, url: URL) {
        self.preset = preset
        self.url = url
    }
}

/// On-disk store for user presets. Filenames are sanitized and collision-checked;
/// callers remember the returned URL so deletes don't have to recompute a filename.
public final class PresetStore {
    public let directoryURL: URL

    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    public static func sanitizeFilenameBase(_ name: String) -> String {
        var safe = ""
        for character in name {
            let scalars = character.unicodeScalars
            let isControl = scalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            if character == "/" || character == ":" || character == "\\" || isControl {
                safe.append("-")
            } else {
                safe.append(character)
            }
        }
        safe = safe.trimmingCharacters(in: .whitespacesAndNewlines)
        safe = PresetValidation.truncateUTF8(safe, maxBytes: PresetValidation.maxFilenameBaseUTF8Bytes)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if safe.hasPrefix(".") {
            safe = "_" + safe.dropFirst()
        }
        if safe.isEmpty || safe == "." || safe == ".." {
            safe = "preset"
        }
        return safe
    }

    public static func filename(forName name: String) -> String {
        return sanitizeFilenameBase(name) + ".json"
    }

    /// Returns a filename (including `.json`) that does not collide with an existing file,
    /// with the exception of `excludingURL` when updating an existing preset.
    public func uniqueFilename(forName name: String, excludingURL: URL? = nil) -> String {
        let base = Self.sanitizeFilenameBase(name)
        var candidateBase = base
        var counter = 2
        let excludedPath = excludingURL?.standardizedFileURL.path

        while true {
            let filename = candidateBase + ".json"
            let candidatePath = directoryURL.appendingPathComponent(filename).standardizedFileURL.path
            if candidatePath == excludedPath || !FileManager.default.fileExists(atPath: candidatePath) {
                return filename
            }
            let suffix = " \(counter)"
            let allowedBaseBytes = max(1, PresetValidation.maxFilenameBaseUTF8Bytes - suffix.utf8.count)
            candidateBase = PresetValidation.truncateUTF8(base, maxBytes: allowedBaseBytes) + suffix
            counter += 1
        }
    }

    public func loadUserPresets() -> [StoredUserPreset] {
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
        } catch {
            print("[PresetStore] Failed to create user presets directory: \(error)")
            return []
        }

        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ) else {
            return []
        }

        var loaded: [StoredUserPreset] = []
        for url in files where url.pathExtension.lowercased() == "json" {
            do {
                let data = try Data(contentsOf: url)
                let preset = try PresetJSONCodec.decodePreset(data)
                loaded.append(StoredUserPreset(preset: preset, url: url))
            } catch {
                print("[PresetStore] Skipping unreadable preset \(url.lastPathComponent): \(error)")
            }
        }
        return loaded.sorted { $0.preset.name.localizedCaseInsensitiveCompare($1.preset.name) == .orderedAscending }
    }

    /// Save a user preset. When `sourceURL` is provided, overwrite that file (preserving its
    /// filename); otherwise allocate a collision-free filename from the preset name.
    @discardableResult
    public func save(_ preset: EQPreset, sourceURL: URL? = nil) throws -> URL {
        guard preset.isValid() else {
            throw PresetError.invalidPreset
        }
        let safe = preset.sanitized()

        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )

        let targetURL: URL
        if let sourceURL = sourceURL {
            targetURL = sourceURL
        } else {
            let filename = uniqueFilename(forName: safe.name)
            targetURL = directoryURL.appendingPathComponent(filename)
        }

        let data = try PresetJSONCodec.encodePresetFile(safe)
        try data.write(to: targetURL, options: .atomic)
        return targetURL
    }

    /// Delete a preset by its remembered source URL.
    public func delete(at url: URL) throws {
        let directoryPath = directoryURL.standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        guard targetPath.hasPrefix(directoryPath + "/") else {
            throw PresetError.invalidPreset
        }
        try FileManager.default.removeItem(at: url)
    }
}
