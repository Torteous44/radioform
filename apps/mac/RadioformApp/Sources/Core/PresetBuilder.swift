import Foundation

/// Pure builder used to turn live UI state into a host-ready EQ preset.
public enum PresetBuilder {
    public static func makePreset(
        name: String,
        gains: [Float],
        qFactors: [Float],
        filterTypes: [FilterType],
        frequencies: [Float],
        bandEnabled: [Bool],
        preampDb: Float,
        limiterEnabled: Bool,
        limiterThresholdDb: Float,
        bypass: Bool
    ) -> EQPreset {
        let count = EQPreset.bandCount
        let bands: [EQBand] = (0..<count).map { index in
            let frequency = index < frequencies.count ? frequencies[index] : EQPreset.standardFrequencies[index]
            let gain = index < gains.count ? gains[index] : 0
            let q = index < qFactors.count ? qFactors[index] : 1.0
            let filterType = index < filterTypes.count ? filterTypes[index] : .peak
            let enabled = index < bandEnabled.count ? bandEnabled[index] : false
            return EQBand(
                frequencyHz: frequency,
                gainDb: gain,
                qFactor: q,
                filterType: filterType,
                enabled: enabled
            )
        }

        return EQPreset(
            name: name,
            bands: bands,
            preampDb: preampDb,
            limiterEnabled: limiterEnabled,
            limiterThresholdDb: limiterThresholdDb,
            bypass: bypass
        )
    }
}
