import Foundation
import CRadioformDSP

struct PresetJSON: Codable {
    let name: String
    let bands: [BandJSON]
    let preampDb: Float
    let limiterEnabled: Bool
    let limiterThresholdDb: Float
    let bypass: Bool?

    enum CodingKeys: String, CodingKey {
        case name, bands, bypass
        case preampDb = "preamp_db"
        case limiterEnabled = "limiter_enabled"
        case limiterThresholdDb = "limiter_threshold_db"
    }
}

struct BandJSON: Codable {
    let frequencyHz: Float
    let gainDb: Float
    let qFactor: Float
    let filterType: Int
    let enabled: Bool

    enum CodingKeys: String, CodingKey {
        case frequencyHz = "frequency_hz"
        case gainDb = "gain_db"
        case qFactor = "q_factor"
        case filterType = "filter_type"
        case enabled
    }
}

struct LoadedPreset {
    var preset: radioform_preset_t
    var bypass: Bool
}

enum PresetLoaderError: Error, CustomStringConvertible {
    case nonFinite(field: String)

    var description: String {
        switch self {
        case .nonFinite(let field):
            return "non-finite value for \(field)"
        }
    }
}

protocol PresetLoading {
    func load(from path: String) throws -> LoadedPreset
}

final class PresetLoader: PresetLoading {
    private static let maxNameBytes = 63

    func load(from path: String) throws -> LoadedPreset {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let presetJSON = try JSONDecoder().decode(PresetJSON.self, from: data)
        return try buildPreset(from: presetJSON)
    }

    func buildPreset(from presetJSON: PresetJSON) throws -> LoadedPreset {
        var preset = radioform_preset_t()
        radioform_dsp_preset_init_flat(&preset)

        copyName(presetJSON.name, to: &preset)

        let bandCount = min(presetJSON.bands.count, Int(RADIOFORM_MAX_BANDS))

        if bandCount > 0 {
            preset.num_bands = UInt32(bandCount)
            try copyBands(Array(presetJSON.bands.prefix(bandCount)), to: &preset)
        } else {
            // Empty bands = flat response: keep the flat preset's full set of
            // disabled bands (num_bands=10) so it passes DSP validation.
            preset.num_bands = UInt32(RADIOFORM_MAX_BANDS)
        }

        preset.preamp_db = try clamp(presetJSON.preampDb, min: -12.0, max: 12.0, field: "preamp_db")
        preset.limiter_enabled = presetJSON.limiterEnabled
        preset.limiter_threshold_db = try clamp(
            presetJSON.limiterThresholdDb,
            min: -6.0,
            max: 0.0,
            field: "limiter_threshold_db"
        )

        return LoadedPreset(preset: preset, bypass: presetJSON.bypass ?? false)
    }

    private func clamp(_ value: Float, min lower: Float, max upper: Float, field: String) throws -> Float {
        guard value.isFinite else {
            throw PresetLoaderError.nonFinite(field: field)
        }
        return Swift.max(lower, Swift.min(upper, value))
    }

    /// Copy at most 63 UTF-8 bytes into the fixed 64-byte name buffer,
    /// truncating on a Character (grapheme cluster) boundary so multi-byte and
    /// combining sequences are never split.
    private func copyName(_ name: String, to preset: inout radioform_preset_t) {
        var byteCount = 0
        for character in name {
            var characterBytes = 0
            for scalar in character.unicodeScalars {
                characterBytes += Self.utf8Length(scalar)
            }
            if byteCount + characterBytes > Self.maxNameBytes {
                break
            }
            byteCount += characterBytes
        }

        let truncated = String(decoding: name.utf8.prefix(byteCount), as: UTF8.self)
        let bytes = Array(truncated.utf8)

        withUnsafeMutableBytes(of: &preset.name) { raw in
            let buffer = raw.bindMemory(to: UInt8.self)
            for i in 0..<buffer.count {
                buffer[i] = 0
            }
            for (i, byte) in bytes.enumerated() {
                buffer[i] = byte
            }
        }
    }

    private static func utf8Length(_ scalar: Unicode.Scalar) -> Int {
        let value = scalar.value
        if value < 0x80 { return 1 }
        if value < 0x800 { return 2 }
        if value < 0x10000 { return 3 }
        return 4
    }

    private func copyBands(_ bands: [BandJSON], to preset: inout radioform_preset_t) throws {
        try withUnsafeMutablePointer(to: &preset.bands) { bandsPtr in
            let base = UnsafeMutableRawPointer(bandsPtr)
                .assumingMemoryBound(to: radioform_band_t.self)

            for (i, band) in bands.enumerated() {
                let bandPtr = base.advanced(by: i)
                bandPtr.pointee.frequency_hz = try clamp(
                    band.frequencyHz,
                    min: 20.0,
                    max: 20000.0,
                    field: "bands[\(i)].frequency_hz"
                )
                bandPtr.pointee.gain_db = try clamp(
                    band.gainDb,
                    min: -12.0,
                    max: 12.0,
                    field: "bands[\(i)].gain_db"
                )
                bandPtr.pointee.q_factor = try clamp(
                    band.qFactor,
                    min: 0.1,
                    max: 10.0,
                    field: "bands[\(i)].q_factor"
                )
                let clampedType = Swift.max(0, Swift.min(6, band.filterType))
                bandPtr.pointee.type = radioform_filter_type_t(UInt32(clampedType))
                bandPtr.pointee.enabled = band.enabled
            }
        }
    }
}
