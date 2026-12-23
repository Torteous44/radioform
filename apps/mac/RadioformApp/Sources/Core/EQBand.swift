import Foundation

/// Filter types matching radioform_filter_type_t
public enum FilterType: Int, Codable, CaseIterable, Sendable {
    case peak = 0
    case lowShelf = 1
    case highShelf = 2
    case lowPass = 3
    case highPass = 4
    case notch = 5
    case bandPass = 6

    public var displayName: String {
        switch self {
        case .peak: return "Peak"
        case .lowShelf: return "Low Shelf"
        case .highShelf: return "High Shelf"
        case .lowPass: return "Low Pass"
        case .highPass: return "High Pass"
        case .notch: return "Notch"
        case .bandPass: return "Band Pass"
        }
    }

    public var shortDisplayName: String {
        switch self {
        case .peak: return "Peak"
        case .lowShelf: return "LoSh"
        case .highShelf: return "HiSh"
        case .lowPass: return "LoPa"
        case .highPass: return "HiPa"
        case .notch: return "Not"
        case .bandPass: return "Band"
        }
    }

    /// Filter types whose response does not depend on a gain value.
    /// Selecting one of these must enable the band even when gain is 0 dB.
    public var isGainIndependent: Bool {
        switch self {
        case .lowPass, .highPass, .notch, .bandPass:
            return true
        case .peak, .lowShelf, .highShelf:
            return false
        }
    }
}

/// Single EQ band matching radioform_band_t
public struct EQBand: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public var frequencyHz: Float       // 20-20000 Hz
    public var gainDb: Float           // -12.0 to +12.0 dB
    public var qFactor: Float          // 0.1 to 10.0
    public var filterType: FilterType
    public var enabled: Bool

    public static func == (lhs: EQBand, rhs: EQBand) -> Bool {
        return lhs.frequencyHz == rhs.frequencyHz &&
               lhs.gainDb == rhs.gainDb &&
               lhs.qFactor == rhs.qFactor &&
               lhs.filterType == rhs.filterType &&
               lhs.enabled == rhs.enabled
    }

    public enum CodingKeys: String, CodingKey {
        case frequencyHz = "frequency_hz"
        case gainDb = "gain_db"
        case qFactor = "q_factor"
        case filterType = "filter_type"
        case enabled
    }

    public init(
        id: UUID = UUID(),
        frequencyHz: Float,
        gainDb: Float,
        qFactor: Float,
        filterType: FilterType,
        enabled: Bool
    ) {
        self.id = id
        self.frequencyHz = frequencyHz
        self.gainDb = gainDb
        self.qFactor = qFactor
        self.filterType = filterType
        self.enabled = enabled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID()
        self.frequencyHz = try container.decodeIfPresent(Float.self, forKey: .frequencyHz) ?? 1000
        self.gainDb = try container.decodeIfPresent(Float.self, forKey: .gainDb) ?? 0
        self.qFactor = try container.decodeIfPresent(Float.self, forKey: .qFactor) ?? 1
        let rawFilterType = try container.decodeIfPresent(Int.self, forKey: .filterType) ?? FilterType.peak.rawValue
        self.filterType = FilterType(rawValue: rawFilterType) ?? .peak
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(frequencyHz, forKey: .frequencyHz)
        try container.encode(gainDb, forKey: .gainDb)
        try container.encode(qFactor, forKey: .qFactor)
        try container.encode(filterType.rawValue, forKey: .filterType)
        try container.encode(enabled, forKey: .enabled)
    }

    /// Return a copy clamped to the DSP contract ranges.
    public func sanitized() -> EQBand {
        let frequency = frequencyHz.isFinite ? min(max(frequencyHz, 20.0), 20000.0) : 1000.0
        let gain = gainDb.isFinite ? min(max(gainDb, -12.0), 12.0) : 0.0
        let q = qFactor.isFinite ? min(max(qFactor, 0.1), 10.0) : 1.0
        return EQBand(
            id: id,
            frequencyHz: frequency,
            gainDb: gain,
            qFactor: q,
            filterType: filterType,
            enabled: enabled
        )
    }
}
