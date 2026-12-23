import Foundation
import CRadioformDSP

final class DSPProcessor {
    let engine: OpaquePointer?

    init(sampleRate: UInt32 = RadioformConfig.sampleRate) {
        engine = radioform_dsp_create(sampleRate)
    }

    deinit {
        if let engine = engine {
            radioform_dsp_destroy(engine)
        }
    }

    func applyPreset(_ preset: radioform_preset_t) -> Bool {
        guard let engine = engine else { return false }

        var mutablePreset = preset
        return radioform_dsp_apply_preset(engine, &mutablePreset) == RADIOFORM_OK
    }

    func setBypass(_ bypass: Bool) {
        guard let engine = engine else { return }
        radioform_dsp_set_bypass(engine, bypass)
    }

    func isBypassed() -> Bool {
        guard let engine = engine else { return false }
        return radioform_dsp_get_bypass(engine)
    }

    func createFlatPreset() -> radioform_preset_t {
        var preset = radioform_preset_t()
        radioform_dsp_preset_init_flat(&preset)
        return preset
    }
}
