import Foundation
import Darwin

/// Snapshot of a process used by the host-matching helper.
public struct RunningProcess: Equatable, Sendable {
    public let pid: Int32
    public let name: String
    public let executablePath: String?

    public init(pid: Int32, name: String, executablePath: String?) {
        self.pid = pid
        self.name = name
        self.executablePath = executablePath
    }
}

/// Identifies RadioformHost processes by exact process name AND verified executable path.
public enum HostProcessMatcher {
    public static let processName = "RadioformHost"

    public static func normalizedPath(_ path: String) -> String {
        return URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
    }

    public static func matches(
        process: RunningProcess,
        expectedExecutablePaths: [String],
        ownPID: Int32 = getpid()
    ) -> Bool {
        guard process.pid > 0, process.pid != ownPID else { return false }
        guard process.name == processName else { return false }
        guard let executablePath = process.executablePath, !executablePath.isEmpty else { return false }

        let normalizedProcessPath = normalizedPath(executablePath)
        return expectedExecutablePaths.contains { expectedPath in
            normalizedPath(expectedPath) == normalizedProcessPath
        }
    }

    public static func matchingPIDs(
        processes: [RunningProcess],
        expectedExecutablePaths: [String],
        ownPID: Int32 = getpid()
    ) -> [Int32] {
        return processes
            .filter { matches(process: $0, expectedExecutablePaths: expectedExecutablePaths, ownPID: ownPID) }
            .map { $0.pid }
    }

    public static func parsePGRepOutput(_ output: String) -> [Int32] {
        let separators = CharacterSet.whitespacesAndNewlines
        return output
            .components(separatedBy: separators)
            .compactMap { Int32($0) }
    }
}

/// Removes only Radioform IPC files in /tmp that are regular files owned by the current uid.
public enum TempIPCCleanup {
    public static let controlFileName = "radioform-devices.txt"

    /// True only for the control file and shared-memory files (not logs/presets/other users' files).
    public static func isOwnedIPCFileName(_ name: String) -> Bool {
        if name == controlFileName { return true }
        guard name.hasPrefix("radioform-") else { return false }
        if name.hasSuffix(".log") || name.hasSuffix(".txt") || name.hasSuffix(".json") || name.hasSuffix(".tmp") {
            return false
        }
        return true
    }

    /// Delete owned regular IPC files. Symlinks, directories, foreign-owned files, and
    /// unrelated files are left untouched. Returns removed file names.
    @discardableResult
    public static func cleanup(directory: String = "/tmp", uid: uid_t = getuid()) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory) else {
            return []
        }

        var removed: [String] = []
        for name in names where isOwnedIPCFileName(name) {
            let path = (directory as NSString).appendingPathComponent(name)
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            guard (info.st_mode & S_IFMT) == S_IFREG else { continue }
            guard info.st_uid == uid else { continue }
            if unlink(path) == 0 {
                removed.append(name)
            }
        }
        return removed
    }
}
