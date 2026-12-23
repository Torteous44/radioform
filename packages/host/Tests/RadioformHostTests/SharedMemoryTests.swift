import Testing
import Foundation
import Darwin
import CRadioformAudio
@testable import RadioformHostCore

private func fileMode(_ path: String) -> mode_t? {
    var st = stat()
    guard lstat(path, &st) == 0 else { return nil }
    return st.st_mode & 0o777
}

private func directoryEntryNames(_ dir: URL) -> [String] {
    return (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
}

@Suite("SharedMemoryManager security and lifecycle")
struct SharedMemoryTests {
    @Test func createsMode0600FileWithCoreaudiodACL() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        let uid = "Test Device:1/2"
        #expect(manager.createMemory(for: uid))

        let path = temp.paths.sharedMemoryPath(uid: uid)
        #expect(path == temp.dir.appendingPathComponent("shm-Test_Device_1_2").path)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(fileMode(path) == 0o600)

        // ACL grants _coreaudiod read + write data (verified via acl_get_file).
        #expect(rf_file_has_rw_acl_for_user(path, "_coreaudiod") == 1)

        let ring = try #require(manager.ringSnapshot(for: uid))
        #expect(ring.sample_rate == RadioformConfig.sampleRate)
        #expect(ring.sample_rate == 48000)
        #expect(ring.channels == 2)
        #expect(ring.format == UInt32(RF_FORMAT_FLOAT32.rawValue))
        #expect(ring.capacity == UInt32(rf_frames_for_duration(48000, RadioformConfig.durationMs)))
    }

    @Test func replacesOwnedRegularFileAndAppliesMode0600() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        let uid = "ReplaceMe"
        let path = temp.paths.sharedMemoryPath(uid: uid)
        FileManager.default.createFile(atPath: path, contents: Data("stale".utf8), attributes: [.posixPermissions: 0o666])
        #expect(fileMode(path) == 0o666)

        #expect(manager.createMemory(for: uid))
        #expect(fileMode(path) == 0o600)
        #expect(rf_file_has_rw_acl_for_user(path, "_coreaudiod") == 1)
    }

    @Test func refusesSymlinkWithoutTouchingTarget() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        let uid = "Symlinked"
        let path = temp.paths.sharedMemoryPath(uid: uid)
        let victim = temp.dir.appendingPathComponent("victim.txt")
        try Data("do not touch".utf8).write(to: victim)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: victim.path)

        #expect(manager.createMemory(for: uid) == false)
        #expect(manager.entryCount == 0)

        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        #expect(attrs[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(try String(contentsOf: victim, encoding: .utf8) == "do not touch")
    }

    @Test(.disabled("Requires root to create a file owned by another user"))
    func refusesForeignOwnedFile() throws {
        // Not simulatable without root: createMemory relies on lstat st_uid != geteuid().
    }

    @Test func controlFileIsAtomicAndSanitized() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let registry = DeviceRegistry(paths: temp.paths)
        let devices = [
            makeDevice(id: 1, name: "Bad|Name\nLine\r", uid: "uid|1\n"),
            makeDevice(id: 2, name: "Alpha", uid: "AlphaUID")
        ]
        registry.update(devices)

        let controlPath = temp.paths.controlFilePath
        let content = try String(contentsOfFile: controlPath, encoding: .utf8)
        #expect(content == "Bad_NameLine|uid_1\nAlpha|AlphaUID")
        #expect(fileMode(controlPath) == 0o644)
        #expect(directoryEntryNames(temp.dir).filter { $0.contains(".tmp.") }.isEmpty)

        // Rewriting replaces atomically and cleanup of temp file leaves no trace.
        registry.update([makeDevice(id: 2, name: "Beta", uid: "BetaUID")])
        let updated = try String(contentsOfFile: controlPath, encoding: .utf8)
        #expect(updated == "Beta|BetaUID")
        #expect(directoryEntryNames(temp.dir).filter { $0.contains(".tmp.") }.isEmpty)

        #expect(ControlFile.sanitizeName("a|b\nc\rd") == "a_bcd")
        #expect(ControlFile.sanitizeUID("u|v\nw") == "u_vw")
    }

    @Test func retiresMappingUntilRendererObservesNewerGeneration() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        #expect(manager.createMemory(for: "A"))
        #expect(manager.createMemory(for: "B"))

        // First publication (A) is generation 1.
        let first = rf_render_state_begin(manager.renderState)
        #expect(first != nil)
        #expect(first?.pointee.generation == 1)
        #expect(rf_render_state_observed_generation(manager.renderState) == 1)

        // Removing the published ring unlinks its file immediately and retires
        // the mapping, publishing B at generation 2.
        manager.removeMemory(for: "A")
        #expect(!FileManager.default.fileExists(atPath: temp.paths.sharedMemoryPath(uid: "A")))
        #expect(FileManager.default.fileExists(atPath: temp.paths.sharedMemoryPath(uid: "B")))
        #expect(manager.retiredTargetCount == 1)
        #expect(manager.unmappedTargetCount == 0)

        // Renderer has not acknowledged generation 2 yet: must not unmap.
        manager.reclaimRetired()
        #expect(manager.retiredTargetCount == 1)
        #expect(manager.unmappedTargetCount == 0)

        // Next callback observes the new target/generation.
        let second = rf_render_state_begin(manager.renderState)
        #expect(second != nil)
        #expect(second?.pointee.generation == 2)
        #expect(rf_render_state_observed_generation(manager.renderState) == 2)

        manager.reclaimRetired()
        #expect(manager.retiredTargetCount == 0)
        #expect(manager.unmappedTargetCount == 1)
    }

    @Test func forceReclaimsWhenAudioUnitStopped() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        #expect(manager.createMemory(for: "A"))
        #expect(manager.createMemory(for: "B"))

        manager.removeMemory(for: "A")
        #expect(manager.retiredTargetCount == 1)

        manager.reclaimRetired()
        #expect(manager.retiredTargetCount == 1)

        manager.reclaimRetired(force: true)
        #expect(manager.retiredTargetCount == 0)
        #expect(manager.unmappedTargetCount == 1)
    }

    @Test func activeUIDSelectionPublishesNewGeneration() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        #expect(manager.createMemory(for: "A"))
        #expect(manager.createMemory(for: "B"))

        let g1 = rf_render_state_begin(manager.renderState)
        #expect(g1?.pointee.generation == 1)

        manager.setActiveUID("B")
        let g2 = rf_render_state_begin(manager.renderState)
        #expect(g2?.pointee.generation == 2)

        manager.setActiveUID("A")
        let g3 = rf_render_state_begin(manager.renderState)
        #expect(g3?.pointee.generation == 3)
    }

    @Test func cleanupUnlinksAllAndResetsState() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        #expect(manager.createMemory(for: "A"))
        #expect(manager.createMemory(for: "B"))
        let pathA = temp.paths.sharedMemoryPath(uid: "A")
        let pathB = temp.paths.sharedMemoryPath(uid: "B")
        #expect(FileManager.default.fileExists(atPath: pathA))
        #expect(FileManager.default.fileExists(atPath: pathB))

        _ = rf_render_state_begin(manager.renderState)
        manager.cleanup()
        #expect(manager.entryCount == 0)
        #expect(manager.retiredTargetCount == 0)
        #expect(manager.unmappedTargetCount == 2)
        #expect(!FileManager.default.fileExists(atPath: pathA))
        #expect(!FileManager.default.fileExists(atPath: pathB))
    }
}
