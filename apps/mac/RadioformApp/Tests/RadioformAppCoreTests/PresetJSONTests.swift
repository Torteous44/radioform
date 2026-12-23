import Testing
import Foundation
@testable import RadioformAppCore

private func makeBands(enabledAt: Set<Int> = [], filterAt: [Int: FilterType] = [:]) -> [EQBand] {
    return (0..<10).map { index in
        EQBand(
            frequencyHz: EQPreset.standardFrequencies[index],
            gainDb: Float(index) - 5,
            qFactor: 1.414,
            filterType: filterAt[index] ?? .peak,
            enabled: enabledAt.contains(index)
        )
    }
}

@Suite("Preset JSON contract")
struct PresetJSONTests {
    @Test func encodedJSONMatchesHostContractKeysAndValues() throws {
        let preset = EQPreset(
            name: "Rock",
            bands: makeBands(enabledAt: [0, 1, 5, 9], filterAt: [1: .lowShelf, 5: .notch, 9: .highPass]),
            preampDb: -3.5,
            limiterEnabled: true,
            limiterThresholdDb: -1.0,
            bypass: true
        )

        let data = try PresetJSONCodec.encodeForHost(preset)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(Set(object.keys) == ["name", "bands", "preamp_db", "limiter_enabled", "limiter_threshold_db", "bypass"])
        #expect(object["name"] as? String == "Rock")
        #expect(object["bypass"] as? Bool == true)
        #expect(object["preamp_db"] as? Double == -3.5)
        #expect(object["limiter_enabled"] as? Bool == true)
        #expect(object["limiter_threshold_db"] as? Double == -1.0)

        let bands = try #require(object["bands"] as? [[String: Any]])
        #expect(bands.count == 10)
        for band in bands {
            #expect(Set(band.keys) == ["frequency_hz", "gain_db", "q_factor", "filter_type", "enabled"])
        }
        // Enabled state is preserved even for 0-gain / gain-independent filters.
        #expect(bands[5]["filter_type"] as? Int == FilterType.notch.rawValue)
        #expect(bands[5]["enabled"] as? Bool == true)
        #expect(bands[9]["filter_type"] as? Int == FilterType.highPass.rawValue)
        #expect(bands[9]["enabled"] as? Bool == true)
        #expect(bands[2]["enabled"] as? Bool == false)
    }

    @Test func encodingClampsRangesAndLimitsNameTo63UTF8BytesOnCharacterBoundary() throws {
        let longName = String(repeating: "é", count: 40) // 80 UTF-8 bytes
        let badBands = [
            EQBand(frequencyHz: 5, gainDb: 50, qFactor: 0.01, filterType: .peak, enabled: true),
            EQBand(frequencyHz: 99999, gainDb: -50, qFactor: 99, filterType: .lowPass, enabled: true)
        ]
        let preset = EQPreset(
            name: longName,
            bands: badBands,
            preampDb: 30,
            limiterEnabled: true,
            limiterThresholdDb: -40,
            bypass: false
        )

        let data = try PresetJSONCodec.encodeForHost(preset)
        let decoded = try PresetJSONCodec.decodePreset(data)
        #expect(decoded.name.utf8.count <= 63)
        #expect(decoded.name == String(repeating: "é", count: 31))
        #expect(decoded.name.utf8.count == 62)
        // Padded to the host contract's 10 bands.
        #expect(decoded.bands.count == 10)
        #expect(decoded.bands[0].frequencyHz == 20)
        #expect(decoded.bands[0].gainDb == 12)
        #expect(abs(decoded.bands[0].qFactor - 0.1) < 0.0001)
        #expect(decoded.bands[1].frequencyHz == 20000)
        #expect(decoded.bands[1].gainDb == -12)
        #expect(decoded.bands[1].qFactor == 10)
        #expect(decoded.preampDb == 12)
        #expect(decoded.limiterThresholdDb == -6)
        #expect(decoded.bypass == false)
    }

