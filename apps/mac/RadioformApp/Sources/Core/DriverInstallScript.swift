import Foundation

public enum DriverInstallScriptError: Error, Equatable, LocalizedError {
    case invalidPath(String)
    case invalidSource(String)
    case invalidStagingToken

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let message):
            return message
        case .invalidSource(let message):
            return message
        case .invalidStagingToken:
            return "Invalid driver staging token"
        }
    }
}

/// Pure builders/validators for the privileged driver install command.
/// No code here executes privileged shell or AppleScript; tests inspect the generated source.
public enum DriverInstallScript {
    public static let destinationDirectory = "/Library/Audio/Plug-Ins/HAL"
    public static let driverName = "RadioformDriver.driver"
    public static let driverExecutableRelativePath = "Contents/MacOS/RadioformDriver"

    private static func rejectControlCharacters(_ value: String, context: String) throws {
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                throw DriverInstallScriptError.invalidPath("\(context) contains control characters or newlines")
            }
        }
    }

    /// POSIX shell single-quote a value, rejecting control characters/newlines.
    public static func shellSingleQuoted(_ value: String) throws -> String {
        try rejectControlCharacters(value, context: "Shell argument")
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Quote/escape a value as an AppleScript string literal, rejecting control characters/newlines.
    public static func appleScriptStringLiteral(_ value: String) throws -> String {
        try rejectControlCharacters(value, context: "AppleScript value")
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// Build the single-line shell command executed with administrator privileges:
    /// copy to a random staging path in the HAL directory, fix ownership/permissions,
    /// atomically replace the old bundle (removing stale files), then restart coreaudiod.
    public static func shellCommand(
        source: String,
        destinationDirectory: String = DriverInstallScript.destinationDirectory,
        driverName: String = DriverInstallScript.driverName,
        stagingToken: String
    ) throws -> String {
        guard !stagingToken.isEmpty,
              stagingToken.allSatisfy({ character in
                  character.isASCII && (character.isLetter || character.isNumber || character == "-")
              })
        else {
            throw DriverInstallScriptError.invalidStagingToken
        }
        guard !driverName.isEmpty, !driverName.contains("/"), driverName != ".", driverName != ".." else {
            throw DriverInstallScriptError.invalidPath("Invalid driver bundle name")
        }

        let sourceQuoted = try shellSingleQuoted(source)
        let destinationQuoted = try shellSingleQuoted(destinationDirectory)
        let stagingPath = "\(destinationDirectory)/\(driverName).new-\(stagingToken)"
        let oldPath = "\(destinationDirectory)/\(driverName)"
        let stagingQuoted = try shellSingleQuoted(stagingPath)
        let oldQuoted = try shellSingleQuoted(oldPath)

        let steps: [String] = [
            "set -e",
            "SRC=\(sourceQuoted)",
            "DEST=\(destinationQuoted)",
            "STAGE=\(stagingQuoted)",
            "OLD=\(oldQuoted)",
            "mkdir -p \"$DEST\"",
            "rm -rf \"$STAGE\"",
            "cp -R \"$SRC\" \"$STAGE\"",
            "chown -R root:wheel \"$STAGE\"",
            "chmod -R u=rwX,go=rX \"$STAGE\"",
            "if [ -f \"$STAGE/\(driverExecutableRelativePath)\" ]; then chmod 755 \"$STAGE/\(driverExecutableRelativePath)\"; fi",
            "rm -rf \"$OLD\"",
            "mv \"$STAGE\" \"$OLD\"",
            "killall coreaudiod >/dev/null 2>&1 || true"
        ]
        return steps.joined(separator: "; ")
    }

    /// Build the full AppleScript source passed to osascript.
    public static func privilegedAppleScript(
        source: String,
        destinationDirectory: String = DriverInstallScript.destinationDirectory,
        driverName: String = DriverInstallScript.driverName,
        stagingToken: String
    ) throws -> String {
        let command = try shellCommand(
            source: source,
            destinationDirectory: destinationDirectory,
            driverName: driverName,
            stagingToken: stagingToken
        )
        let literal = try appleScriptStringLiteral(command)
        return "do shell script \(literal) with administrator privileges"
    }

    /// Validate that a driver source bundle is a directory named RadioformDriver.driver
    /// contained inside the app's Resources directory. Returns the symlink-resolved path.
    public static func validateDriverSource(
        _ sourcePath: String,
        resourcesRoot: String?,
        fileManager: FileManager = .default
    ) throws -> String {
        try rejectControlCharacters(sourcePath, context: "Driver source path")
        guard let resourcesRoot = resourcesRoot, !resourcesRoot.isEmpty else {
            throw DriverInstallScriptError.invalidSource("App resources directory could not be located")
        }
        try rejectControlCharacters(resourcesRoot, context: "Resources root path")

        let resolvedSource = URL(fileURLWithPath: sourcePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let resolvedRoot = URL(fileURLWithPath: resourcesRoot)
            .resolvingSymlinksInPath()
            .standardizedFileURL

        guard resolvedSource.lastPathComponent == driverName else {
            throw DriverInstallScriptError.invalidSource("Driver source must be named \(driverName)")
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: resolvedSource.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw DriverInstallScriptError.invalidSource("Driver source is not a directory")
        }

        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        guard resolvedSource.path.hasPrefix(rootPrefix) else {
            throw DriverInstallScriptError.invalidSource("Driver source must be inside app Resources")
        }

        return resolvedSource.path
    }
}
