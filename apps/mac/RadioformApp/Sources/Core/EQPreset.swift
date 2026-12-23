import Foundation

/// Shared validation/sanitization helpers for preset names and files.
public enum PresetValidation {
    /// Host contract: preset name is at most 63 UTF-8 bytes.
    public static let maxNameUTF8Bytes = 63
    /// Keep sanitized filenames comfortably below the 255-byte filesystem limit.
    public static let maxFilenameBaseUTF8Bytes = 60

    /// Truncate a string without splitting a grapheme cluster so its UTF-8 encoding fits in maxBytes.
    public static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if value.utf8.count <= maxBytes { return value }
        var result = ""
        var used = 0
        for character in value {
            let piece = String(character)
            let bytes = piece.utf8.count
            if used + bytes > maxBytes { break }
            result.append(character)
            used += bytes
        }
        return result
    }

    /// True when the name contains no ASCII control characters (including newlines).
    public static func hasNoControlCharacters(_ value: String) -> Bool {
        return !value.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F
        }
    }

    /// Produce a valid, host-encodable preset name (trimmed, non-empty, <= 63 UTF-8 bytes).
    public static func sanitizeName(_ rawName: String) -> String {
        var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Untitled" }
        name = truncateUTF8(name, maxBytes: maxNameUTF8Bytes)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Untitled" : name
    }

    /// Validate a user-entered preset name.
    public static func isValidPresetName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard trimmed.utf8.count <= maxNameUTF8Bytes else { return false }
        guard hasNoControlCharacters(trimmed) else { return false }
        guard trimmed != PresetSelection.unsavedName else { return false }
        return true
    }

    /// Generate a unique name, keeping the result <= 63 UTF-8 bytes.
    public static func uniqueName(
        baseName: String,
        isTaken: (String) -> Bool
    ) -> String {
        let base = sanitizeName(baseName)
        if !isTaken(base) { return base }

        var counter = 2
        while true {
            let suffix = " \(counter)"
            let suffixBytes = suffix.utf8.count
            let allowedBaseBytes = max(1, maxNameUTF8Bytes - suffixBytes)
            let candidate = truncateUTF8(base, maxBytes: allowedBaseBytes) + suffix
            if !isTaken(candidate) {
                return candidate
            }
            counter += 1
        }
    }
}

/// Complete EQ preset matching radioform_preset_t / host preset.json contract.
public struct EQPreset: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String                    // Max 63 UTF-8 bytes
    public var bands: [EQBand]                 // Up to 10 bands
    public var preampDb: Float                 // -12.0 to +12.0
    public var limiterEnabled: Bool
    public var limiterThresholdDb: Float       // -6.0 to 0.0
    public var bypass: Bool                    // true when EQ is disabled without discarding data

    public static let standardFrequencies: [Float] = [
        32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000
    ]
    public static let bandCount = 10

    public static func == (lhs: EQPreset, rhs: EQPreset) -> Bool {
        return lhs.name == rhs.name &&
               lhs.bands == rhs.bands &&
               lhs.preampDb == rhs.preampDb &&
               lhs.limiterEnabled == rhs.limiterEnabled &&
               lhs.limiterThresholdDb == rhs.limiterThresholdDb &&
               lhs.bypass == rhs.bypass
    }

    public enum CodingKeys: String, CodingKey {
        case name
        case bands
        case preampDb = "preamp_db"
        case limiterEnabled = "limiter_enabled"
        case limiterThresholdDb = "limiter_threshold_db"
        case bypass
    }

    public init(
        id: UUID = UUID(),
        name: String,
        bands: [EQBand],
        preampDb: Float,
        limiterEnabled: Bool,
        limiterThresholdDb: Float,
        bypass: Bool = false
    ) {
        self.id = id
        self.name = name
        self.bands = bands
        self.preampDb = preampDb
        self.limiterEnabled = limiterEnabled
        self.limiterThresholdDb = limiterThresholdDb
        self.bypass = bypass
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID()
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Untitled"
        self.bands = try container.decodeIfPresent([EQBand].self, forKey: .bands) ?? []
        self.preampDb = try container.decodeIfPresent(Float.self, forKey: .preampDb) ?? 0
        self.limiterEnabled = try container.decodeIfPresent(Bool.self, forKey: .limiterEnabled) ?? false
        self.limiterThresholdDb = try container.decodeIfPresent(Float.self, forKey: .limiterThresholdDb) ?? -1
        self.bypass = try container.decodeIfPresent(Bool.self, forKey: .bypass) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(bands, forKey: .bands)
        try container.encode(preampDb, forKey: .preampDb)
        try container.encode(limiterEnabled, forKey: .limiterEnabled)
        try container.encode(limiterThresholdDb, forKey: .limiterThresholdDb)
        try container.encode(bypass, forKey: .bypass)
    }

    /// Validate preset parameters against the DSP/host contract.
    public func isValid() -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty && name.utf8.count <= PresetValidation.maxNameUTF8Bytes else { return false }
        guard PresetValidation.hasNoControlCharacters(name) else { return false }
        guard bands.count >= 1 && bands.count <= Self.bandCount else { return false }
        guard preampDb.isFinite, (-12.0...12.0).contains(preampDb) else { return false }
        guard limiterThresholdDb.isFinite, (-6.0...0.0).contains(limiterThresholdDb) else { return false }

        for band in bands {
            guard band.frequencyHz.isFinite, (20.0...20000.0).contains(band.frequencyHz) else { return false }
            guard band.gainDb.isFinite, (-12.0...12.0).contains(band.gainDb) else { return false }
            guard band.qFactor.isFinite, (0.1...10.0).contains(band.qFactor) else { return false }
        }

        return true
    }

    /// Return a copy with all values clamped into the host contract ranges.
    public func sanitized() -> EQPreset {
        var copy = self
        copy.name = PresetValidation.sanitizeName(name)
        var cleanedBands = bands.map { $0.sanitized() }
        if cleanedBands.isEmpty {
            cleanedBands = Self.standardFrequencies.map { frequency in
                EQBand(frequencyHz: frequency, gainDb: 0, qFactor: 1.0, filterType: .peak, enabled: false)
            }
        }
        if cleanedBands.count > Self.bandCount {
            cleanedBands = Array(cleanedBands.prefix(Self.bandCount))
        }
        copy.bands = cleanedBands
        copy.preampDb = preampDb.isFinite ? min(max(preampDb, -12.0), 12.0) : 0.0
        copy.limiterThresholdDb = limiterThresholdDb.isFinite
            ? min(max(limiterThresholdDb, -6.0), 0.0)
            : -1.0
        return copy
    }

    /// Return a copy guaranteed to contain exactly 10 bands for the host preset.json.
    public func sanitizedForHost() -> EQPreset {
        var copy = sanitized()
        if copy.bands.count < Self.bandCount {
            for index in copy.bands.count..<Self.bandCount {
                let frequency = index < Self.standardFrequencies.count ? Self.standardFrequencies[index] : 1000
                copy.bands.append(
                    EQBand(
                        frequencyHz: frequency,
                        gainDb: 0,
                        qFactor: 1.0,
                        filterType: .peak,
                        enabled: false
                    )
                )
            }
        }
        return copy
    }
}
