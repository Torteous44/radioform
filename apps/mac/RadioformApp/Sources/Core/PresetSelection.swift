import Foundation

/// Works out which preset the UI should show for the state saved in preset.json.
public enum PresetSelection {
    /// Name written to preset.json while the user has unsaved edits. It is not a
    /// valid name for a saved preset, so it never refers to one.
    public static let unsavedName = "Custom"

    public struct Restored {
        public let preset: EQPreset
        /// The curve does not belong to a bundled or user preset, so the UI should
        /// offer to save it.
        public let isUnsaved: Bool
    }

    /// Presets get a new id each time they are loaded, so saved state is matched by name.
    public static func restore(_ saved: EQPreset, from presets: [EQPreset]) -> Restored {
        guard saved.name != unsavedName,
              var match = presets.first(where: { $0.name == saved.name }) else {
            return Restored(preset: saved, isUnsaved: true)
        }
        match.bypass = saved.bypass
        return Restored(preset: match, isUnsaved: false)
    }
}
