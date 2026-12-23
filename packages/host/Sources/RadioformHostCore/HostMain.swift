import Foundation
import Darwin
import AudioToolbox
import CoreAudio
import CRadioformAudio
import CRadioformDSP

public enum RadioformHostMain {
    public static func run() {
        setvbuf(stdout, nil, _IOLBF, 0)

        let paths = HostPaths.default
        let deviceDiscovery = DeviceDiscovery()
        let deviceRegistry = DeviceRegistry(paths: paths)
        let memoryManager = SharedMemoryManager(paths: paths)
        let dspProcessor = DSPProcessor(sampleRate: RadioformConfig.sampleRate)
        let proxyManager = ProxyDeviceManager(registry: deviceRegistry, memoryManager: memoryManager)
        let renderer = AudioRenderer(memoryManager: memoryManager, dspProcessor: dspProcessor)
        let audioEngine = AudioEngine(renderer: renderer, registry: deviceRegistry)
        let deviceMonitor = DeviceMonitor(
            registry: deviceRegistry,
            proxyManager: proxyManager,
            memoryManager: memoryManager,
            discovery: deviceDiscovery,
            audioEngine: audioEngine
        )
        let presetMonitor = PresetMonitor(
            loader: PresetLoader(),
            processor: dspProcessor,
            presetPath: paths.presetFilePath
        )
        let sleepWakeMonitor = SleepWakeMonitor()

        var cleanedUp = false
        let shutdown = ShutdownSignal()

        func cleanup() {
            guard !cleanedUp else { return }
            cleanedUp = true

            print("[Cleanup] Shutting down...")
            presetMonitor.stopMonitoring()
            sleepWakeMonitor.stop()
            memoryManager.stopHeartbeat()

            _ = proxyManager.restorePhysicalDevice()
            audioEngine.stop()

            _ = paths.controlFilePath.withCString { unlink($0) }
            memoryManager.cleanup()

            print("[Cleanup] ✓ Complete")
        }

        // Run between startup steps, before the run loop can deliver the request.
        func exitIfShutdownRequested() {
            guard shutdown.isRequested else { return }
            cleanup()
            exit(0)
        }

        print("[RadioformHost] Starting 48 kHz stereo pipeline")
        do {
            try PathManager.ensureDirectories()
            PathManager.migrateOldPreset()
        } catch {
            print("[ERROR] Failed to create directories: \(error)")
            exit(1)
        }

        let devices = deviceDiscovery.enumeratePhysicalDevices()
        guard !devices.isEmpty else {
            print("[ERROR] No physical output devices found")
            exit(1)
        }

        let validatedDevices = devices.filter { $0.validationPassed }
        print("[Startup] Found \(devices.count) physical output device(s) (\(validatedDevices.count) validated)")
        for device in devices {
            let status = device.validationPassed ? "✓" : "⚠"
            var line = "  \(status) \(device.name) [\(device.uid)]"
            if let note = device.validationNote {
                line += " - \(note)"
            }
            print(line)
        }

        // From here on the host leaves state behind (files, default output), so
        // signals must run cleanup instead of killing the process.
        shutdown.listen(for: [SIGINT, SIGTERM]) {
            cleanup()
            exit(0)
        }

        // Shared memory goes first: the control file tells the driver to publish
        // proxies, and a proxy needs its ring to exist.
        memoryManager.createMemory(for: devices)
        memoryManager.startHeartbeat()
        deviceRegistry.update(devices)
        deviceMonitor.registerListeners()
        print("[Startup] Control file: \(paths.controlFilePath)")

        // Poll for the driver proxy instead of a fixed startup sleep.
        proxyManager.waitForProxyForCurrentDefault(
            timeout: RadioformConfig.proxyWaitTimeout,
            shouldAbort: { shutdown.isRequested }
        )
        exitIfShutdownRequested()
        proxyManager.autoSelectProxy()
        exitIfShutdownRequested()

        sleepWakeMonitor.onWake = {
            print("[SleepWake] Recovering after wake...")
            deviceMonitor.reregisterListeners()
            deviceMonitor.resetDebounce()
            proxyManager.reregisterVolumeForwarding()
        }
        sleepWakeMonitor.start()

        let flatPreset = dspProcessor.createFlatPreset()
        guard dspProcessor.applyPreset(flatPreset) else {
            print("[ERROR] Failed to apply flat EQ preset")
            cleanup()
            exit(1)
        }
        dspProcessor.setBypass(false)

        let preferredDeviceID = proxyManager.activePhysicalDeviceID
        do {
            try audioEngine.setup(
                devices: devices,
                preferredDeviceID: preferredDeviceID != 0 ? preferredDeviceID : nil
            )
            try audioEngine.start()
            print("[Startup] ✓ Audio engine started")
        } catch let error as AudioEngineError {
            print("[ERROR] Audio engine setup failed: \(error.description)")
            cleanup()
            exit(1)
        } catch {
            print("[ERROR] Audio engine setup failed: \(error)")
            cleanup()
            exit(1)
        }

        presetMonitor.startMonitoring()
        print("[Startup] Ready (SIGTERM/SIGINT triggers fast shutdown)")

        withExtendedLifetime(shutdown) {
            RunLoop.current.run()
        }
    }
}
