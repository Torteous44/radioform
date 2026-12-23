import Foundation
import CRadioformAudio

// Fixed pipeline format: the proxy device exposes a 48 kHz stereo stream.
// The host's shared-memory rings, DSP engine and AUHAL input-scope stream
// format are always 48 kHz stereo float32; AUHAL's high-quality SRC converts
// to whatever sample rate the physical output device runs at.
enum RadioformConfig {
    static let sampleRate: UInt32 = 48000
    static let channels: UInt32 = 2
    static let format: RFAudioFormat = RF_FORMAT_FLOAT32
    static let durationMs: UInt32 = 100

    static let heartbeatInterval: TimeInterval = 1.0
    static let presetMonitorInterval: TimeInterval = 1.0
    static let presetNotificationName = "com.radioform.preset.changed"

    static let proxyWaitTimeout: TimeInterval = 3.0
    static let proxyPollInterval: TimeInterval = 0.1
    static let deviceSwitchCooldown: TimeInterval = 0.5
    static let physicalDeviceSwitchDelay: TimeInterval = 0.05

    static let wakeRecoveryDelay: TimeInterval = 1.5
    static let wakeRetryMaxAttempts = 4
    static let wakeRetryDelays: [TimeInterval] = [0, 2.0, 4.0, 8.0]
}
