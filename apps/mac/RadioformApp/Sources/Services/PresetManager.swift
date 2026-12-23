import Foundation
import Combine
import RadioformAppCore

/// Result of mapping a preset's bands to the standard 10-band UI frequencies
struct MappedBandResult {
    var gains: [Float]
    var qFactors: [Float]
    var filterTypes: [FilterType]
    var frequencies: [Float]
    var enabled: [Bool]
    var warnings: [String]
}

/// Observable container for live band values. Keeping these separate from PresetManager's
/// structural state limits redraw scope while a slider is being dragged.
final class BandValues: ObservableObject {
    @Published var gains: [Float] = Array(repeating: 0, count: 10)
    @Published var qFactors: [Float] = Array(repeating: 1.0, count: 10)
    @Published var filterTypes: [FilterType] = Array(repeating: .peak, count: 10)
    @Published var frequencies: [Float] = EQPreset.standardFrequencies
    @Published var preampDb: Float = 0.0
    @Published var limiterEnabled: Bool = true
    @Published var limiterThresholdDb: Float = -1.0
}

/// Manages loading, saving, and organizing presets
final class PresetManager: ObservableObject {
    static let shared = PresetManager()
    static let customPresetName = PresetSelection.unsavedName

    @Published var bundledPresets: [EQPreset] = []
    @Published var userPresets: [EQPreset] = []
    @Published var currentPreset: EQPreset?
    @Published var isEnabled: Bool = true
    @Published var lastErrorMessage: String?

    // Live band values live in a separate observable so drags don't redraw the whole popover.
    let bandValues = BandValues()

    var currentBands: [Float] {
        get { bandValues.gains }
        set { bandValues.gains = newValue }
    }
    var currentQFactors: [Float] {
        get { bandValues.qFactors }
        set { bandValues.qFactors = newValue }
    }
    var currentFilterTypes: [FilterType] {
        get { bandValues.filterTypes }
        set { bandValues.filterTypes = newValue }
    }
    var currentFrequencies: [Float] {
        get { bandValues.frequencies }
        set { bandValues.frequencies = newValue }
    }
    var currentPreampDb: Float {
        get { bandValues.preampDb }
        set { bandValues.preampDb = newValue }
    }
    var currentLimiterEnabled: Bool {
        get { bandValues.limiterEnabled }
        set { bandValues.limiterEnabled = newValue }
    }
    var currentLimiterThresholdDb: Float {
        get { bandValues.limiterThresholdDb }
        set { bandValues.limiterThresholdDb = newValue }
    }

    /// Explicit per-band enabled state (preserved from loaded presets).
    private(set) var currentBandEnabled: [Bool] = Array(repeating: false, count: 10)

    // Focus mode state
    @Published var focusedBandIndex: Int? = nil   // nil = no focus, 0-9 = band, 10 = preamp

    // Custom preset state
    @Published var isCustomPreset: Bool = false
    @Published var isEditingPresetName: Bool = false
    @Published var isSavingPreset: Bool = false

    // Cached computed values (updated when presets change)
    private(set) var allPresets: [EQPreset] = []
    private(set) var userPresetIDs: Set<EQPreset.ID> = []
    private var userPresetURLs: [EQPreset.ID: URL] = [:]

    private let userPresetsURL: URL
    private let store: PresetStore

    // Coalesced audio write timer
    private var audioApplyTimer: Timer?
    private var hasPendingAudioApply = false

    private init() {
        userPresetsURL = PresetPaths.applicationSupportDirectory()
            .appendingPathComponent("Presets")
        store = PresetStore(directoryURL: userPresetsURL)

        try? FileManager.default.createDirectory(
            at: userPresetsURL,
            withIntermediateDirectories: true
        )

        loadAllPresets()

        if let saved = IPCController.shared.getCurrentPreset() {
            let restored = PresetSelection.restore(saved, from: allPresets)
            applyPreset(restored.preset)
            if restored.isUnsaved {
                currentPreset = nil
                isCustomPreset = true
            }
        } else if let flatPreset = bundledPresets.first(where: { $0.name == "Flat" }) {
            applyPreset(flatPreset)
        }
    }

