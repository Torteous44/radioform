import Foundation

/// Shared development path discovery helpers.
/// Finds repository roots by walking upward looking for a marker file instead of relying on
/// hardcoded home-directory paths or brittle relative `..` chains.
public enum PathDiscovery {
    public static let repoMarkerRelativePath = "packages/host/Package.swift"

    /// The directory itself followed by each parent, ending at "/".
    ///
    /// Works on path strings because `URL.deletingLastPathComponent()` never stops at
    /// the root: "/" becomes "/..", then "/../..", and so on.
    static func selfAndAncestors(of url: URL) -> [URL] {
        var path = url.standardizedFileURL.path
        var directories = [URL(fileURLWithPath: path, isDirectory: true)]
        while path != "/" && !path.isEmpty {
            path = (path as NSString).deletingLastPathComponent
            directories.append(URL(fileURLWithPath: path, isDirectory: true))
        }
        return directories
    }

    /// Walk upward from `startingAt` looking for the repository marker.
    public static func findRepoRoot(
        startingAt url: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        return selfAndAncestors(of: url).first { directory in
            fileManager.fileExists(atPath: directory.appendingPathComponent(repoMarkerRelativePath).path)
        }
    }

    /// Repo roots discovered from the executable location, current directory, and explicit env override.
    public static func repoRoots(
        executableURL: URL?,
        cwdDirectory: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> [URL] {
        var roots: [URL] = []
        var seen = Set<String>()

        func add(_ url: URL?) {
            guard let url = url else { return }
            let path = url.standardizedFileURL.path
            if seen.insert(path).inserted {
                roots.append(url.standardizedFileURL)
            }
        }

        if let override = environment["RADIOFORM_ROOT"], !override.isEmpty {
            add(URL(fileURLWithPath: override, isDirectory: true))
        }

        if let executableURL = executableURL {
            add(findRepoRoot(startingAt: executableURL.deletingLastPathComponent(), fileManager: fileManager))
        }

        add(findRepoRoot(startingAt: URL(fileURLWithPath: cwdDirectory, isDirectory: true), fileManager: fileManager))

        return roots
    }

    /// All candidate RadioformHost executable paths, packaged bundle first then dev build layouts.
    public static func hostExecutableCandidates(
        executableURL: URL?,
        cwdDirectory: String,
        architecture: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> [String] {
        var candidates: [String] = []
        var seen = Set<String>()
        func add(_ path: String) {
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            if seen.insert(standardized).inserted {
                candidates.append(standardized)
            }
        }

        // Packaged app: Contents/MacOS/RadioformHost next to Contents/MacOS/RadioformApp
        if let executableDirectory = executableURL?.deletingLastPathComponent() {
            add(executableDirectory.appendingPathComponent("RadioformHost").path)
        }

        var triples: [String] = []
        if let architecture = architecture, !architecture.isEmpty {
            triples.append(architecture)
        }
        for triple in ["arm64-apple-macosx", "x86_64-apple-macosx"] where !triples.contains(triple) {
            triples.append(triple)
        }

        for root in repoRoots(
            executableURL: executableURL,
            cwdDirectory: cwdDirectory,
            environment: environment,
            fileManager: fileManager
        ) {
            let hostPackage = root.appendingPathComponent("packages/host")
            for triple in triples {
                add(hostPackage.appendingPathComponent(".build/\(triple)/release/RadioformHost").path)
                add(hostPackage.appendingPathComponent(".build/\(triple)/debug/RadioformHost").path)
            }
            add(hostPackage.appendingPathComponent(".build/release/RadioformHost").path)
            add(hostPackage.appendingPathComponent(".build/debug/RadioformHost").path)
            add(hostPackage.appendingPathComponent(".build/universal/release/RadioformHost").path)
        }

        return candidates
    }

    public static func findHostExecutable(
        executableURL: URL?,
        cwdDirectory: String,
        architecture: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> String? {
        let candidates = hostExecutableCandidates(
            executableURL: executableURL,
            cwdDirectory: cwdDirectory,
            architecture: architecture,
            environment: environment,
            fileManager: fileManager
        )
        return candidates.first { fileManager.fileExists(atPath: $0) }
    }

    /// Walk upward from each start directory checking a set of relative paths.
    public static func findUpward(
        relativePaths: [String],
        startingAtDirectories: [URL],
        fileManager: FileManager = .default
    ) -> URL? {
        var visited = Set<String>()
        for start in startingAtDirectories {
            for directory in selfAndAncestors(of: start) where visited.insert(directory.path).inserted {
                for relativePath in relativePaths {
                    let candidate = directory.appendingPathComponent(relativePath)
                    if fileManager.fileExists(atPath: candidate.path) {
                        return candidate
                    }
                }
            }
        }
        return nil
    }

    public static func findResourceUpward(
        relativePaths: [String],
        executableURL: URL?,
        cwdDirectory: String,
        fileManager: FileManager = .default
    ) -> URL? {
        var starts: [URL] = [URL(fileURLWithPath: cwdDirectory, isDirectory: true)]
        if let executableURL = executableURL {
            starts.insert(executableURL.deletingLastPathComponent(), at: 0)
        }
        return findUpward(relativePaths: relativePaths, startingAtDirectories: starts, fileManager: fileManager)
    }
}
