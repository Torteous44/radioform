import SwiftUI
import Foundation
import Darwin
import AppKit
import Sparkle
import RadioformAppCore

// Main entry point - AppKit-based app with SwiftUI views
@main
class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    // NSApplication.delegate is weak; keep the delegate alive for the app's lifetime.
    static var retainedDelegate: AppDelegate?

    var statusItem: NSStatusItem?
    var popover: NSPopover?
    var hostProcess: Process?
    var eventMonitor: EventMonitor?
    var onboardingCoordinator: OnboardingCoordinator?
    var updaterController: SPUStandardUpdaterController?
    var driverUpdateWindow: DriverUpdateWindow?

    private var didAcquireSingleInstance = false
    private var singleInstanceLockFD: Int32 = -1
    private var terminationInProgress = false
    private var hasRepliedToTerminate = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard enforceSingleInstance() else {
            NSApp.terminate(nil)
            return
        }

        // Initialize Sparkle updater
        initializeUpdater()

        // Check if onboarding is needed
        if !OnboardingState.hasCompleted() {
            // Will switch to .regular in showOnboarding()
            showOnboarding()
            return
        }

        // Onboarding complete - run as menu bar app only
        NSApp.setActivationPolicy(.accessory)

        // Check for driver version mismatch (lazy update)
        checkDriverVersionMismatch()

        // Launch audio host if not already running
        launchHostIfNeeded()

        // Set up menu bar UI
        setupMenuBar()
    }

    private func enforceSingleInstance() -> Bool {
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != getpid() }
            if let existing = others.first {
                existing.activate(options: [.activateAllWindows])
                print("Another Radioform instance is already running (pid \(existing.processIdentifier))")
                return false
            }
        }

        let support = PresetPaths.applicationSupportDirectory()
        try? FileManager.default.createDirectory(
            at: support,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let lockURL = support.appendingPathComponent("app.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            print("WARNING: Could not open single-instance lock: \(String(cString: strerror(errno)))")
            didAcquireSingleInstance = true
            return true
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            print("Another Radioform instance holds the single-instance lock")
            return false
        }
        _ = ftruncate(fd, 0)
        let pidText = "\(getpid())\n"
        _ = pidText.withCString { write(fd, $0, strlen($0)) }
        singleInstanceLockFD = fd
        didAcquireSingleInstance = true
        return true
    }

    func initializeUpdater() {
        // Initialize Sparkle with standard user driver
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        print("✓ Sparkle updater initialized")

        // Trigger a background check on launch so updates are offered immediately
        updaterController?.updater.checkForUpdatesInBackground()
    }

    func checkDriverVersionMismatch() {
        // Only check if driver is already installed
        guard VersionManager.isDriverInstalled() else {
            print("Driver not installed - skipping version check")
            return
        }

        // Check for version mismatch
        if VersionManager.driverNeedsUpdate() {
            let installedVersion = VersionManager.installedDriverVersion() ?? "unknown"
            let bundledVersion = VersionManager.bundledDriverVersion() ?? "unknown"

            print("Driver version mismatch detected:")
            print("  Installed: \(installedVersion)")
            print("  Bundled: \(bundledVersion)")

            // Only skip if this exact bundled version was previously updated successfully.
            // "Later" and failures are not recorded, so the prompt returns next launch.
            // An incompatible driver keeps the EQ off, so always offer that update.
            if VersionManager.installedDriverIsIncompatible()
                || OnboardingState.lastDriverVersionCheck() != bundledVersion {
                showDriverUpdatePrompt(
                    currentVersion: installedVersion,
                    newVersion: bundledVersion
                )
            } else {
                print("Already updated to version \(bundledVersion), skipping prompt")
            }
        } else {
            print("✓ Driver version is up to date")
        }
    }

    func showDriverUpdatePrompt(currentVersion: String, newVersion: String) {
        // Close existing window if any
        driverUpdateWindow?.close()

        // Create and show driver update window
        driverUpdateWindow = DriverUpdateWindow(
            currentVersion: currentVersion,
            newVersion: newVersion,
            isRequired: VersionManager.installedDriverIsIncompatible(),
            onUpdate: { [weak self] in
                self?.performDriverUpdate()
            },
            onDismiss: { [weak self] in
                self?.driverUpdateWindow?.close()
                self?.driverUpdateWindow = nil
            }
        )

        driverUpdateWindow?.center()
        driverUpdateWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func performDriverUpdate() {
        // Close the update window
        driverUpdateWindow?.close()
        driverUpdateWindow = nil

        let installer = DriverInstaller()

        Task { @MainActor in
            do {
                try await installer.installDriver()

                let installed = VersionManager.installedDriverVersion()
                let bundled = VersionManager.bundledDriverVersion()
                if let bundled = bundled,
                   let installed = installed,
                   VersionManager.versionsAreEqual(installed, bundled) {
                    OnboardingState.updateLastDriverVersionCheck(bundled)
                }
                print("✓ Driver updated successfully")
                launchHostIfNeeded()

                let alert = NSAlert()
                alert.messageText = "Driver Updated"
                alert.informativeText = "The Radioform audio driver has been updated to version \(bundled ?? "unknown")."
                alert.alertStyle = .informational
                alert.addButton(withTitle: "OK")
                alert.runModal()
            } catch {
                print("Driver update failed: \(error)")
                let alert = NSAlert()
                alert.messageText = "Update Failed"
                alert.informativeText = "Failed to update driver: \(error.localizedDescription)"
                alert.alertStyle = .critical
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    func showOnboarding() {
        // Switch to regular activation policy to show window properly
        NSApp.setActivationPolicy(.regular)

        // Create and show onboarding
        onboardingCoordinator = OnboardingCoordinator()
        onboardingCoordinator?.show(onComplete: { [weak self] in
            guard let self = self else { return }
            print("Onboarding completion callback called")
            // Run the version check after onboarding in case a driver was installed there.
            self.checkDriverVersionMismatch()
            self.launchHostIfNeeded()
            self.setupMenuBar()
            self.onboardingCoordinator = nil
            print("Host and menu bar setup complete")
        })

        print("Showing onboarding")
    }

    func setupMenuBar() {
        print("setupMenuBar() called")

        // Guard against duplicate status items
        guard statusItem == nil else {
            print("Menu bar already configured")
            return
        }

        // Hide from Dock (menu bar only)
        NSApp.setActivationPolicy(.accessory)
        print("Activation policy set to .accessory")

        // Create status bar item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        print("Status bar item created: \(statusItem != nil)")

        if let button = statusItem?.button {
            // Load logo SVG and set as template for light/dark mode adaptation
            if let logoImage = loadLogoImage() {
                logoImage.isTemplate = true // Makes it adapt to light/dark mode
                button.image = logoImage
            } else {
                // Fallback to system icon if logo fails to load
                button.image = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Radioform")
            }
            button.action = #selector(togglePopover)
            button.target = self
            print("Status bar button configured with waveform icon")
        } else {
            print("ERROR: Could not get status bar button!")
        }

        // Create popover with menu content
        let newPopover = NSPopover()
        newPopover.behavior = .transient
        newPopover.animates = false
        newPopover.delegate = self
        newPopover.contentViewController = NSHostingController(rootView: MenuBarView())
        popover = newPopover

        // Set up event monitor to dismiss popover when clicking outside
        eventMonitor = EventMonitor(mask: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let popover = self?.popover, popover.isShown {
                self?.popover?.performClose(event)
            }
        }
        print("Menu bar setup complete - icon should be visible")
    }

    func popoverDidClose(_ notification: Notification) {
        eventMonitor?.stop()
    }

    // MARK: - Termination / host shutdown

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard didAcquireSingleInstance else {
            return .terminateNow
        }
        if hasRepliedToTerminate {
            return .terminateNow
        }
        if terminationInProgress {
            return .terminateLater
        }
        terminationInProgress = true

        // Persist the latest slider value synchronously before shutting down.
        PresetManager.shared.flushPendingAudioApply()
        eventMonitor?.stop()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performShutdownAndReply()
        }
        return .terminateLater
    }

    /// Off-main shutdown: SIGTERM verified hosts, wait up to 3s, then SIGKILL;
    /// clean only own IPC files; reply to AppKit when done.
    private func performShutdownAndReply() {
        let expectedPaths = expectedHostPaths()
        var pids = Set(discoverHostPIDs(expectedPaths: expectedPaths))

        if let tracked = hostProcess, tracked.isRunning {
            let pid = tracked.processIdentifier
            if pid != getpid(), processMatchesExpectedHost(pid: pid, expectedPaths: expectedPaths) {
                pids.insert(pid)
            }
        }

        if !pids.isEmpty {
            appendAppLog("Sending SIGTERM to RadioformHost pid(s): \(pids.sorted())")
            for pid in pids {
                kill(pid, SIGTERM)
            }

            let deadline = Date().addingTimeInterval(3.0)
            var remaining = Array(pids)
            while !remaining.isEmpty && Date() < deadline {
                remaining = remaining.filter { isPIDAlive($0) }
                if !remaining.isEmpty {
                    usleep(50_000)
                }
            }

            for pid in remaining {
                appendAppLog("Host pid \(pid) still alive after 3s, sending SIGKILL")
                kill(pid, SIGKILL)
            }
        } else {
            appendAppLog("No running RadioformHost processes found")
        }

        let removed = TempIPCCleanup.cleanup()
        if !removed.isEmpty {
            appendAppLog("Removed owned temp IPC files: \(removed.sorted())")
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                NSApp.reply(toApplicationShouldTerminate: true)
                return
            }
            self.hasRepliedToTerminate = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard didAcquireSingleInstance else { return }
        eventMonitor?.stop()
        appendAppLog("=== applicationWillTerminate CALLED ===")
        PresetManager.shared.flushPendingAudioApply()
        if singleInstanceLockFD >= 0 {
            close(singleInstanceLockFD)
            singleInstanceLockFD = -1
        }
        appendAppLog("=== applicationWillTerminate COMPLETE ===")
    }

    private func appendAppLog(_ message: String) {
        let logsDir = PresetPaths.logsDirectory()
        try? FileManager.default.createDirectory(
            at: logsDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let logURL = logsDir.appendingPathComponent("app.log")
        let line = "[\(Date())] \(message)\n"
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logURL.path),
               let handle = try? FileHandle(forWritingTo: logURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: logURL)
            }
        }
        print(message)
    }

    private func expectedHostPaths() -> [String] {
        return PathDiscovery.hostExecutableCandidates(
            executableURL: Bundle.main.executableURL,
            cwdDirectory: FileManager.default.currentDirectoryPath,
            architecture: getArchitecture()
        )
    }

    private func executablePath(forPID pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    private func processMatchesExpectedHost(pid: Int32, expectedPaths: [String]) -> Bool {
        guard pid > 0, pid != getpid() else { return false }
        let process = RunningProcess(
            pid: pid,
            name: HostProcessMatcher.processName,
            executablePath: executablePath(forPID: pid)
        )
        return HostProcessMatcher.matches(
            process: process,
            expectedExecutablePaths: expectedPaths,
            ownPID: getpid()
        )
    }

    /// Find RadioformHost processes using exact process-name matching plus executable-path verification.
    private func discoverHostPIDs(expectedPaths: [String]) -> [Int32] {
        let result = runSubprocess(executable: "/usr/bin/pgrep", arguments: ["-x", HostProcessMatcher.processName])
        guard result.status == 0 else { return [] }

        let pids = HostProcessMatcher.parsePGRepOutput(result.stdout)
        var processes: [RunningProcess] = []
        for pid in pids where pid != getpid() {
            processes.append(
                RunningProcess(
                    pid: pid,
                    name: HostProcessMatcher.processName,
                    executablePath: executablePath(forPID: pid)
                )
            )
        }
        return HostProcessMatcher.matchingPIDs(
            processes: processes,
            expectedExecutablePaths: expectedPaths,
            ownPID: getpid()
        )
    }

    private func runSubprocess(executable: String, arguments: [String]) -> (status: Int32, stdout: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
        } catch {
            print("Failed to run \(executable): \(error)")
            return (-1, "")
        }

        // Drain output before waiting for exit to avoid pipe deadlocks.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    private func isPIDAlive(_ pid: Int32) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    func launchHostIfNeeded() {
        // The host makes the Radioform device the default output. With a driver that rejects
        // its buffers that would silence the Mac, so leave audio alone until it is updated.
        guard !VersionManager.installedDriverIsIncompatible() else {
            print("Installed driver is incompatible with this version; host starts after the driver update")
            return
        }

        let expectedPaths = expectedHostPaths()
        let existingPIDs = discoverHostPIDs(expectedPaths: expectedPaths)

        if existingPIDs.isEmpty {
            print("Launching RadioformHost...")
            startHost(expectedPaths: expectedPaths)
        } else {
            print("RadioformHost already running (PID: \(existingPIDs.map(String.init).joined(separator: ", ")))")
        }
    }

    func startHost(expectedPaths: [String]? = nil) {
        let candidates = expectedPaths ?? expectedHostPaths()
        let fileManager = FileManager.default

        guard let hostPath = candidates.first(where: { fileManager.fileExists(atPath: $0) }) else {
            print("ERROR: Could not find RadioformHost executable")
            print("Searched in:")
            for path in candidates {
                print("  - \(path)")
            }
            showAlert("Radioform Host Not Found", "Please build the host first:\ncd packages/host && swift build -c release")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: hostPath)
        process.arguments = []

        // Redirect host stdout/stderr to ~/Library/Logs/Radioform/host.log (never an unread Pipe).
        var logHandle: FileHandle?
        do {
            let logURL = try HostLogFile.prepare()
            let handle = try FileHandle(forWritingTo: logURL)
            handle.seekToEndOfFile()
            process.standardOutput = handle
            process.standardError = handle
            logHandle = handle
        } catch {
            print("WARNING: Failed to prepare host log file, discarding host output: \(error)")
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }

        process.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                guard let self = self else { return }
                print("RadioformHost terminated (status: \(finished.terminationStatus), reason: \(finished.terminationReason.rawValue))")
                if !self.terminationInProgress {
                    NSApp.terminate(nil)
                }
            }
        }

        hostProcess = process
        do {
            try process.run()
            try? logHandle?.close()
            print("Started RadioformHost at: \(hostPath)")
        } catch {
            try? logHandle?.close()
            hostProcess = nil
            print("Failed to launch host: \(error)")
            showAlert("Failed to Launch Host", error.localizedDescription)
        }
    }

    func getArchitecture() -> String? {
        var size = 0
        guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else {
            print("WARNING: sysctlbyname(hw.machine) size query failed: \(String(cString: strerror(errno)))")
            return nil
        }
        var machine = [CChar](repeating: 0, count: size + 1)
        guard sysctlbyname("hw.machine", &machine, &size, nil, 0) == 0 else {
            print("WARNING: sysctlbyname(hw.machine) query failed: \(String(cString: strerror(errno)))")
            return nil
        }
        let arch = String(cString: machine)

        // Map to SwiftPM architecture names
        if arch.contains("arm64") {
            return "arm64-apple-macosx"
        } else if arch.contains("x86_64") {
            return "x86_64-apple-macosx"
        }
        return nil
    }

    func loadLogoImage() -> NSImage? {
        let fileManager = FileManager.default
        var logoURL: URL?

        // PRIORITY 1: Try using Bundle's resource API (works across bundle structures)
        if let resourceBundleURL = Bundle.main.url(forResource: "RadioformApp_RadioformApp", withExtension: "bundle"),
           let resourceBundle = Bundle(url: resourceBundleURL),
           let logoPath = resourceBundle.url(forResource: "icons/radioform-menu", withExtension: "svg") {
            logoURL = logoPath
        }

        // PRIORITY 2: Try SwiftPM resource bundle (development builds)
        if logoURL == nil, let executableURL = Bundle.main.executableURL {
            let bundleName = "RadioformApp_RadioformApp.bundle"
            let resourceBundleURL = executableURL
                .deletingLastPathComponent()
                .appendingPathComponent(bundleName)
                .appendingPathComponent("Resources/icons/radioform-menu.svg")

            if fileManager.fileExists(atPath: resourceBundleURL.path) {
                logoURL = resourceBundleURL
            }
        }

        // PRIORITY 3: Try main bundle's built-in resource lookup
        if logoURL == nil, let mainBundleURL = Bundle.main.url(forResource: "icons/radioform-menu", withExtension: "svg") {
            logoURL = mainBundleURL
        }

        // PRIORITY 4: Try main bundle resources (packaged app)
        if logoURL == nil, let resourcePath = Bundle.main.resourcePath {
            let possiblePaths = [
                "\(resourcePath)/icons/radioform-menu.svg",
                "\(resourcePath)/Resources/icons/radioform-menu.svg"
            ]
            for path in possiblePaths where fileManager.fileExists(atPath: path) {
                logoURL = URL(fileURLWithPath: path)
                break
            }
        }

        // PRIORITY 5: Development - walk upward to the repo checkout
        if logoURL == nil {
            if let found = PathDiscovery.findResourceUpward(
                relativePaths: [
                    "apps/mac/RadioformApp/Sources/Resources/icons/radioform-menu.svg",
                    "Sources/Resources/icons/radioform-menu.svg"
                ],
                executableURL: Bundle.main.executableURL,
                cwdDirectory: FileManager.default.currentDirectoryPath
            ) {
                logoURL = found
            }
        }

        guard let url = logoURL else {
            print("Failed to find radioform-menu.svg in any location")
            return nil
        }

        guard let image = NSImage(contentsOf: url) else {
            print("Failed to load image from: \(url.path)")
            return nil
        }

        // Resize to appropriate menu bar size (typically 18-22px)
        let size = NSSize(width: 16, height: 16)
        let resizedImage = NSImage(size: size)
        resizedImage.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: size), from: NSRect(origin: .zero, size: image.size), operation: .sourceOver, fraction: 1.0)
        resizedImage.unlockFocus()

        return resizedImage
    }

    func showAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    @objc func togglePopover() {
        guard let button = statusItem?.button else { return }

        if let popover = popover {
            if popover.isShown {
                popover.performClose(nil)
                eventMonitor?.stop()
            } else {
                // Position the popover directly below the menu bar button
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)

                // Make popover window key immediately for proper glass effect
                if let popoverWindow = popover.contentViewController?.view.window {
                    popoverWindow.makeKeyAndOrderFront(nil)
                }

                // On macOS 15+ (Tahoe/Sequoia), NSPopover positioning can be off on external
                // monitors. Manually reposition if needed.
                if #available(macOS 15.0, *) {
                    if let popoverWindow = popover.contentViewController?.view.window,
                       let buttonWindow = button.window {
                        let buttonScreenFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
                        let popoverFrame = popoverWindow.frame

                        let targetY = buttonScreenFrame.minY - popoverFrame.height

                        if abs(popoverFrame.maxY - buttonScreenFrame.minY) > 10 {
                            popoverWindow.setFrameOrigin(NSPoint(x: popoverFrame.origin.x, y: targetY))
                        }
                    }
                }

                eventMonitor?.start()
            }
        }
    }
}

// EventMonitor to detect clicks outside the popover
class EventMonitor {
    private var monitor: Any?
    private let mask: NSEvent.EventTypeMask
    private let handler: (NSEvent?) -> Void

    init(mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent?) -> Void) {
        self.mask = mask
        self.handler = handler
    }

    deinit {
        stop()
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler)
    }

    func stop() {
        if let monitor = monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

// Main entry point - check for command-line flags before launching app
extension AppDelegate {
    static func main() {
        // Check for --reset-onboarding flag
        if CommandLine.arguments.contains("--reset-onboarding") {
            OnboardingState.reset()
            print("Onboarding reset - will show on next launch")
        }

        // Launch the app with a strong delegate reference (NSApplication.delegate is weak)
        let app = NSApplication.shared
        let delegate = AppDelegate()
        AppDelegate.retainedDelegate = delegate
        app.delegate = delegate
        app.run()
    }
}