    /// Load all presets (bundled + user)
    func loadAllPresets() {
        bundledPresets = loadBundledPresets()
        let records = store.loadUserPresets()
        userPresets = records.map { $0.preset }
        userPresetURLs = Dictionary(uniqueKeysWithValues: records.map { ($0.preset.id, $0.url) })
        allPresets = bundledPresets + userPresets
        userPresetIDs = Set(userPresets.map { $0.id })
    }

    /// Load bundled presets from app Resources or a repository checkout.
    private func loadBundledPresets() -> [EQPreset] {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let resourcePath = Bundle.main.resourcePath {
            candidates.append(URL(fileURLWithPath: resourcePath).appendingPathComponent("Presets"))
            candidates.append(URL(fileURLWithPath: resourcePath).appendingPathComponent("Resources/Presets"))
        }
        if let resourceBundleURL = Bundle.main.url(forResource: "RadioformApp_RadioformApp", withExtension: "bundle"),
           let resourceBundle = Bundle(url: resourceBundleURL),
           let resourcePath = resourceBundle.resourceURL?.path {
            candidates.append(URL(fileURLWithPath: resourcePath).appendingPathComponent("Presets"))
            candidates.append(URL(fileURLWithPath: resourcePath).appendingPathComponent("Resources/Presets"))
        }
        if let found = PathDiscovery.findResourceUpward(
            relativePaths: [
                "apps/mac/RadioformApp/Sources/Resources/Presets",
                "Sources/Resources/Presets"
            ],
            executableURL: Bundle.main.executableURL,
            cwdDirectory: FileManager.default.currentDirectoryPath
        ) {
            candidates.append(found)
        }

        guard let finalURL = candidates.first(where: { fm.fileExists(atPath: $0.path) }) else {
            print("[PresetManager] ERROR: Presets directory not found anywhere!")
            return []
        }

        guard let files = try? fm.contentsOfDirectory(at: finalURL, includingPropertiesForKeys: nil) else {
            print("[PresetManager] ERROR: Failed to read presets directory")
            return []
        }

        let presets: [EQPreset] = files
            .filter { $0.pathExtension.lowercased() == "json" }
            .compactMap { url in
                do {
                    let data = try Data(contentsOf: url)
                    return try PresetJSONCodec.decodePreset(data)
                } catch {
                    print("[PresetManager] ERROR: Failed to load \(url.lastPathComponent): \(error)")
                    return nil
                }
            }
            .sorted { $0.name < $1.name }

        print("[PresetManager] Loaded \(presets.count) bundled presets: \(presets.map { $0.name })")
        return presets
    }

