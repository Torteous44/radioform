import Testing
import Foundation
import CRadioformDSP
@testable import RadioformHostCore

@Suite("ProxyUID")
struct ProxyUIDTests {
    @Test func proxyUIDMapping() {
        let physical = "BuiltIn:Speaker/1 2"
        let proxy = ProxyUID.proxyUID(forPhysicalUID: physical)
        #expect(proxy == "BuiltIn:Speaker/1 2-radioform")
        #expect(ProxyUID.isProxyUID(proxy))
        #expect(ProxyUID.physicalUID(fromProxyUID: proxy) == physical)

        #expect(!ProxyUID.isProxyUID("BuiltIn:Speaker"))
        #expect(ProxyUID.physicalUID(fromProxyUID: "BuiltIn:Speaker") == nil)
        #expect(!ProxyUID.isProxyUID(ProxyUID.suffix))
        #expect(ProxyUID.physicalUID(fromProxyUID: ProxyUID.suffix) == nil)

        // Only the single trailing suffix is stripped.
        let doubleSuffix = "foo-radioform-radioform"
        #expect(ProxyUID.physicalUID(fromProxyUID: doubleSuffix) == "foo-radioform")
    }
}

@Suite("PresetLoader")
struct PresetLoaderTests {
    let loader = PresetLoader()

    @Test func decodeClampsRangesAndNegativeFilterType() throws {
        let json = """
        {
          "name": "Clamp Test",
          "bands": [
            {"frequency_hz": 10, "gain_db": 20, "q_factor": 0.01, "filter_type": -5, "enabled": true},
            {"frequency_hz": 50000, "gain_db": -30, "q_factor": 100, "filter_type": 99, "enabled": false}
          ],
          "preamp_db": 30,
          "limiter_enabled": true,
          "limiter_threshold_db": -20
        }
        """
        let temp = try TestPaths()
        defer { temp.cleanup() }
        let path = temp.paths.presetFilePath
        try Data(json.utf8).write(to: URL(fileURLWithPath: path))

        let loaded = try loader.load(from: path)
        let preset = loaded.preset

        #expect(loaded.bypass == false)
        #expect(preset.num_bands == 2)
        #expect(preset.preamp_db == 12.0)
        #expect(preset.limiter_enabled == true)
        #expect(preset.limiter_threshold_db == -6.0)

        let band0 = presetBand(preset, index: 0)
        #expect(band0.frequency_hz == 20.0)
        #expect(band0.gain_db == 12.0)
        #expect(band0.q_factor == 0.1)
        #expect(band0.type.rawValue == 0) // negative filter_type safely mapped to peak
        #expect(band0.enabled == true)

        let band1 = presetBand(preset, index: 1)
        #expect(band1.frequency_hz == 20000.0)
        #expect(band1.gain_db == -12.0)
        #expect(band1.q_factor == 10.0)
        #expect(band1.type.rawValue == 6) // > 6 clamped to band pass
        #expect(band1.enabled == false)
    }

    @Test func honorsEnabledBypassAndEmptyBands() throws {
        let loader = PresetLoader()
        let bands = [
            BandJSON(frequencyHz: 100, gainDb: 0, qFactor: 1, filterType: 0, enabled: true),
            BandJSON(frequencyHz: 1000, gainDb: 6, qFactor: 1, filterType: 1, enabled: false)
        ]
        let json = PresetJSON(
            name: "Enabled",
            bands: bands,
            preampDb: 0,
            limiterEnabled: false,
            limiterThresholdDb: -1,
            bypass: true
        )
        let loaded = try loader.buildPreset(from: json)
        #expect(loaded.bypass == true)
        let b0 = presetBand(loaded.preset, index: 0)
        let b1 = presetBand(loaded.preset, index: 1)
        // enabled is honored as given, never derived from gain.
        #expect(b0.enabled == true)
        #expect(b0.gain_db == 0)
        #expect(b1.enabled == false)
        #expect(b1.gain_db == 6)

        let empty = PresetJSON(
            name: "Empty",
            bands: [],
            preampDb: 3,
            limiterEnabled: false,
            limiterThresholdDb: -2,
            bypass: nil
        )
        let flat = try loader.buildPreset(from: empty)
        #expect(flat.preset.num_bands == UInt32(RADIOFORM_MAX_BANDS))
        #expect(flat.preset.preamp_db == 3)
        // Bands stay flat/disabled.
        for i in 0..<Int(RADIOFORM_MAX_BANDS) {
            #expect(presetBand(flat.preset, index: i).enabled == false)
            #expect(presetBand(flat.preset, index: i).gain_db == 0)
        }
    }

