import Foundation

/// Inspection helpers for a RadioformDriver.driver bundle (bundled or installed).
public enum DriverBundle {
    public static let driverName = "RadioformDriver.driver"
    public static let installDirectory = "/Library/Audio/Plug-Ins/HAL"

    /// Shared-memory protocol spoken by the host shipped with this app. A driver built for
    /// another protocol refuses the host's audio buffers.
    public static let requiredProtocolVersion = "0x00030000"

    public static var installedBundlePath: String {
        return "\(installDirectory)/\(driverName)"
    }

    /// Read CFBundleShortVersionString from a driver bundle.
    public static func version(atDriverBundlePath path: String) -> String? {
        return infoString("CFBundleShortVersionString", atDriverBundlePath: path)
    }

    /// True when the driver can exchange audio with this app's host. Drivers released
    /// before the protocol was recorded in Info.plist are not compatible.
    public static func isCompatible(atDriverBundlePath path: String) -> Bool {
        return infoString("RadioformProtocolVersion", atDriverBundlePath: path) == requiredProtocolVersion
    }

    private static func infoString(_ key: String, atDriverBundlePath path: String) -> String? {
        guard let plistData = FileManager.default.contents(atPath: "\(path)/Contents/Info.plist"),
              let plist = try? PropertyListSerialization.propertyList(
                from: plistData,
                options: [],
                format: nil
              ) as? [String: Any],
              let value = plist[key] as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return value
    }

    /// Basic structural integrity check for an installed driver bundle.
    public static func isIntact(atDriverBundlePath path: String) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        guard fm.fileExists(atPath: "\(path)/Contents/Info.plist") else { return false }

        let executablePath = "\(path)/Contents/MacOS/RadioformDriver"
        var executableIsDirectory: ObjCBool = false
        guard fm.fileExists(atPath: executablePath, isDirectory: &executableIsDirectory),
              !executableIsDirectory.boolValue,
              fm.isExecutableFile(atPath: executablePath)
        else {
            return false
        }
        return true
    }
}
