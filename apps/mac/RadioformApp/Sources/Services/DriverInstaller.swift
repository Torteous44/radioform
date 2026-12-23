import Foundation
import Combine
import RadioformAppCore

/// Driver installation states
enum DriverInstallState: Equatable {
    case notStarted
    case checkingExisting
    case copying
    case settingPermissions
    case restartingAudio
    case verifying
    case complete
    case failed(String)

    var isComplete: Bool {
        if case .complete = self {
            return true
        }
        return false
    }

    var isFailed: Bool {
        if case .failed = self {
            return true
        }
        return false
    }

    var description: String {
        switch self {
        case .notStarted:
            return "Ready to install"
        case .checkingExisting:
            return "Checking for existing driver..."
        case .copying:
            return "Copying driver files..."
        case .settingPermissions:
            return "Setting permissions..."
        case .restartingAudio:
            return "Restarting audio system..."
        case .verifying:
            return "Verifying installation..."
        case .complete:
            return "Installation complete!"
        case .failed(let error):
            return "Failed: \(error)"
        }
    }
}

/// Handles driver installation, update, and verification.
final class DriverInstaller: ObservableObject {
    @Published var state: DriverInstallState = .notStarted
    @Published var progress: Double = 0.0

    private let installLock = NSLock()
    private var installInProgress = false

    private func beginInstall() -> Bool {
        installLock.lock()
        defer { installLock.unlock() }
        if installInProgress { return false }
        installInProgress = true
        return true
    }

    private func endInstall() {
        installLock.lock()
        installInProgress = false
        installLock.unlock()
    }

    /// Install or update the driver with progress updates.
    /// Skips only when the installed version equals the bundled version and the bundle is
    /// intact and compatible.
    @MainActor
    func installDriver() async throws {
        guard beginInstall() else {
            print("Driver installation already in progress, ignoring duplicate request")
            return
        }
        defer { endInstall() }

        state = .checkingExisting
        progress = 0.1

        let driverSource = try findDriverBundle()
        guard let bundledVersion = DriverBundle.version(atDriverBundlePath: driverSource) else {
            throw DriverInstallError.invalidSource("Bundled driver is missing valid version metadata")
        }

        let installedPath = DriverBundle.installedBundlePath
        let installedVersion = DriverBundle.version(atDriverBundlePath: installedPath)
        let installedIntact = DriverBundle.isIntact(atDriverBundlePath: installedPath)

        if let installedVersion = installedVersion,
           VersionManager.versionsAreEqual(installedVersion, bundledVersion),
           installedIntact,
           !VersionManager.installedDriverIsIncompatible() {
            print("Driver already up to date (version \(installedVersion)), skipping installation")
            state = .complete
            progress = 1.0
            return
        }

        if FileManager.default.fileExists(atPath: installedPath) {
            print("Installed driver needs replacement (installed: \(installedVersion ?? "unreadable"), bundled: \(bundledVersion), intact: \(installedIntact))")
        }

        state = .copying
        progress = 0.3

        try await installDriverWithPrivileges(from: driverSource)

        state = .settingPermissions
        progress = 0.5
        try await Task.sleep(nanoseconds: 500_000_000)

        state = .restartingAudio
        progress = 0.7
        print("Waiting for audio system to restart...")
        try await Task.sleep(nanoseconds: 2_000_000_000)

        state = .verifying
        progress = 0.9

        guard DriverBundle.isIntact(atDriverBundlePath: installedPath) else {
            throw DriverInstallError.verificationFailed
        }
        guard let actualVersion = DriverBundle.version(atDriverBundlePath: installedPath),
              VersionManager.versionsAreEqual(actualVersion, bundledVersion)
        else {
            throw DriverInstallError.verificationFailed
        }

        state = .complete
        progress = 1.0
        print("Driver installed successfully (version \(actualVersion))")
    }

    /// Find and validate the bundled driver inside Bundle.main's Resources.
    private func findDriverBundle() throws -> String {
        let fileManager = FileManager.default
        let resourcesRoot = Bundle.main.resourceURL?.path ?? Bundle.main.resourcePath
        var candidates: [String] = []

        if let bundlePath = Bundle.main.resourcePath {
            candidates.append("\(bundlePath)/\(DriverBundle.driverName)")
            candidates.append("\(bundlePath)/Resources/\(DriverBundle.driverName)")
        }
        if let resourcePath = Bundle.main.path(forResource: "RadioformDriver", ofType: "driver") {
            candidates.append(resourcePath)
        }

        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate).inserted {
            if fileManager.fileExists(atPath: candidate) || URL(fileURLWithPath: candidate).isSymlink {
                return try DriverInstallScript.validateDriverSource(candidate, resourcesRoot: resourcesRoot)
            }
        }

        print("WARNING: Driver bundle not found in app resources")
        throw DriverInstallError.driverNotFound
    }

    /// Install driver with a single admin prompt via osascript (argv, never string interpolation).
    private func installDriverWithPrivileges(from source: String) async throws {
        let token = UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        let script = try DriverInstallScript.privilegedAppleScript(
            source: source,
            stagingToken: token
        )
        try await Self.runAppleScript(script)
        print("Driver installed and coreaudiod restarted")
    }

    /// Run AppleScript through /usr/bin/osascript with the script passed as an argv value.
    /// Runs off the main thread and drains the output pipe before waiting for exit.
    private nonisolated static func runAppleScript(_ source: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                task.arguments = ["-e", source]

                let pipe = Pipe()
                task.standardOutput = pipe
                task.standardError = pipe

                do {
                    try task.run()
                } catch {
                    continuation.resume(
                        throwing: DriverInstallError.installFailed(
                            "Could not launch osascript: \(error.localizedDescription)"
                        )
                    )
                    return
                }

                // Drain until EOF (child exit) before waitUntilExit() to avoid pipe deadlocks.
                let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()

                if task.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    let output = String(data: outputData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let message = output.isEmpty
                        ? "osascript exited with status \(task.terminationStatus)"
                        : output
                    print("Driver install failed: \(message)")
                    continuation.resume(throwing: DriverInstallError.installFailed(message))
                }
            }
        }
    }
}

private extension URL {
    var isSymlink: Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return false
        }
        return (attributes[.type] as? FileAttributeType) == .typeSymbolicLink
    }
}

/// Driver installation errors
enum DriverInstallError: Error, LocalizedError {
    case driverNotFound
    case invalidSource(String)
    case installFailed(String)
    case verificationFailed

    var errorDescription: String? {
        switch self {
        case .driverNotFound:
            return "Driver bundle not found in app resources"
        case .invalidSource(let message):
            return "Invalid driver bundle: \(message)"
        case .installFailed(let message):
            return "Failed to install driver: \(message)"
        case .verificationFailed:
            return "Driver installation could not be verified"
        }
    }
}