    @Test func limitsBandsToTen() throws {
        let many = (0..<12).map { i in
            BandJSON(frequencyHz: Float(100 + i * 100), gainDb: 0, qFactor: 1, filterType: 0, enabled: true)
        }
        let json = PresetJSON(
            name: "Many",
            bands: many,
            preampDb: 0,
            limiterEnabled: false,
            limiterThresholdDb: -3,
            bypass: false
        )
        let loaded = try PresetLoader().buildPreset(from: json)
        #expect(loaded.preset.num_bands == 10)
    }

    @Test func truncatesNameAt63BytesOnCharacterBoundary() throws {
        let loader = PresetLoader()

        // 62 ASCII + 2-byte scalar would be 64 bytes; the scalar must be dropped.
        let droppedName = String(repeating: "a", count: 62) + "é" + "z"
        let dropped = try loader.buildPreset(from: PresetJSON(
            name: droppedName,
            bands: [],
            preampDb: 0,
            limiterEnabled: false,
            limiterThresholdDb: -3,
            bypass: false
        ))
        let droppedOut = presetName(dropped.preset)
        #expect(droppedOut == String(repeating: "a", count: 62))
        #expect(droppedOut.utf8.count == 62)

        // 61 ASCII + 2-byte scalar exactly fits in 63 bytes.
        let fitName = String(repeating: "b", count: 61) + "é" + "tail"
        let fitted = try loader.buildPreset(from: PresetJSON(
            name: fitName,
            bands: [],
            preampDb: 0,
            limiterEnabled: false,
            limiterThresholdDb: -3,
            bypass: false
        ))
        let fitOut = presetName(fitted.preset)
        #expect(fitOut == String(repeating: "b", count: 61) + "é")
        #expect(fitOut.utf8.count == 63)

        // Long ASCII names are cut to 63 bytes.
        let ascii = try loader.buildPreset(from: PresetJSON(
            name: String(repeating: "x", count: 100),
            bands: [],
            preampDb: 0,
            limiterEnabled: false,
            limiterThresholdDb: -3,
            bypass: false
        ))
        #expect(presetName(ascii.preset).utf8.count == 63)
    }

    @Test func rejectsNonFiniteValues() throws {
        let loader = PresetLoader()
        let infBand = BandJSON(
            frequencyHz: .infinity,
            gainDb: 0,
            qFactor: 1,
            filterType: 0,
            enabled: true
        )
        let bandJSON = PresetJSON(
            name: "Bad",
            bands: [infBand],
            preampDb: 0,
            limiterEnabled: false,
            limiterThresholdDb: -3,
            bypass: false
        )
        #expect(throws: PresetLoaderError.self) {
            _ = try loader.buildPreset(from: bandJSON)
        }

        let nanPreamp = PresetJSON(
            name: "Bad",
            bands: [],
            preampDb: .nan,
            limiterEnabled: false,
            limiterThresholdDb: -3,
            bypass: false
        )
        #expect(throws: PresetLoaderError.self) {
            _ = try loader.buildPreset(from: nanPreamp)
        }
    }
}

private final class MockPresetLoader: PresetLoading {
    var results: [Result<LoadedPreset, Error>]
    private(set) var callCount = 0

    init(results: [Result<LoadedPreset, Error>]) {
        self.results = results
    }

    func load(from path: String) throws -> LoadedPreset {
        let index = min(callCount, results.count - 1)
        callCount += 1
        return try results[index].get()
    }
}

private func makeLoadedPreset(name: String = "Mock") -> LoadedPreset {
    let loader = PresetLoader()
    let json = PresetJSON(
        name: name,
        bands: [],
        preampDb: 0,
        limiterEnabled: false,
        limiterThresholdDb: -1,
        bypass: false
    )
    return try! loader.buildPreset(from: json)
}