    /// Map preset bands to standard 10-band UI frequencies
    private func mapPresetToStandardBands(_ preset: EQPreset) -> MappedBandResult {
        var gains: [Float] = Array(repeating: 0, count: 10)
        var qFactors: [Float] = Array(repeating: 1.0, count: 10)
        var filterTypes: [FilterType] = Array(repeating: .peak, count: 10)
        var frequencies: [Float] = EQPreset.standardFrequencies
        var enabled: [Bool] = Array(repeating: false, count: 10)
        var warnings: [String] = []

        // If preset has exactly 10 bands, use them directly by index (preserves custom frequencies)
        if preset.bands.count == EQPreset.bandCount {
            for i in 0..<EQPreset.bandCount {
                let band = preset.bands[i]
                gains[i] = band.gainDb
                qFactors[i] = band.qFactor
                filterTypes[i] = band.filterType
                frequencies[i] = band.frequencyHz
                enabled[i] = band.enabled
            }
            return MappedBandResult(
                gains: gains,
                qFactors: qFactors,
                filterTypes: filterTypes,
                frequencies: frequencies,
                enabled: enabled,
                warnings: warnings
            )
        }

        // For presets with fewer bands, use log-distance matching to map to standard slots
        var usedBandIndices = Set<Int>()

        func logDistance(_ f1: Float, _ f2: Float) -> Float {
            return abs(log10(f1) - log10(f2))
        }

        let allBands = preset.bands.enumerated().map { ($0.offset, $0.element) }

        for i in 0..<EQPreset.bandCount {
            let targetFreq = EQPreset.standardFrequencies[i]
            var bestMatch: (index: Int, band: EQBand, distance: Float)?

            for (presetIdx, band) in allBands {
                if usedBandIndices.contains(presetIdx) {
                    continue
                }
                let distance = logDistance(band.frequencyHz, targetFreq)
                if let currentBest = bestMatch {
                    if distance < currentBest.distance {
                        bestMatch = (presetIdx, band, distance)
                    }
                } else {
                    bestMatch = (presetIdx, band, distance)
                }
            }

            if let match = bestMatch {
                let maxToleranceOctaves: Float = 0.5
                let maxLogDistance = maxToleranceOctaves * log10(2)

                if match.distance <= maxLogDistance {
                    gains[i] = match.band.gainDb
                    qFactors[i] = match.band.qFactor
                    filterTypes[i] = match.band.filterType
                    frequencies[i] = match.band.frequencyHz
                    enabled[i] = match.band.enabled
                    usedBandIndices.insert(match.index)
                } else {
                    let octaveDiff = match.distance / log10(2)
                    warnings.append(
                        "Band at \(Int(match.band.frequencyHz))Hz is \(String(format: "%.1f", octaveDiff)) octaves from \(Int(targetFreq))Hz slider - setting to 0dB"
                    )
                }
            }
        }

        let enabledBands = allBands.filter { $0.1.enabled }
        for (presetIdx, band) in enabledBands {
            if !usedBandIndices.contains(presetIdx) {
                warnings.append(
                    "Band at \(Int(band.frequencyHz))Hz (\(String(format: "%.1f", band.gainDb))dB) has no matching slider - ignored"
                )
            }
        }

        return MappedBandResult(
            gains: gains,
            qFactors: qFactors,
            filterTypes: filterTypes,
            frequencies: frequencies,
            enabled: enabled,
            warnings: warnings
        )
    }

    /// Apply preset via IPC
    func applyPreset(_ preset: EQPreset) {
        let safe = preset.sanitized()

        audioApplyTimer?.invalidate()
        audioApplyTimer = nil
        hasPendingAudioApply = false

        do {
            try IPCController.shared.applyPreset(safe)
        } catch {
            print("Failed to apply preset: \(error)")
            lastErrorMessage = error.localizedDescription
        }

        currentPreset = safe
        isEnabled = !safe.bypass

        // Reset custom preset state
        isCustomPreset = false
        isEditingPresetName = false

        // Update all tracked state from preset
        let result = mapPresetToStandardBands(safe)
        bandValues.gains = result.gains
        bandValues.qFactors = result.qFactors
        bandValues.filterTypes = result.filterTypes
        bandValues.frequencies = result.frequencies
        bandValues.preampDb = safe.preampDb
        bandValues.limiterEnabled = safe.limiterEnabled
        bandValues.limiterThresholdDb = safe.limiterThresholdDb
        currentBandEnabled = result.enabled

        if !result.warnings.isEmpty {
            print("[PresetManager] Preset '\(safe.name)' mapping warnings:")
            for warning in result.warnings {
                print("  - \(warning)")
            }
        }
    }

    /// Update a single band and apply after a short coalescing delay.
    func updateBand(index: Int, gainDb: Float) {
        guard index >= 0 && index < EQPreset.bandCount else { return }
        let clamped = min(max(gainDb, -12.0), 12.0)
        bandValues.gains[index] = clamped
        if abs(clamped) > 0.01 {
            currentBandEnabled[index] = true
        }

        if isEnabled {
            markCustomIfNeeded()
        }
        applyCurrentStateToAudio()
    }

