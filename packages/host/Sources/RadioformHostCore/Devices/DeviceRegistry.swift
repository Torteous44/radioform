import Foundation

final class DeviceRegistry {
    private(set) var devices: [PhysicalDevice] = []
    let paths: HostPaths

    init(paths: HostPaths = .default) {
        self.paths = paths
    }

    func update(_ newDevices: [PhysicalDevice]) {
        devices = newDevices
        writeControlFile()
    }

    func find(uid: String) -> PhysicalDevice? {
        return devices.first { $0.uid == uid }
    }

    func writeControlFile() {
        let content = ControlFile.content(for: devices)
        if !ControlFile.writeAtomic(path: paths.controlFilePath, content: content) {
            print("[Registry] Failed to write control file \(paths.controlFilePath)")
        }
    }
}
