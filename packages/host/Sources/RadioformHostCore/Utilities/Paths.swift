import Foundation
import CRadioformAudio

#if canImport(Darwin)
import Darwin
#endif

struct HostPaths: Equatable {
    var shmDirectory: String
    var shmPrefix: String
    var controlFilePath: String
    var presetFilePath: String

    static let `default` = HostPaths()

    init(
        shmDirectory: String = "/tmp",
        shmPrefix: String = "radioform-",
        controlFilePath: String = "/tmp/radioform-devices.txt",
        presetFilePath: String = PathManager.presetFilePath.path
    ) {
        self.shmDirectory = shmDirectory
        self.shmPrefix = shmPrefix
        self.controlFilePath = controlFilePath
        self.presetFilePath = presetFilePath
    }

    func sharedMemoryPath(uid: String) -> String {
        let safeUID = HostPaths.sanitizeUID(uid)
        let directory = shmDirectory.hasSuffix("/") ? String(shmDirectory.dropLast()) : shmDirectory
        return directory + "/" + shmPrefix + safeUID
    }

    static func sanitizeUID(_ uid: String) -> String {
        return uid
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }
}