    @Test func emojiNameTruncatesOnGraphemeBoundary() throws {
        let name = String(repeating: "😀", count: 20) // 80 UTF-8 bytes
        let preset = EQPreset(
            name: name,
            bands: makeBands(),
            preampDb: 0,
            limiterEnabled: false,
            limiterThresholdDb: -1,
            bypass: false
        )
        let decoded = try PresetJSONCodec.decodePreset(try PresetJSONCodec.encodeForHost(preset))
        #expect(decoded.name == String(repeating: "😀", count: 15))
        #expect(decoded.name.utf8.count == 60)
    }

    @Test func decodeAcceptsLegacyPresetWithoutBypassAndInvalidFilterType() throws {
        let json = """
        {
          "name": "Legacy",
          "bands": [
            {"frequency_hz": 100, "gain_db": 0, "q_factor": 1, "filter_type": 99, "enabled": true}
          ],
          "preamp_db": 0,
          "limiter_enabled": false,
          "limiter_threshold_db": -1
        }
        """
        let preset = try PresetJSONCodec.decodePreset(Data(json.utf8))
        #expect(preset.bypass == false)
        #expect(preset.bands.count == 1)
        #expect(preset.bands[0].filterType == .peak)
        #expect(preset.bands[0].enabled == true)
    }

    @Test func sanitizedPresetIsValidAndKeepsEnabledState() {
        let preset = EQPreset(
            name: "  Test  ",
            bands: makeBands(enabledAt: [2, 3], filterAt: [3: .lowPass]),
            preampDb: 0,
            limiterEnabled: false,
            limiterThresholdDb: -1,
            bypass: true
        ).sanitized()
        #expect(preset.name == "Test")
        #expect(preset.isValid())
        #expect(preset.bypass == true)
        #expect(preset.bands[2].enabled == true)
        #expect(preset.bands[3].enabled == true)
        #expect(preset.bands[3].filterType == .lowPass)
        #expect(preset.bands[0].enabled == false)
    }
}

@Suite("Preset builder")
struct PresetBuilderTests {
    @Test func bypassToggleKeepsBandAndGlobalData() throws {
        let gains: [Float] = [1, -2, 3, -4, 5, -6, 7, -8, 9, -10]
        let qs: [Float] = Array(repeating: 1.2, count: 10)
        let filters: [FilterType] = [.peak, .notch, .lowShelf, .highPass, .peak, .peak, .bandPass, .peak, .peak, .peak]
        let freqs = EQPreset.standardFrequencies
        let enabled: [Bool] = [true, false, true, false, false, false, false, true, false, true]

        let enabledPreset = PresetBuilder.makePreset(
            name: "Custom",
            gains: gains,
            qFactors: qs,
            filterTypes: filters,
            frequencies: freqs,
            bandEnabled: enabled,
            preampDb: -1.5,
            limiterEnabled: true,
            limiterThresholdDb: -0.5,
            bypass: false
        )
        let bypassedPreset = PresetBuilder.makePreset(
            name: "Custom",
            gains: gains,
            qFactors: qs,
            filterTypes: filters,
            frequencies: freqs,
            bandEnabled: enabled,
            preampDb: -1.5,
            limiterEnabled: true,
            limiterThresholdDb: -0.5,
            bypass: true
        )

        #expect(enabledPreset.bands == bypassedPreset.bands)
        #expect(enabledPreset.bands.map { $0.gainDb } == gains)
        #expect(enabledPreset.preampDb == bypassedPreset.preampDb)
        #expect(enabledPreset.limiterEnabled == bypassedPreset.limiterEnabled)
        #expect(enabledPreset.limiterThresholdDb == bypassedPreset.limiterThresholdDb)
        #expect(enabledPreset.bypass == false)
        #expect(bypassedPreset.bypass == true)

        // The explicit flag always wins, so a band a preset disables stays disabled
        // when another slider moves, whatever its filter type.
        #expect(enabledPreset.bands.map { $0.enabled } == enabled)

        // Encoding a bypassed preset retains the real band data.
        let decoded = try PresetJSONCodec.decodePreset(try PresetJSONCodec.encodeForHost(bypassedPreset))
        #expect(decoded.bypass == true)
        #expect(decoded.bands.map { $0.gainDb } == gains)
        #expect(decoded.preampDb == -1.5)
    }
}
