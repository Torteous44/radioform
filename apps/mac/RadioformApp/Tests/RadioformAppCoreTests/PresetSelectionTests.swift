import Foundation
import Testing
@testable import RadioformAppCore

private func preset(_ name: String, gain: Float, bypass: Bool = false) -> EQPreset {
    let bands = EQPreset.standardFrequencies.map {
        EQBand(frequencyHz: $0, gainDb: gain, qFactor: 1, filterType: .peak, enabled: true)
    }
    return EQPreset(
        name: name,
        bands: bands,
        preampDb: 0,
        limiterEnabled: false,
        limiterThresholdDb: -1,
        bypass: bypass
    )
}

@Suite("Preset selection after relaunch")
struct PresetSelectionTests {
    private let rock = preset("Rock", gain: 3)
    private let jazz = preset("Jazz", gain: -2)

    @Test func savedPresetIsSelectedByNameAndKeepsItsID() {
        let restored = PresetSelection.restore(preset("Rock", gain: 3), from: [jazz, rock])
        #expect(restored.preset.id == rock.id)
        #expect(!restored.isUnsaved)
    }

    @Test func disabledStateSurvives() {
        let restored = PresetSelection.restore(preset("Rock", gain: 3, bypass: true), from: [rock])
        #expect(restored.preset.bypass)
        #expect(restored.preset.bands == rock.bands)
    }

    @Test func unsavedCurveIsKeptAndCanStillBeSaved() {
        let edited = preset(PresetSelection.unsavedName, gain: 7)
        let restored = PresetSelection.restore(edited, from: [rock, jazz])
        #expect(restored.isUnsaved)
        #expect(restored.preset.bands == edited.bands)
    }

    @Test func unsavedCurveNeverResolvesToAPresetFileThatUsesTheReservedName() {
        let edited = preset(PresetSelection.unsavedName, gain: 7)
        let restored = PresetSelection.restore(edited, from: [preset(PresetSelection.unsavedName, gain: 1)])
        #expect(restored.isUnsaved)
        #expect(restored.preset.bands == edited.bands)
        #expect(!PresetValidation.isValidPresetName(PresetSelection.unsavedName))
    }

    @Test func curveOfADeletedPresetIsTreatedAsUnsaved() {
        let restored = PresetSelection.restore(preset("Deleted", gain: 4), from: [rock])
        #expect(restored.isUnsaved)
        #expect(restored.preset.bands.allSatisfy { $0.gainDb == 4 })
    }
}