    /// Round dB level to 1 decimal place
    private func roundDb(_ db: Float) -> Float { (db * 10).rounded() / 10 }

    /// Build the host preset representing current live state.
    private func buildCurrentPreset() -> EQPreset {
        return PresetBuilder.makePreset(
            name: currentPreset?.name ?? Self.customPresetName,
            gains: currentBands.map { roundDb($0) },
            qFactors: currentQFactors,
            filterTypes: currentFilterTypes,
            frequencies: currentFrequencies,
            bandEnabled: currentBandEnabled,
            preampDb: currentPreampDb,
            limiterEnabled: currentLimiterEnabled,
            limiterThresholdDb: currentLimiterThresholdDb,
            bypass: !isEnabled
        )
    }

    /// Apply current state to audio, coalesced with a ~40 ms trailing timer in common run loop mode.
    private func applyCurrentStateToAudio() {
        hasPendingAudioApply = true
        audioApplyTimer?.invalidate()
        let timer = Timer(timeInterval: 0.04, repeats: false) { [weak self] _ in
            self?.doApplyCurrentStateToAudio()
        }
        audioApplyTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func doApplyCurrentStateToAudio() {
        audioApplyTimer = nil
        hasPendingAudioApply = false

        // Keep the real band/preamp/limiter data when disabled; bypass tells the host to pass through.
        let preset = buildCurrentPreset()
        do {
            try IPCController.shared.applyPreset(preset)
        } catch {
            print("Failed to apply current state: \(error)")
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Apply current state (preserving band data; bypass flag reflects enabled state)
    func applyCurrentState() {
        if isEnabled {
            currentPreset = nil
            isCustomPreset = true
        }
        applyCurrentStateToAudio()
    }

    /// Toggle EQ enabled state
    func toggleEnabled() {
        isEnabled.toggle()
        applyCurrentState()
    }

    /// Synchronously flush any pending trailing write (called on termination).
    func flushPendingAudioApply() {
        audioApplyTimer?.invalidate()
        audioApplyTimer = nil

        if hasPendingAudioApply {
            hasPendingAudioApply = false
            let preset = buildCurrentPreset()
            do {
                try IPCController.shared.applyPresetAndFlush(preset)
            } catch {
                print("Failed to flush current state: \(error)")
            }
        }
        IPCController.shared.flush()
    }

    // MARK: - Band Advanced Settings

    /// Update Q factor for a specific band
    func updateBandQ(index: Int, qFactor: Float) {
        guard index >= 0 && index < EQPreset.bandCount else { return }
        bandValues.qFactors[index] = max(0.1, min(10.0, qFactor))
        enableIfGainIndependent(index)
        markCustomIfNeeded()
        applyCurrentStateToAudio()
    }

    /// Pass, notch and band-pass filters have no gain slider movement to switch them on,
    /// so choosing or adjusting one enables its band.
    private func enableIfGainIndependent(_ index: Int) {
        if bandValues.filterTypes[index].isGainIndependent {
            currentBandEnabled[index] = true
        }
    }

    /// Update filter type for a specific band.
    func updateBandFilterType(index: Int, filterType: FilterType) {
        guard index >= 0 && index < EQPreset.bandCount else { return }
        bandValues.filterTypes[index] = filterType
        enableIfGainIndependent(index)
        markCustomIfNeeded()
        applyCurrentStateToAudio()
    }

    /// Update frequency for a specific band
    func updateBandFrequency(index: Int, frequencyHz: Float) {
        guard index >= 0 && index < EQPreset.bandCount else { return }
        bandValues.frequencies[index] = max(20, min(20000, frequencyHz))
        enableIfGainIndependent(index)
        markCustomIfNeeded()
        applyCurrentStateToAudio()
    }

    // MARK: - Global Settings

    /// Update preamp gain
    func updatePreamp(gainDb: Float) {
        bandValues.preampDb = max(-12.0, min(12.0, gainDb))
        markCustomIfNeeded()
        applyCurrentStateToAudio()
    }

    /// Update limiter enabled state
    func updateLimiterEnabled(_ enabled: Bool) {
        bandValues.limiterEnabled = enabled
        markCustomIfNeeded()
        applyCurrentStateToAudio()
    }

    /// Update limiter threshold
    func updateLimiterThreshold(db: Float) {
        bandValues.limiterThresholdDb = max(-6.0, min(0.0, db))
        markCustomIfNeeded()
        applyCurrentStateToAudio()
    }

    // MARK: - Focus Mode

    /// Toggle focus on a band (double-click behavior)
    func toggleFocusedBand(_ index: Int) {
        focusedBandIndex = focusedBandIndex == index ? nil : index
    }

    /// Set focused band directly (used for unfocusing on empty space click)
    func setFocusedBand(_ index: Int?) {
        focusedBandIndex = index
    }

    // MARK: - Custom Preset Management

    /// Mark as custom preset if a saved preset was active
    private func markCustomIfNeeded() {
        if currentPreset != nil && isEnabled {
            currentPreset = nil
        }
        if !isCustomPreset && isEnabled {
            isCustomPreset = true
        }
    }

    /// Validate preset name for saving
    func validatePresetName(_ name: String) -> Bool {
        return PresetValidation.isValidPresetName(name)
    }

    /// Generate a unique preset name avoiding name and filename collisions, <= 63 UTF-8 bytes.
    func generateUniqueName(_ baseName: String) -> String {
        let allPresetNames = Set((bundledPresets + userPresets).map { $0.name })
        var existingFilenames = Set(userPresetURLs.values.map { $0.lastPathComponent })
        if let diskNames = try? FileManager.default.contentsOfDirectory(atPath: userPresetsURL.path) {
            existingFilenames.formUnion(diskNames)
        }

        return PresetValidation.uniqueName(baseName: baseName) { candidate in
            if allPresetNames.contains(candidate) { return true }
            return existingFilenames.contains(PresetStore.filename(forName: candidate))
        }
    }

    /// Save current EQ state as a custom preset.
    /// Leaves editing-mode lifecycle to the view so "Saved" feedback can be shown.
    @MainActor
    func saveCustomPreset(name: String) async throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        guard validatePresetName(trimmedName) else {
            throw PresetError.invalidPreset
        }

        let finalName = generateUniqueName(trimmedName)
        var newPreset = buildCurrentPreset()
        newPreset.name = finalName
        newPreset.bypass = false

        _ = try store.save(newPreset)
        loadAllPresets()

        if let reloadedPreset = userPresets.first(where: { $0.name == finalName }) {
            currentPreset = reloadedPreset
        } else {
            currentPreset = newPreset
        }

        isCustomPreset = false
        lastErrorMessage = nil
        // preset.json still holds the unsaved name; rewrite it so the next launch
        // shows this preset as selected.
        applyCurrentStateToAudio()
    }

    /// Cancel editing mode
    func cancelEditing() {
        isEditingPresetName = false
    }

    /// Delete a user preset by its remembered source URL.
    func deletePreset(_ preset: EQPreset) throws {
        guard let url = userPresetURLs[preset.id] else {
            throw PresetError.invalidPreset
        }
        try store.delete(at: url)
        lastErrorMessage = nil
        loadAllPresets()

        // Reloading gives every preset a new id; keep the selection pointing at a live one.
        guard let current = currentPreset else { return }
        if current.id != preset.id, let reloaded = allPresets.first(where: { $0.name == current.name }) {
            currentPreset = reloaded
        } else {
            currentPreset = nil
            isCustomPreset = true
        }
    }
}