@Suite("PresetMonitor")
struct PresetMonitorTests {
    @Test func detectsChangesByMtimeSizeInodeAndRetriesAfterFailure() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }
        let path = temp.paths.presetFilePath

        let preset = makeLoadedPreset()
        let loader = MockPresetLoader(results: [
            .success(preset),
            .success(preset),
            .success(preset),
            .success(preset)
        ])
        let processor = DSPProcessor()
        let monitor = PresetMonitor(loader: loader, processor: processor, presetPath: path)

        try Data("{\"name\":\"A\"}".utf8).write(to: URL(fileURLWithPath: path))

        monitor.pollOnce()
        #expect(monitor.successfulLoadCount == 1)
        #expect(loader.callCount == 1)

        // Same identity -> no reload.
        monitor.pollOnce()
        #expect(monitor.successfulLoadCount == 1)
        #expect(loader.callCount == 1)

        // Size change -> reload.
        try Data("{\"name\":\"A\",\"longer\":true}".utf8).write(to: URL(fileURLWithPath: path))
        monitor.pollOnce()
        #expect(monitor.successfulLoadCount == 2)
        #expect(loader.callCount == 2)

        // mtime-only change (same size/inode/content) -> reload.
        let future = Date().addingTimeInterval(120)
        try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: path)
        monitor.pollOnce()
        #expect(monitor.successfulLoadCount == 3)
        #expect(loader.callCount == 3)

        // Inode change via atomic replacement (same content/size) -> reload.
        try Data("{\"name\":\"A\",\"longer\":true}".utf8).write(
            to: URL(fileURLWithPath: path),
            options: .atomic
        )
        monitor.pollOnce()
        #expect(monitor.successfulLoadCount == 4)
        #expect(loader.callCount == 4)
    }

    @Test func failedParseIsRetriedOnSameFileIdentity() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }
        let path = temp.paths.presetFilePath
        try Data("{}".utf8).write(to: URL(fileURLWithPath: path))

        let preset = makeLoadedPreset(name: "Recovered")
        let loader = MockPresetLoader(results: [
            .failure(PresetLoaderError.nonFinite(field: "test")),
            .success(preset)
        ])
        let processor = DSPProcessor()
        let monitor = PresetMonitor(loader: loader, processor: processor, presetPath: path)

        monitor.pollOnce()
        #expect(monitor.successfulLoadCount == 0)
        #expect(loader.callCount == 1)

        // File identity unchanged; failed load was not recorded, so retry occurs.
        monitor.pollOnce()
        #expect(monitor.successfulLoadCount == 1)
        #expect(loader.callCount == 2)
        #expect(monitor.lastAppliedName == "Recovered")

        monitor.pollOnce()
        #expect(loader.callCount == 2)
    }

    @Test func invalidJSONThenFixedFileAppliesWithBypass() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }
        let path = temp.paths.presetFilePath

        let processor = DSPProcessor()
        let monitor = PresetMonitor(loader: PresetLoader(), processor: processor, presetPath: path)

        try Data("{ not json".utf8).write(to: URL(fileURLWithPath: path))
        monitor.pollOnce()
        #expect(monitor.successfulLoadCount == 0)
        #expect(processor.isBypassed() == false)

        let json = """
        {
          "name": "Bypassed",
          "bands": [
            {"frequency_hz": 1000, "gain_db": 6, "q_factor": 1, "filter_type": 0, "enabled": true}
          ],
          "preamp_db": -2,
          "limiter_enabled": false,
          "limiter_threshold_db": -1,
          "bypass": true
        }
        """
        try Data(json.utf8).write(to: URL(fileURLWithPath: path))
        monitor.pollOnce()
        #expect(monitor.successfulLoadCount == 1)
        #expect(monitor.lastAppliedName == "Bypassed")
        #expect(processor.isBypassed() == true)

        // Band data was applied even while bypassed.
        var applied = radioform_preset_t()
        radioform_dsp_get_preset(processor.engine!, &applied)
        #expect(applied.num_bands == 1)
        let band0 = presetBand(applied, index: 0)
        #expect(band0.frequency_hz == 1000)
        #expect(band0.gain_db == 6)

        // Later un-bypass restores processing with the band data.
        let unbuffered = json.replacingOccurrences(of: "\"bypass\": true", with: "\"bypass\": false")
        try Data(unbuffered.utf8).write(to: URL(fileURLWithPath: path))
        monitor.pollOnce()
        #expect(monitor.successfulLoadCount == 2)
        #expect(processor.isBypassed() == false)
        radioform_dsp_get_preset(processor.engine!, &applied)
        #expect(applied.num_bands == 1)
    }
}
