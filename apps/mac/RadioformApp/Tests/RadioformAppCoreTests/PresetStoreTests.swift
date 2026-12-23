import Testing
import Foundation
@testable import RadioformAppCore

private func storePreset(name: String) -> EQPreset {
    let bands = (0..<10).map { index in
        EQBand(
            frequencyHz: EQPreset.standardFrequencies[index],
            gainDb: Float(index),
            qFactor: 1.0,
            filterType: .peak,
            enabled: true
        )
    }
    return EQPreset(
        name: name,
        bands: bands,
        preampDb: 0,
        limiterEnabled: false,
        limiterThresholdDb: -1,
        bypass: false
    )
}

@Suite("Preset store")
struct PresetStoreTests {
    @Test func filenamesCollisionCheckedAndDeleteUsesRememberedURL() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("radioform-store-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        let store = PresetStore(directoryURL: dir)

        let url1 = try store.save(storePreset(name: "A/B"))
        let url2 = try store.save(storePreset(name: "A-B"))

        #expect(url1.lastPathComponent == "A-B.json")
        #expect(url2.lastPathComponent == "A-B 2.json")
        #expect(url1 != url2)
        #expect(fm.fileExists(atPath: url1.path))
        #expect(fm.fileExists(atPath: url2.path))

        var loaded = store.loadUserPresets()
        #expect(loaded.count == 2)
        let names = Set(loaded.map { $0.preset.name })
        #expect(names == ["A/B", "A-B"])

        // Delete by the remembered URL, even though the filename doesn't match the current name sanitization.
        let recordForSlash = try #require(loaded.first(where: {
            $0.url.standardizedFileURL.path == url1.standardizedFileURL.path
        }))
        try store.delete(at: recordForSlash.url)
        #expect(!fm.fileExists(atPath: url1.path))
        #expect(fm.fileExists(atPath: url2.path))

        loaded = store.loadUserPresets()
        #expect(loaded.count == 1)
        #expect(loaded[0].url.standardizedFileURL.path == url2.standardizedFileURL.path)
        #expect(loaded[0].preset.name == "A-B")

        try store.delete(at: url2)
        #expect(store.loadUserPresets().isEmpty)
    }

    @Test func filenameLengthStaysBelowFilesystemLimitAndRespectsCharBoundary() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("radioform-store-name-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        let store = PresetStore(directoryURL: dir)

        let longName = String(repeating: "😀", count: 15) // 60 UTF-8 bytes, valid <= 63
        #expect(PresetValidation.isValidPresetName(longName))
        let url = try store.save(storePreset(name: longName))
        #expect(url.lastPathComponent.utf8.count < 100)
        #expect(url.lastPathComponent.hasSuffix(".json"))
        #expect(url.lastPathComponent == String(repeating: "😀", count: 15) + ".json")
    }

    @Test func updateExistingURLPreservesFilenameAndRejectsInvalidPreset() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("radioform-store-update-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        let store = PresetStore(directoryURL: dir)

        let original = storePreset(name: "Original")
        let url = try store.save(original)
        var renamed = original
        renamed.name = "Renamed"
        let updatedURL = try store.save(renamed, sourceURL: url)
        #expect(updatedURL == url)
        let loaded = store.loadUserPresets()
        #expect(loaded.count == 1)
        #expect(loaded[0].preset.name == "Renamed")

        var tooLong = original
        tooLong.name = String(repeating: "a", count: 64)
        #expect(throws: PresetError.invalidPreset) {
            _ = try store.save(tooLong)
        }
    }

    @Test func nameValidationLimitsTo63UTF8BytesAndUniqueNamePreservesLimit() {
        #expect(PresetValidation.isValidPresetName("a valid name"))
        #expect(!PresetValidation.isValidPresetName(""))
        #expect(!PresetValidation.isValidPresetName("   "))
        #expect(!PresetValidation.isValidPresetName("Custom"))
        #expect(!PresetValidation.isValidPresetName("line\nbreak"))
        #expect(!PresetValidation.isValidPresetName(String(repeating: "a", count: 64)))
        #expect(PresetValidation.isValidPresetName(String(repeating: "a", count: 63)))
        #expect(!PresetValidation.isValidPresetName(String(repeating: "é", count: 32))) // 64 bytes
        #expect(PresetValidation.isValidPresetName(String(repeating: "é", count: 31))) // 62 bytes

        let base = String(repeating: "é", count: 31) // 62 bytes
        let unique = PresetValidation.uniqueName(baseName: base) { $0 == base }
        #expect(unique != base)
        #expect(unique.utf8.count <= 63)
        #expect(unique == String(repeating: "é", count: 30) + " 2")
        #expect(PresetValidation.sanitizeName("  ").isEmpty == false)
        #expect(PresetValidation.sanitizeName("Hi").utf8.count <= 63)
    }
}
