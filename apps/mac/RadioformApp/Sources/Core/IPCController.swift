import Foundation
import Darwin

public let presetChangedNotificationName = "com.radioform.preset.changed"

@_silgen_name("notify_post")
private func rf_notify_post(_ name: UnsafePointer<CChar>) -> UInt32

/// JSON encoding/decoding helpers matching the host preset.json contract.
public enum PresetJSONCodec {
    /// Encode a preset for the host control file: compact JSON, exact contract keys,
    /// sanitized ranges/name, and exactly 10 bands.
    public static func encodeForHost(_ preset: EQPreset) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(preset.sanitizedForHost())
    }

    /// Encode a user preset file: compact JSON with sanitized values (preserves band count).
    public static func encodePresetFile(_ preset: EQPreset) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(preset.sanitized())
    }

    /// Decode and sanitize a preset read from disk or the control file.
    public static func decodePreset(_ data: Data) throws -> EQPreset {
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(EQPreset.self, from: data)
        return decoded.sanitized()
    }
}

/// Serial, atomic writer for the host IPC JSON file.
/// Writes to a unique temp file in the destination directory and atomically `rename(2)`s over
/// the destination, then posts the Darwin notification. All file I/O happens off the caller's
/// thread on a dedicated serial queue.
public final class PresetIPCWriter {
    public let destinationURL: URL
    private let queue: DispatchQueue
    private let notifyClosure: () -> Void

    public init(
        destinationURL: URL,
        queueLabel: String = "com.radioform.preset.ipc.writer",
        notify: @escaping () -> Void = PresetIPCWriter.postDefaultNotification
    ) {
        self.destinationURL = destinationURL
        self.queue = DispatchQueue(label: queueLabel, qos: .userInitiated)
        self.notifyClosure = notify
    }

    public static func postDefaultNotification() {
        _ = rf_notify_post(presetChangedNotificationName)
    }

    /// Enqueue an asynchronous write. Writes preserve submission order on the serial queue.
    public func write(_ preset: EQPreset) {
        queue.async { [weak self] in
            guard let self = self else { return }
            do {
                let data = try PresetJSONCodec.encodeForHost(preset)
                try self.writeDataOnQueue(data)
                self.notifyClosure()
            } catch {
                print("[PresetIPCWriter] Failed to write preset: \(error)")
            }
        }
    }

    /// Synchronous write used for flushing on quit and by tests.
    public func writeSync(_ preset: EQPreset) throws {
        let data = try PresetJSONCodec.encodeForHost(preset)
        try queue.sync {
            try self.writeDataOnQueue(data)
            self.notifyClosure()
        }
    }

    public func writeSync(data: Data) throws {
        try queue.sync {
            try self.writeDataOnQueue(data)
            self.notifyClosure()
        }
    }

    /// Wait until all previously enqueued writes have completed.
    public func flush() {
        queue.sync {}
    }

    private func writeDataOnQueue(_ data: Data) throws {
        let fm = FileManager.default
        let directory = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let tempURL = directory.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).tmp-\(getpid())-\(UUID().uuidString)"
        )

        do {
            try data.write(to: tempURL, options: [])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)

            let result = rename(tempURL.path, destinationURL.path)
            if result != 0 {
                let code = errno
                try? fm.removeItem(at: tempURL)
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(code),
                    userInfo: [
                        NSLocalizedDescriptionKey: "Atomic rename failed: \(String(cString: strerror(code)))",
                        NSFilePathErrorKey: destinationURL.path
                    ]
                )
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }
}

/// Application Support directory for Radioform, with a safe fallback if the URL lookup fails.
public enum PresetPaths {
    public static func applicationSupportDirectory() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Radioform")
    }

    public static func logsDirectory() -> URL {
        let base = FileManager.default.urls(
            for: .libraryDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library")
        return base.appendingPathComponent("Logs/Radioform")
    }
}

/// Handles IPC with audio host via JSON control file
public final class IPCController {
    public static let shared = IPCController()

    public let presetFileURL: URL
    public var presetFilePath: String { presetFileURL.path }
    private let writer: PresetIPCWriter

    private init() {
        let support = PresetPaths.applicationSupportDirectory()
        try? FileManager.default.createDirectory(
            at: support,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        presetFileURL = support.appendingPathComponent("preset.json")
        writer = PresetIPCWriter(destinationURL: presetFileURL)
    }

    /// Apply preset by writing to control file off-main, then posting the Darwin notification.
    public func applyPreset(_ preset: EQPreset) throws {
        writer.write(preset)
    }

    /// Synchronously write the latest preset (used when flushing pending changes on quit).
    public func applyPresetAndFlush(_ preset: EQPreset) throws {
        try writer.writeSync(preset)
    }

    /// Wait for all asynchronous writes to finish.
    public func flush() {
        writer.flush()
    }

    /// Read current preset from control file, sanitizing/clamping values.
    public func getCurrentPreset() -> EQPreset? {
        guard FileManager.default.fileExists(atPath: presetFilePath) else {
            return nil
        }

        do {
            let data = try Data(contentsOf: presetFileURL)
            return try PresetJSONCodec.decodePreset(data)
        } catch {
            print("Failed to read current preset: \(error)")
            return nil
        }
    }
}
