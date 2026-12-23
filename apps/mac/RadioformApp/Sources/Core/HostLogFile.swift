import Foundation

/// Prepares the host log file: creates the log directory with 0700 permissions and
/// rotates host.log to host.log.1 when it exceeds the size limit at launch.
public enum HostLogFile {
    public static let defaultMaxBytes = 5 * 1024 * 1024

    @discardableResult
    public static func prepare(
        directory: URL = PresetPaths.logsDirectory(),
        fileName: String = "host.log",
        maxBytes: Int = HostLogFile.defaultMaxBytes,
        fileManager: FileManager = .default
    ) throws -> URL {
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let logURL = directory.appendingPathComponent(fileName)
        let rotatedURL = directory.appendingPathComponent(fileName + ".1")

        if let attributes = try? fileManager.attributesOfItem(atPath: logURL.path),
           let size = attributes[.size] as? NSNumber,
           size.int64Value > Int64(maxBytes) {
            if fileManager.fileExists(atPath: rotatedURL.path) {
                try? fileManager.removeItem(at: rotatedURL)
            }
            do {
                try fileManager.moveItem(at: logURL, to: rotatedURL)
            } catch {
                print("[HostLogFile] Failed to rotate \(logURL.path): \(error)")
            }
        }

        if !fileManager.fileExists(atPath: logURL.path) {
            fileManager.createFile(
                atPath: logURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        }

        return logURL
    }
}
