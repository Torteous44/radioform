import Testing
import Foundation
@testable import RadioformAppCore

@Suite("Host log file")
struct HostLogFileTests {
    @Test func createsDirectoryWith0700AndRotatesOversizedLog() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("radioform-log-test-\(UUID().uuidString)")
        let logs = root.appendingPathComponent("Logs/Radioform")
        defer { try? fm.removeItem(at: root) }

        let logURL = try HostLogFile.prepare(directory: logs, maxBytes: 4)
        let attributes = try fm.attributesOfItem(atPath: logs.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(fm.fileExists(atPath: logURL.path))
        #expect(try Data(contentsOf: logURL).isEmpty)

        try Data("12345".utf8).write(to: logURL)
        let rotatedLogURL = try HostLogFile.prepare(directory: logs, maxBytes: 4)
        #expect(rotatedLogURL == logURL)
        #expect(try Data(contentsOf: logs.appendingPathComponent("host.log.1")) == Data("12345".utf8))
        #expect(try Data(contentsOf: logURL).isEmpty)

        // Under limit: no further rotation.
        try Data("abc".utf8).write(to: logURL)
        _ = try HostLogFile.prepare(directory: logs, maxBytes: 4)
        #expect(try Data(contentsOf: logs.appendingPathComponent("host.log.1")) == Data("12345".utf8))
        #expect(try Data(contentsOf: logURL) == Data("abc".utf8))
    }
}

@Suite("Onboarding state")
struct OnboardingStateTests {
    @Test func resetClearsLastVersionCheckAndInstallDateRequiresDriver() throws {
        let suiteName = "com.radioform.test.onboarding.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        OnboardingState.markCompleted(driverInstalled: false, defaults: defaults)
        #expect(OnboardingState.hasCompleted(defaults: defaults))
        #expect(OnboardingState.driverInstallDate(defaults: defaults) == nil)
        OnboardingState.updateLastDriverVersionCheck("2.0.0", defaults: defaults)
        #expect(OnboardingState.lastDriverVersionCheck(defaults: defaults) == "2.0.0")

        OnboardingState.reset(defaults: defaults)
        #expect(!OnboardingState.hasCompleted(defaults: defaults))
        #expect(OnboardingState.lastDriverVersionCheck(defaults: defaults) == nil)
        #expect(OnboardingState.driverInstallDate(defaults: defaults) == nil)

        OnboardingState.markCompleted(driverInstalled: true, defaults: defaults)
        #expect(OnboardingState.driverInstallDate(defaults: defaults) != nil)
    }
}

@Suite("Dev path discovery")
struct PathDiscoveryTests {
    @Test func upwardWalkStopsAtTheRoot() {
        func walk(_ path: String) -> [String] {
            PathDiscovery.selfAndAncestors(of: URL(fileURLWithPath: path)).map(\.path)
        }
        #expect(walk("/") == ["/"])
        #expect(walk("/a/b") == ["/a/b", "/a", "/"])
        #expect(walk("/a/../..") == ["/"])
    }

    /// Finder launches apps with "/" as the current directory and there is no repository
    /// to find, so the search has to run out of directories and return.
    @Test func packagedAppLaunchedFromFinderFindsOnlyTheBundledHost() {
        let missing = "/radioform-missing-\(UUID().uuidString)/Radioform.app/Contents/MacOS"
        let executable = URL(fileURLWithPath: "\(missing)/RadioformApp")
        #expect(PathDiscovery.hostExecutableCandidates(
            executableURL: executable, cwdDirectory: "/", environment: [:]
        ) == ["\(missing)/RadioformHost"])
        #expect(PathDiscovery.findResourceUpward(
            relativePaths: ["Sources/Resources/no-such-file"], executableURL: executable, cwdDirectory: "/"
        ) == nil)
    }

    @Test func findsRepoRootUpwardAndChecksAllHostBuildLayouts() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("radioform-path-test-\(UUID().uuidString)")
        let marker = root.appendingPathComponent("packages/host/Package.swift")
        let nested = root.appendingPathComponent("apps/mac/RadioformApp/.build/arm64-apple-macosx/debug")
        try fm.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        fm.createFile(atPath: marker.path, contents: Data())
        defer { try? fm.removeItem(at: root) }

        let found = PathDiscovery.findRepoRoot(startingAt: nested)
        #expect(found?.standardizedFileURL.path == root.standardizedFileURL.path)

        let executable = nested.appendingPathComponent("RadioformApp")
        let candidates = PathDiscovery.hostExecutableCandidates(
            executableURL: executable,
            cwdDirectory: "/tmp",
            architecture: "arm64-apple-macosx",
            environment: [:],
            fileManager: fm
        )
        let rootPath = root.standardizedFileURL.path
        #expect(candidates.contains("\(rootPath)/packages/host/.build/arm64-apple-macosx/release/RadioformHost"))
        #expect(candidates.contains("\(rootPath)/packages/host/.build/arm64-apple-macosx/debug/RadioformHost"))
        #expect(candidates.contains("\(rootPath)/packages/host/.build/x86_64-apple-macosx/release/RadioformHost"))
        #expect(candidates.contains("\(rootPath)/packages/host/.build/release/RadioformHost"))
        #expect(candidates.contains("\(rootPath)/packages/host/.build/debug/RadioformHost"))
        #expect(candidates.contains("\(rootPath)/packages/host/.build/universal/release/RadioformHost"))
        #expect(candidates.contains("\(nested.path)/RadioformHost"))
        #expect(!candidates.contains { $0.contains("~/radioform") })
    }
}
