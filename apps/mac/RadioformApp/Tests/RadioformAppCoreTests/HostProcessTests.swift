import Testing
import Foundation
import Darwin
@testable import RadioformAppCore

@Suite("Host process matching and temp IPC cleanup")
struct HostProcessTests {
    @Test func matchesExactNameAndExpectedExecutablePathOnly() {
        let packaged = "/Applications/Radioform.app/Contents/MacOS/RadioformHost"
        let dev = "/Users/dev/radioform/packages/host/.build/arm64-apple-macosx/release/RadioformHost"
        let expected = [packaged, dev]

        let good = RunningProcess(pid: 100, name: "RadioformHost", executablePath: packaged)
        let goodDev = RunningProcess(pid: 101, name: "RadioformHost", executablePath: dev)
        let wrongPath = RunningProcess(pid: 102, name: "RadioformHost", executablePath: "/tmp/evil/RadioformHost")
        let wrongName = RunningProcess(pid: 103, name: "RadioformHostHelper", executablePath: packaged)
        let substringName = RunningProcess(pid: 104, name: "MyRadioformHost", executablePath: packaged)
        let missingPath = RunningProcess(pid: 105, name: "RadioformHost", executablePath: nil)
        let own = RunningProcess(pid: 200, name: "RadioformHost", executablePath: packaged)

        let pids = HostProcessMatcher.matchingPIDs(
            processes: [good, goodDev, wrongPath, wrongName, substringName, missingPath, own],
            expectedExecutablePaths: expected,
            ownPID: 200
        )
        #expect(pids == [100, 101])
        #expect(HostProcessMatcher.matches(process: good, expectedExecutablePaths: expected, ownPID: 1))
        #expect(!HostProcessMatcher.matches(process: wrongName, expectedExecutablePaths: expected, ownPID: 1))
        #expect(!HostProcessMatcher.matches(process: wrongPath, expectedExecutablePaths: expected, ownPID: 1))
        #expect(!HostProcessMatcher.matches(process: own, expectedExecutablePaths: expected, ownPID: 200))
    }

    @Test func parsesPgrepOutputIgnoringJunk() {
        let output = " 123\n456\r\nnot-a-pid\n\n"
        #expect(HostProcessMatcher.parsePGRepOutput(output) == [123, 456])
        #expect(HostProcessMatcher.parsePGRepOutput("") == [])
    }

    @Test func tempIPCCleanupRemovesOnlyOwnedRegularRadioformFiles() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("radioform-tmp-cleanup-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let shm = dir.appendingPathComponent("radioform-BuiltInSpeaker")
        let control = dir.appendingPathComponent("radioform-devices.txt")
        let debugLog = dir.appendingPathComponent("radioform-driver-debug.log")
        let otherTxt = dir.appendingPathComponent("radioform-other.txt")
        let unrelated = dir.appendingPathComponent("unrelated.txt")
        let sentinel = dir.appendingPathComponent("sentinel.txt")
        let symlink = dir.appendingPathComponent("radioform-symlink")
        let subdir = dir.appendingPathComponent("radioform-dir")

        try Data("shm".utf8).write(to: shm)
        try Data("devices".utf8).write(to: control)
        try Data("log".utf8).write(to: debugLog)
        try Data("txt".utf8).write(to: otherTxt)
        try Data("unrelated".utf8).write(to: unrelated)
        try Data("sentinel".utf8).write(to: sentinel)
        try fm.createSymbolicLink(at: symlink, withDestinationURL: sentinel)
        try fm.createDirectory(at: subdir, withIntermediateDirectories: true)

        #expect(!TempIPCCleanup.isOwnedIPCFileName("radioform-driver-debug.log"))
        #expect(!TempIPCCleanup.isOwnedIPCFileName("radioform-preset.json"))
        #expect(!TempIPCCleanup.isOwnedIPCFileName("other.txt"))
        #expect(TempIPCCleanup.isOwnedIPCFileName("radioform-devices.txt"))
        #expect(TempIPCCleanup.isOwnedIPCFileName("radioform-BuiltInSpeaker"))

        let removed = TempIPCCleanup.cleanup(directory: dir.path, uid: getuid())
        #expect(Set(removed) == ["radioform-BuiltInSpeaker", "radioform-devices.txt"])
        #expect(!fm.fileExists(atPath: shm.path))
        #expect(!fm.fileExists(atPath: control.path))

        // Symlink target and symlink itself are left alone.
        #expect(fm.fileExists(atPath: sentinel.path))
        let linkType = try #require(try fm.attributesOfItem(atPath: symlink.path)[.type] as? FileAttributeType)
        #expect(linkType == .typeSymbolicLink)
        #expect(fm.fileExists(atPath: debugLog.path))
        #expect(fm.fileExists(atPath: otherTxt.path))
        #expect(fm.fileExists(atPath: unrelated.path))
        var isDir: ObjCBool = false
        #expect(fm.fileExists(atPath: subdir.path, isDirectory: &isDir) && isDir.boolValue)
    }
}
