import Foundation

/// A semver-ish parsed version supporting numeric components, missing components as zero,
/// prerelease identifiers, and ignored build metadata.
public struct SemanticVersion: Comparable, Equatable, Sendable, CustomStringConvertible {
    public let components: [Int]
    /// nil means a normal release (newer than any prerelease of the same core version).
    public let prerelease: [String]?

    public init?(_ raw: String) {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("v") || value.hasPrefix("V") {
            value.removeFirst()
        }
        guard !value.isEmpty else { return nil }

        if let plus = value.firstIndex(of: "+") {
            value = String(value[..<plus])
        }

        var prereleaseValue: String?
        if let dash = value.firstIndex(of: "-") {
            let pre = String(value[value.index(after: dash)...])
            guard !pre.isEmpty else { return nil }
            prereleaseValue = pre
            value = String(value[..<dash])
        }

        guard !value.isEmpty else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var parsedComponents: [Int] = []
        for part in parts {
            guard !part.isEmpty, let number = Int(part), number >= 0 else { return nil }
            parsedComponents.append(number)
        }
        self.components = parsedComponents

        if let prereleaseValue = prereleaseValue {
            let identifiers = prereleaseValue
                .split(separator: ".", omittingEmptySubsequences: false)
                .map(String.init)
            guard !identifiers.contains(where: { $0.isEmpty }) else { return nil }
            self.prerelease = identifiers
        } else {
            self.prerelease = nil
        }
    }

    public var description: String {
        let core = components.map(String.init).joined(separator: ".")
        if let prerelease = prerelease {
            return core + "-" + prerelease.joined(separator: ".")
        }
        return core
    }

    private static func compareNumericStrings(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let l = String(lhs.drop(while: { $0 == "0" }))
        let r = String(rhs.drop(while: { $0 == "0" }))
        let lNorm = l.isEmpty ? "0" : l
        let rNorm = r.isEmpty ? "0" : r
        if lNorm.count != rNorm.count {
            return lNorm.count < rNorm.count ? .orderedAscending : .orderedDescending
        }
        if lNorm == rNorm { return .orderedSame }
        return lNorm < rNorm ? .orderedAscending : .orderedDescending
    }

    private static func isNumericIdentifier(_ identifier: String) -> Bool {
        return !identifier.isEmpty && identifier.allSatisfy { $0.isNumber && $0.isASCII }
    }

    private static func comparePrereleaseIdentifiers(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsNumeric = isNumericIdentifier(lhs)
        let rhsNumeric = isNumericIdentifier(rhs)
        if lhsNumeric && rhsNumeric {
            return compareNumericStrings(lhs, rhs)
        }
        if lhsNumeric != rhsNumeric {
            // Numeric identifiers always have lower precedence than non-numeric identifiers.
            return lhsNumeric ? .orderedAscending : .orderedDescending
        }
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }

    /// Compare two versions, treating missing numeric components as zero.
    public static func compare(_ lhs: SemanticVersion, _ rhs: SemanticVersion) -> ComparisonResult {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let l = index < lhs.components.count ? lhs.components[index] : 0
            let r = index < rhs.components.count ? rhs.components[index] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return .orderedSame
        case (nil, _):
            return .orderedDescending // release > prerelease
        case (_, nil):
            return .orderedAscending // prerelease < release
        case let (.some(lhsPre), .some(rhsPre)):
            let preCount = max(lhsPre.count, rhsPre.count)
            for index in 0..<preCount {
                guard index < lhsPre.count else { return .orderedAscending }
                guard index < rhsPre.count else { return .orderedDescending }
                let result = comparePrereleaseIdentifiers(lhsPre[index], rhsPre[index])
                if result != .orderedSame { return result }
            }
            return .orderedSame
        }
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        return compare(lhs, rhs) == .orderedAscending
    }

    public static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        return compare(lhs, rhs) == .orderedSame
    }
}

/// Manages version reading and comparison across Radioform components
public struct VersionManager {

    // MARK: - Driver Versions

    /// Get installed driver version from /Library/Audio/Plug-Ins/HAL/
    public static func installedDriverVersion() -> String? {
        return DriverBundle.version(atDriverBundlePath: DriverBundle.installedBundlePath)
    }

    /// Get bundled driver version (from app resources or dev build location)
    public static func bundledDriverVersion() -> String? {
        guard let driverPath = findBundledDriver() else {
            return nil
        }
        return DriverBundle.version(atDriverBundlePath: driverPath)
    }

    // MARK: - Driver Status

    /// Check if driver is installed at system level
    public static func isDriverInstalled() -> Bool {
        return FileManager.default.fileExists(atPath: DriverBundle.installedBundlePath)
    }

    /// True when a driver is installed that cannot work with this app's host.
    /// Starting the host then would route system sound into a driver that drops it.
    public static func installedDriverIsIncompatible() -> Bool {
        return isDriverInstalled()
            && !DriverBundle.isCompatible(atDriverBundlePath: DriverBundle.installedBundlePath)
    }

    /// Check if driver needs update (incompatible, or bundled version > installed version)
    public static func driverNeedsUpdate() -> Bool {
        guard isDriverInstalled() else {
            return false
        }

        guard let bundledVersion = bundledDriverVersion(),
              let bundled = SemanticVersion(bundledVersion)
        else {
            print("⚠️ VersionManager: unable to read/parse bundled driver version; skipping update check")
            return false
        }

        if installedDriverIsIncompatible() {
            return true
        }

        guard let installedVersion = installedDriverVersion() else {
            print("⚠️ VersionManager: installed driver version is unreadable; treating as needing update")
            return true
        }
        guard let installed = SemanticVersion(installedVersion) else {
            print("⚠️ VersionManager: installed driver version '\(installedVersion)' is not comparable; treating as needing update")
            return true
        }

        return installed < bundled
    }

    // MARK: - Version Comparison

    /// Compare two semantic versions.
    /// - Returns: true if v1 < v2, false otherwise (including unreadable versions, which are logged).
    public static func isVersionOlder(_ v1: String, than v2: String) -> Bool {
        guard let lhs = SemanticVersion(v1), let rhs = SemanticVersion(v2) else {
            print("⚠️ VersionManager: unreadable version comparison '\(v1)' vs '\(v2)'")
            return false
        }
        return lhs < rhs
    }

    /// Semantic equality (missing components = 0, prerelease/build handled).
    public static func versionsAreEqual(_ v1: String, _ v2: String) -> Bool {
        guard let lhs = SemanticVersion(v1), let rhs = SemanticVersion(v2) else {
            return false
        }
        return lhs == rhs
    }

    // MARK: - Bundle Discovery

    /// Find bundled driver in app resources or a repository checkout.
    public static func findBundledDriver() -> String? {
        let fm = FileManager.default

        if let bundlePath = Bundle.main.resourcePath {
            let driverPath = "\(bundlePath)/\(DriverBundle.driverName)"
            if fm.fileExists(atPath: driverPath) {
                return driverPath
            }
        }

        if let resourcePath = Bundle.main.path(forResource: "RadioformDriver", ofType: "driver") {
            return resourcePath
        }

        if let url = PathDiscovery.findResourceUpward(
            relativePaths: ["packages/driver/build/\(DriverBundle.driverName)"],
            executableURL: Bundle.main.executableURL,
            cwdDirectory: FileManager.default.currentDirectoryPath
        ) {
            return url.path
        }

        return nil
    }
}
