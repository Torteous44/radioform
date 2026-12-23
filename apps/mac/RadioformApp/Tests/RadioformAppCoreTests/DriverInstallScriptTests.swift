import Testing
import Foundation
@testable import RadioformAppCore

@Suite("Driver install script")
struct DriverInstallScriptTests {
    @Test func shellSingleQuotingHandlesMetacharacters() throws {
        #expect(try DriverInstallScript.shellSingleQuoted("plain path") == "'plain path'")
        #expect(try DriverInstallScript.shellSingleQuoted("a'b") == "'a'\\''b'")
        #expect(try DriverInstallScript.shellSingleQuoted("$(touch /tmp/pwned)") == "'$(touch /tmp/pwned)'")
        #expect(try DriverInstallScript.shellSingleQuoted("`touch /tmp/pwned`") == "'`touch /tmp/pwned`'")
        #expect(try DriverInstallScript.shellSingleQuoted("back\\slash") == "'back\\slash'")
        #expect(try DriverInstallScript.shellSingleQuoted("double \" quote") == "'double \" quote'")
        #expect(try DriverInstallScript.shellSingleQuoted("héllo 日本") == "'héllo 日本'")
    }

    @Test func shellAndAppleScriptRejectControlCharacters() {
        for bad in ["line\nbreak", "carriage\rreturn", "tab\tchar", "null\0char", "delete\u{7F}"] {
            #expect(throws: DriverInstallScriptError.self) {
                _ = try DriverInstallScript.shellSingleQuoted(bad)
            }
            #expect(throws: DriverInstallScriptError.self) {
                _ = try DriverInstallScript.appleScriptStringLiteral(bad)
            }
        }
    }

    @Test func appleScriptLiteralEscapesBackslashAndQuote() throws {
        let literal = try DriverInstallScript.appleScriptStringLiteral("a\"b\\c")
        #expect(literal == "\"a\\\"b\\\\c\"")
    }

    @Test func generatedPrivilegedScriptIsSingleLineAndSafelyQuoted() throws {
        let nastySource = "/tmp/weird ' \" \\ $(touch /tmp/pwned) `id` path/RadioformDriver.driver"
        let script = try DriverInstallScript.privilegedAppleScript(
            source: nastySource,
            stagingToken: "abc123"
        )
        let command = try DriverInstallScript.shellCommand(
            source: nastySource,
            stagingToken: "abc123"
        )

        #expect(!script.contains("\n"))
        #expect(script.hasPrefix("do shell script \""))
        #expect(script.hasSuffix("\" with administrator privileges"))

        // Ensure every double quote inside the AppleScript string literal is escaped.
        let prefix = "do shell script "
        let suffix = " with administrator privileges"
        let start = script.index(script.startIndex, offsetBy: prefix.count)
        let end = script.index(script.endIndex, offsetBy: -suffix.count)
        let literal = String(script[start..<end])
        #expect(literal.hasPrefix("\""))
        #expect(literal.hasSuffix("\""))

        var unescaped = ""
        let chars = Array(literal.dropFirst().dropLast())
        var index = 0
        while index < chars.count {
            let ch = chars[index]
            if ch == "\\" {
                #expect(index + 1 < chars.count)
                guard index + 1 < chars.count else { break }
                let next = chars[index + 1]
                #expect(next == "\\" || next == "\"")
                unescaped.append(next)
                index += 2
            } else {
                #expect(ch != "\"", "Unescaped quote in AppleScript literal")
                #expect(ch != "\n" && ch != "\r")
                unescaped.append(ch)
                index += 1
            }
        }
        #expect(unescaped == command)

        // Shell-quoted source appears verbatim, so shell metacharacters stay inside single quotes.
        let sourceQuoted = try DriverInstallScript.shellSingleQuoted(nastySource)
        #expect(command.contains(sourceQuoted))
        let simpleInjection = "/tmp/$(touch /tmp/pwned) `id`/RadioformDriver.driver"
        let injectionCommand = try DriverInstallScript.shellCommand(
            source: simpleInjection,
            stagingToken: "abc123"
        )
        #expect(injectionCommand.contains("'/tmp/$(touch /tmp/pwned) `id`/RadioformDriver.driver'"))
        #expect(command.contains("RadioformDriver.driver.new-abc123"))
        #expect(command.contains("chown -R root:wheel \"$STAGE\""))
        #expect(command.contains("chmod -R u=rwX,go=rX \"$STAGE\""))
        #expect(command.contains("rm -rf \"$OLD\""))
        #expect(command.contains("mv \"$STAGE\" \"$OLD\""))
        #expect(command.contains("killall coreaudiod"))
    }

    @Test func invalidStagingTokenRejected() {
        for token in ["", "abc;rm -rf /", "a/b", "a b", "token\nnext", "token$(id)"] {
            #expect(throws: DriverInstallScriptError.invalidStagingToken) {
                _ = try DriverInstallScript.privilegedAppleScript(
                    source: "/tmp/RadioformDriver.driver",
                    stagingToken: token
                )
            }
        }
    }

    @Test func driverSourceValidationRequiresDirectoryInsideResources() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("radioform-driver-test-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let resources = root.appendingPathComponent("Resources")
        let valid = resources.appendingPathComponent("RadioformDriver.driver")
        try fm.createDirectory(at: valid, withIntermediateDirectories: true)

        let resolved = try DriverInstallScript.validateDriverSource(valid.path, resourcesRoot: resources.path)
        #expect(resolved == valid.resolvingSymlinksInPath().standardizedFileURL.path)

        // Outside Resources is rejected even with the right name.
        let outside = root.appendingPathComponent("RadioformDriver.driver")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        #expect(throws: DriverInstallScriptError.self) {
            _ = try DriverInstallScript.validateDriverSource(outside.path, resourcesRoot: resources.path)
        }

        // Wrong name inside Resources is rejected.
        let wrongName = resources.appendingPathComponent("Other.driver")
        try fm.createDirectory(at: wrongName, withIntermediateDirectories: true)
        #expect(throws: DriverInstallScriptError.self) {
            _ = try DriverInstallScript.validateDriverSource(wrongName.path, resourcesRoot: resources.path)
        }

        // A regular file named RadioformDriver.driver is rejected.
        let file = root.appendingPathComponent("file/RadioformDriver.driver")
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: file.path, contents: Data())
        #expect(throws: DriverInstallScriptError.self) {
            _ = try DriverInstallScript.validateDriverSource(file.path, resourcesRoot: root.path)
        }

        // Missing resources root is rejected.
        #expect(throws: DriverInstallScriptError.self) {
            _ = try DriverInstallScript.validateDriverSource(valid.path, resourcesRoot: nil)
        }

        // Newline in path is rejected.
        #expect(throws: DriverInstallScriptError.self) {
            _ = try DriverInstallScript.validateDriverSource(valid.path + "\n", resourcesRoot: resources.path)
        }
    }

    /// Header, driver Info.plist and app must name the same protocol: if they drift, the app
    /// either never starts the host or starts it against a driver that drops all audio.
    @Test func protocolVersionMatchesTheDriverSources() throws {
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repo.deleteLastPathComponent() }
        let driver = repo.appendingPathComponent("packages/driver")

        let header = try String(contentsOf: driver.appendingPathComponent("include/RFSharedAudio.h"), encoding: .utf8)
        #expect(header.contains("#define RF_AUDIO_PROTOCOL_VERSION \(DriverBundle.requiredProtocolVersion)u\n"))

        let plistData = try Data(contentsOf: driver.appendingPathComponent("Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        #expect(plist?["RadioformProtocolVersion"] as? String == DriverBundle.requiredProtocolVersion)
    }

    @Test(arguments: [nil, "0x00020000", DriverBundle.requiredProtocolVersion])
    func onlyDriversWithTheCurrentProtocolAreCompatible(declared: String?) throws {
        let fm = FileManager.default
        let driver = fm.temporaryDirectory.appendingPathComponent("radioform-protocol-\(UUID().uuidString).driver")
        let contents = driver.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: driver) }

        var plist = ["CFBundleShortVersionString": "2.1.1"]
        plist["RadioformProtocolVersion"] = declared
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))

        #expect(DriverBundle.isCompatible(atDriverBundlePath: driver.path)
            == (declared == DriverBundle.requiredProtocolVersion))
    }

    @Test func driverBundleInspectionReadsVersionAndIntegrity() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("radioform-bundle-test-\(UUID().uuidString)")
        let driver = root.appendingPathComponent("RadioformDriver.driver")
        let contents = driver.appendingPathComponent("Contents")
        let macos = contents.appendingPathComponent("MacOS")
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let plist: [String: Any] = ["CFBundleShortVersionString": "2.3.4"]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))

        let executable = macos.appendingPathComponent("RadioformDriver")
        fm.createFile(atPath: executable.path, contents: Data([0x01]))
        #expect(!DriverBundle.isIntact(atDriverBundlePath: driver.path))

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        #expect(DriverBundle.isIntact(atDriverBundlePath: driver.path))
        #expect(DriverBundle.version(atDriverBundlePath: driver.path) == "2.3.4")
    }
}
