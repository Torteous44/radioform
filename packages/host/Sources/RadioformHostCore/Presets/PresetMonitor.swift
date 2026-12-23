import Foundation
import Darwin
import CRadioformAudio

struct PresetFileIdentity: Equatable {
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64
    let inode: UInt64
}

private func presetNotificationCallback(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let monitor = Unmanaged<PresetMonitor>.fromOpaque(context).takeUnretainedValue()
    monitor.pollOnce()
}

final class PresetMonitor {
    private let loader: PresetLoading
    private let processor: DSPProcessor
    private let presetPath: String
    private let queue = DispatchQueue(label: "com.radioform.preset-monitor")
    private var timer: DispatchSourceTimer?
    /// -1 when not registered; 0 is a valid notify token.
    private var notifyToken: Int32 = -1
    private var lastSuccessfulIdentity: PresetFileIdentity?
    private var lastFailedLogIdentity: PresetFileIdentity?

    private(set) var lastAppliedName: String?
    private(set) var successfulLoadCount: Int = 0

    init(
        loader: PresetLoading = PresetLoader(),
        processor: DSPProcessor,
        presetPath: String = HostPaths.default.presetFilePath
    ) {
        self.loader = loader
        self.processor = processor
        self.presetPath = presetPath
    }

    deinit {
        stopMonitoring()
    }

    func startMonitoring() {
        guard timer == nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now(),
            repeating: RadioformConfig.presetMonitorInterval
        )
        timer.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        timer.resume()
        self.timer = timer

        var token: Int32 = -1
        let status = RadioformConfig.presetNotificationName.withCString { name in
            rf_notify_register_dispatch(
                name,
                &token,
                Unmanaged.passUnretained(queue).toOpaque(),
                presetNotificationCallback,
                Unmanaged.passUnretained(self).toOpaque()
            )
        }
        if status == 0 {
            notifyToken = token
        } else {
            print("[Preset] WARNING: Darwin notification registration failed (\(status)); relying on \(RadioformConfig.presetMonitorInterval)s polling")
        }
    }

    func stopMonitoring() {
        timer?.cancel()
        timer = nil
        if notifyToken >= 0 {
            rf_notify_cancel(notifyToken)
            notifyToken = -1
        }
    }

    /// Check the preset file identity and load/apply if it changed since the
    /// last successful load. Failed parses are not recorded, so the same file
    /// is retried on the next poll/notification.
    func pollOnce() {
        guard let identity = currentFileIdentity() else { return }
        if let last = lastSuccessfulIdentity, last == identity {
            return
        }
        loadAndApply(identity: identity)
    }

    private func currentFileIdentity() -> PresetFileIdentity? {
        var info = stat()
        guard stat(presetPath, &info) == 0 else { return nil }
        return PresetFileIdentity(
            mtimeSec: Int(info.st_mtimespec.tv_sec),
            mtimeNsec: Int(info.st_mtimespec.tv_nsec),
            size: Int64(info.st_size),
            inode: UInt64(info.st_ino)
        )
    }

    private func loadAndApply(identity: PresetFileIdentity) {
        do {
            let loaded = try loader.load(from: presetPath)
            let applied = processor.applyPreset(loaded.preset)
            processor.setBypass(loaded.bypass)

            guard applied else {
                if lastFailedLogIdentity != identity {
                    lastFailedLogIdentity = identity
                    print("[Preset] Failed to apply preset from \(presetPath)")
                }
                return
            }

            lastSuccessfulIdentity = identity
            lastFailedLogIdentity = nil
            successfulLoadCount += 1

            let name = withUnsafeBytes(of: loaded.preset.name) { raw -> String in
                guard let base = raw.baseAddress else { return "" }
                return String(cString: base.assumingMemoryBound(to: CChar.self))
            }
            lastAppliedName = name
            print("[Preset] Applied '\(name)' bands=\(loaded.preset.num_bands) bypass=\(loaded.bypass ? "on" : "off")")
        } catch {
            if lastFailedLogIdentity != identity {
                lastFailedLogIdentity = identity
                print("[Preset] Failed to load: \(error)")
            }
        }
    }
}
