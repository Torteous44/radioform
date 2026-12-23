import Foundation

/// Proxy device UID convention shared with the HAL driver:
/// proxy UID = "<physicalUID>-radioform".
enum ProxyUID {
    static let suffix = "-radioform"

    static func proxyUID(forPhysicalUID physicalUID: String) -> String {
        return physicalUID + suffix
    }

    static func isProxyUID(_ uid: String) -> Bool {
        return uid.hasSuffix(suffix) && uid.count > suffix.count
    }

    static func physicalUID(fromProxyUID uid: String) -> String? {
        guard isProxyUID(uid) else { return nil }
        return String(uid.dropLast(suffix.count))
    }
}
