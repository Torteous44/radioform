import Foundation
import CoreAudio

final class ProxyDeviceManager {
    private let registry: DeviceRegistry
    private let memoryManager: SharedMemoryManager
    private var isAutoSwitching = false
    private var lastSwitchTime: Date = .distantPast
    private let switchCooldown: TimeInterval = RadioformConfig.deviceSwitchCooldown
    private var monitoredProxyDeviceID: AudioDeviceID?
    private var monitoredVolumeElements: [UInt32] = []
    private var monitoredMuteRegistered = false
    private let volumeForwardQueue = DispatchQueue(label: "com.radioform.host.proxy-volume-forward")
    private let volumeForwardEpsilon: Float32 = 0.001
    private var lastForwardedProxyVolume: Float32?

    /// Physical device UID whose shared-memory ring the renderer should read.
    /// Only read/written on the main queue; the render thread never reads it.
    var activeProxyUID: String?
    var activePhysicalDeviceID: AudioDeviceID = 0
    var activeProxyDeviceID: AudioDeviceID = 0

    init(registry: DeviceRegistry, memoryManager: SharedMemoryManager) {
        self.registry = registry
        self.memoryManager = memoryManager
    }

    deinit {
        stopVolumeForwarding()
    }

    private func setActiveState(physicalUID: String?, physicalDeviceID: AudioDeviceID, proxyDeviceID: AudioDeviceID) {
        activeProxyUID = physicalUID
        activePhysicalDeviceID = physicalDeviceID
        activeProxyDeviceID = proxyDeviceID
        memoryManager.setActiveUID(physicalUID)
    }

    func findProxyDevice(forPhysicalUID physicalUID: String) -> AudioDeviceID? {
        let proxyUID = ProxyUID.proxyUID(forPhysicalUID: physicalUID)

        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize
        ) == noErr else {
            return nil
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)

        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return nil
        }

        for deviceID in deviceIDs {
            if let uid = getDeviceUID(deviceID), uid == proxyUID {
                return deviceID
            }
        }

        return nil
    }

    func setDefaultOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var newDeviceID = deviceID
        let result = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &newDeviceID
        )

        return result == noErr
    }

    /// Poll for the proxy device matching the current default physical device.
    /// Replaces the old fixed startup sleep; returns true if a proxy is available
    /// (or the current default is already a proxy).
    @discardableResult
    func waitForProxyForCurrentDefault(timeout: TimeInterval, shouldAbort: () -> Bool = { false }) -> Bool {
        guard let currentDeviceID = getCurrentDefaultDevice(),
              let uid = getDeviceUID(currentDeviceID) else {
            return false
        }
        if ProxyUID.isProxyUID(uid) {
            return true
        }
        guard registry.find(uid: uid) != nil else {
            return false
        }
        if findProxyDevice(forPhysicalUID: uid) != nil {
            return true
        }

        print("[Proxy] Waiting up to \(String(format: "%.1f", timeout))s for proxy device...")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if shouldAbort() { return false }
            Thread.sleep(forTimeInterval: RadioformConfig.proxyPollInterval)
            if findProxyDevice(forPhysicalUID: uid) != nil {
                print("[Proxy] Proxy device appeared")
                return true
            }
        }
        print("[Proxy] WARNING: Proxy device did not appear within \(String(format: "%.1f", timeout))s")
        return false
    }

    func autoSelectProxy() {
        guard let currentDeviceID = getCurrentDefaultDevice() else {
            print("[AutoSelect] ERROR: Could not get current default device")
            return
        }

        guard let uid = getDeviceUID(currentDeviceID),
              let name = getDeviceName(currentDeviceID) else {
            print("[AutoSelect] ERROR: Could not get device info")
            return
        }

        print("[AutoSelect] Current default device: \(name)")

        if ProxyUID.isProxyUID(uid) {
            // Already on a proxy: map it to the physical device.
            if let physicalUID = ProxyUID.physicalUID(fromProxyUID: uid),
               let physicalDevice = registry.find(uid: physicalUID) {
                setActiveState(
                    physicalUID: physicalUID,
                    physicalDeviceID: physicalDevice.id,
                    proxyDeviceID: currentDeviceID
                )
                startVolumeForwarding(proxyDeviceID: currentDeviceID)
                enqueueProxyVolumeForward(force: true)
                print("[AutoSelect] Already on proxy device - mapped to \(physicalDevice.name)")
            } else {
                print("[AutoSelect] Already on proxy device - but no physical mapping found")
            }
            return
        }

        guard let physicalDevice = registry.find(uid: uid) else {
            print("[AutoSelect] Current device not in registry - no proxy available")
            return
        }

        guard let proxyID = findProxyDevice(forPhysicalUID: uid) else {
            print("[AutoSelect] WARNING: Could not find proxy for device: \(name)")
            return
        }

        // Capture physical volume and sync to proxy BEFORE switching
        let originalVolume = getDeviceVolume(currentDeviceID)
        if let volume = originalVolume {
            print("[AutoSelect] Physical device volume: \(String(format: "%.0f%%", volume * 100))")
            _ = setDeviceVolume(proxyID, volume: volume)
        }

        print("[AutoSelect] Switching to proxy device...")
        isAutoSwitching = true
        lastSwitchTime = Date()
        if setDefaultOutputDevice(proxyID) {
            print("[AutoSelect] ✓ Successfully switched to proxy")
            setActiveState(
                physicalUID: uid,
                physicalDeviceID: physicalDevice.id,
                proxyDeviceID: proxyID
            )
            startVolumeForwarding(proxyDeviceID: proxyID)
            enqueueProxyVolumeForward(force: true)
        } else {
            print("[AutoSelect] ERROR: Failed to set proxy as default")
            isAutoSwitching = false
        }
    }

    /// Resolve the current output device to a physical device, if possible.
    /// If current output is a proxy, this also updates activeProxy* state.
    func resolveCurrentOutputDevice(in devices: [PhysicalDevice]) -> PhysicalDevice? {
        guard let currentDeviceID = getCurrentDefaultDevice(),
              let uid = getDeviceUID(currentDeviceID) else {
            return nil
        }

        if ProxyUID.isProxyUID(uid) {
            guard let physicalUID = ProxyUID.physicalUID(fromProxyUID: uid),
                  let physicalDevice = devices.first(where: { $0.uid == physicalUID }) else {
                return nil
            }
            setActiveState(
                physicalUID: physicalUID,
                physicalDeviceID: physicalDevice.id,
                proxyDeviceID: currentDeviceID
            )
            return physicalDevice
        }

        return devices.first(where: { $0.uid == uid })
    }

    func handleProxySelection(_ proxyUID: String, deviceID: AudioDeviceID) {
        if let physicalUID = ProxyUID.physicalUID(fromProxyUID: proxyUID),
           let physicalDevice = registry.find(uid: physicalUID) {
            print("[Proxy] Routing to: \(physicalDevice.name)")

            setActiveState(
                physicalUID: physicalUID,
                physicalDeviceID: physicalDevice.id,
                proxyDeviceID: deviceID
            )
            startVolumeForwarding(proxyDeviceID: deviceID)
            enqueueProxyVolumeForward(force: true)
        } else {
            // The selected proxy has no physical mapping (stale/unplugged). Tear down forwarding state.
            stopVolumeForwarding()
            setActiveState(physicalUID: nil, physicalDeviceID: 0, proxyDeviceID: 0)
        }

        // Delay resetting the flag to prevent race conditions with rapid callbacks
        DispatchQueue.main.asyncAfter(deadline: .now() + switchCooldown) { [weak self] in
            self?.isAutoSwitching = false
        }
    }

    func handlePhysicalSelection(_ physicalUID: String) {
        // Prevent rapid re-triggering
        let now = Date()
        guard now.timeIntervalSince(lastSwitchTime) > switchCooldown else {
            return
        }

        guard !isAutoSwitching else { return }

        guard let physicalDevice = registry.find(uid: physicalUID) else {
            stopVolumeForwarding()
            return
        }

        if let proxyID = findProxyDevice(forPhysicalUID: physicalUID) {
            // Sync volume before switching
            if let volume = getDeviceVolume(physicalDevice.id) {
                _ = setDeviceVolume(proxyID, volume: volume)
            }

            print("[Proxy] Auto-switching to Radioform proxy for \(physicalDevice.name)")
            isAutoSwitching = true
            lastSwitchTime = now
            if setDefaultOutputDevice(proxyID) {
                setActiveState(
                    physicalUID: physicalUID,
                    physicalDeviceID: physicalDevice.id,
                    proxyDeviceID: proxyID
                )
                startVolumeForwarding(proxyDeviceID: proxyID)
                enqueueProxyVolumeForward(force: true)
            } else {
                print("[Proxy] Warning: Failed to switch system default output to proxy device")
                isAutoSwitching = false
                stopVolumeForwarding()
            }
        } else {
            stopVolumeForwarding()
            print("[Proxy] Warning: No proxy found for this device")
        }
        // Note: isAutoSwitching is reset in handleProxySelection after delay
    }

    /// Called when the device list changes: if the current default output is a
    /// physical device in the registry whose proxy has now appeared (driver
    /// re-add cooldown), auto-switch to the proxy using the normal cooldown /
    /// isAutoSwitching guards.
    func attemptProxyUpgradeForCurrentDefault() {
        guard let currentDeviceID = getCurrentDefaultDevice(),
              let uid = getDeviceUID(currentDeviceID) else {
            return
        }
        guard !ProxyUID.isProxyUID(uid) else { return }
        guard registry.find(uid: uid) != nil else { return }
        guard findProxyDevice(forPhysicalUID: uid) != nil else { return }
        handlePhysicalSelection(uid)
    }

    func restorePhysicalDevice() -> Bool {
        stopVolumeForwarding()

        guard let currentDeviceID = getCurrentDefaultDevice(),
              let proxyUID = getDeviceUID(currentDeviceID),
              ProxyUID.isProxyUID(proxyUID) else {
            return false
        }

        guard let physicalUID = ProxyUID.physicalUID(fromProxyUID: proxyUID),
              let physicalDevice = registry.find(uid: physicalUID) else {
            return false
        }

        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var physicalDeviceID = physicalDevice.id
        let result = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &physicalDeviceID
        )

        if result == noErr {
            print("[Cleanup] ✓ Restored output to \(physicalDevice.name)")
            Thread.sleep(forTimeInterval: RadioformConfig.physicalDeviceSwitchDelay)
            return true
        }

        return false
    }

    private func getCurrentDefaultDevice() -> AudioDeviceID? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var deviceID: AudioDeviceID = 0
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)

        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceID
        ) == noErr else {
            return nil
        }

        return deviceID
    }

    private func getDeviceUID(_ deviceID: AudioDeviceID) -> String? {
        var uidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var deviceUID: CFString = "" as CFString
        var uidSize = UInt32(MemoryLayout<CFString>.size)

        guard AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, &deviceUID) == noErr else {
            return nil
        }

        return deviceUID as String
    }

    private func getDeviceName(_ deviceID: AudioDeviceID) -> String? {
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var deviceName: CFString = "" as CFString
        var nameSize = UInt32(MemoryLayout<CFString>.size)

        guard AudioObjectGetPropertyData(deviceID, &nameAddress, 0, nil, &nameSize, &deviceName) == noErr else {
            return nil
        }

        return deviceName as String
    }

    private func getDeviceVolume(_ deviceID: AudioDeviceID) -> Float32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        // Try getting master volume
        if AudioObjectHasProperty(deviceID, &address) {
            var volume: Float32 = 0
            var dataSize = UInt32(MemoryLayout<Float32>.size)
            let status = AudioObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                &dataSize,
                &volume
            )
            if status == noErr {
                return volume
            }
        }

        // Try getting channel 1 volume (left channel)
        address.mElement = 1
        if AudioObjectHasProperty(deviceID, &address) {
            var volume: Float32 = 0
            var dataSize = UInt32(MemoryLayout<Float32>.size)
            let status = AudioObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                &dataSize,
                &volume
            )
            if status == noErr {
                return volume
            }
        }

        return nil
    }

    private func setDeviceVolume(_ deviceID: AudioDeviceID, volume: Float32) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        // Try setting master volume
        if AudioObjectHasProperty(deviceID, &address) {
            var vol = volume
            let status = AudioObjectSetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<Float32>.size),
                &vol
            )
            if status == noErr {
                return true
            }
        }

        // Try setting per-channel volume (channel 1 and 2) if master failed
        var channelSet = false
        for channel: UInt32 in 1...2 {
            address.mElement = channel
            if AudioObjectHasProperty(deviceID, &address) {
                var vol = volume
                let status = AudioObjectSetPropertyData(
                    deviceID,
                    &address,
                    0,
                    nil,
                    UInt32(MemoryLayout<Float32>.size),
                    &vol
                )
                if status == noErr {
                    channelSet = true
                }
            }
        }

        return channelSet
    }

    private func startVolumeForwarding(proxyDeviceID: AudioDeviceID) {
        if monitoredProxyDeviceID == proxyDeviceID {
            return
        }

        stopVolumeForwarding()
        monitoredProxyDeviceID = proxyDeviceID
        monitoredVolumeElements.removeAll(keepingCapacity: true)
        volumeForwardQueue.async { [weak self] in
            self?.lastForwardedProxyVolume = nil
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        // Prefer a single master listener to avoid duplicate callback bursts.
        if AudioObjectHasProperty(proxyDeviceID, &address) {
            let status = AudioObjectAddPropertyListener(proxyDeviceID, &address, proxyVolumeChangedCallback, selfPtr)
            if status == noErr {
                monitoredVolumeElements.append(kAudioObjectPropertyElementMain)
            } else {
                print("[VolumeForward] Failed to add master listener (OSStatus: \(status))")
            }
        }

        // Fallback to channel listeners only when master is unavailable.
        if monitoredVolumeElements.isEmpty {
            for channel: UInt32 in 1...2 {
                address.mElement = channel
                guard AudioObjectHasProperty(proxyDeviceID, &address) else { continue }
                let status = AudioObjectAddPropertyListener(proxyDeviceID, &address, proxyVolumeChangedCallback, selfPtr)
                if status == noErr {
                    monitoredVolumeElements.append(channel)
                } else {
                    print("[VolumeForward] Failed to add listener for channel \(channel) (OSStatus: \(status))")
                }
            }
        }

        if monitoredVolumeElements.isEmpty {
            monitoredProxyDeviceID = nil
            print("[VolumeForward] WARNING: No volume listener registered for proxy device \(proxyDeviceID)")
            return
        }

        // Register mute listener (mute key, distinct from volume scalar)
        var muteAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(proxyDeviceID, &muteAddress) {
            let status = AudioObjectAddPropertyListener(proxyDeviceID, &muteAddress, proxyMuteChangedCallback, selfPtr)
            if status == noErr {
                monitoredMuteRegistered = true
            } else {
                print("[MuteForward] Failed to add mute listener (OSStatus: \(status))")
            }
        }
    }

    private func stopVolumeForwarding() {
        guard let proxyDeviceID = monitoredProxyDeviceID else { return }
        defer {
            monitoredProxyDeviceID = nil
            monitoredVolumeElements.removeAll(keepingCapacity: false)
            monitoredMuteRegistered = false
            volumeForwardQueue.async { [weak self] in
                self?.lastForwardedProxyVolume = nil
            }
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        for element in monitoredVolumeElements {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            let status = AudioObjectRemovePropertyListener(proxyDeviceID, &address, proxyVolumeChangedCallback, selfPtr)
            if status != noErr {
                print("[VolumeForward] Failed to remove listener for element \(element) (OSStatus: \(status))")
            }
        }

        if monitoredMuteRegistered {
            var muteAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = AudioObjectRemovePropertyListener(proxyDeviceID, &muteAddress, proxyMuteChangedCallback, selfPtr)
            if status != noErr {
                print("[MuteForward] Failed to remove mute listener (OSStatus: \(status))")
            }
        }
    }

    /// Entry points from CoreAudio notification callbacks: hop to the main
    /// queue so all proxy state mutations are serialized there.
    fileprivate func enqueueProxyVolumeChanged(from objectID: AudioObjectID) {
        DispatchQueue.main.async { [weak self] in
            self?.handleProxyVolumeChanged(from: objectID)
        }
    }

    fileprivate func enqueueProxyMuteChanged(from objectID: AudioObjectID) {
        DispatchQueue.main.async { [weak self] in
            self?.handleProxyMuteChanged(from: objectID)
        }
    }

    private func handleProxyVolumeChanged(from objectID: AudioObjectID) {
        guard monitoredProxyDeviceID == objectID, activeProxyDeviceID == objectID else {
            return
        }

        enqueueProxyVolumeForward()
    }

    private func handleProxyMuteChanged(from objectID: AudioObjectID) {
        guard monitoredProxyDeviceID == objectID, activeProxyDeviceID == objectID else {
            return
        }

        let proxyDeviceID = activeProxyDeviceID
        let physicalDeviceID = activePhysicalDeviceID
        guard proxyDeviceID != 0, physicalDeviceID != 0 else { return }

        volumeForwardQueue.async { [weak self] in
            self?.forwardProxyMuteToPhysical(proxyDeviceID: proxyDeviceID, physicalDeviceID: physicalDeviceID)
        }
    }

    private func forwardProxyMuteToPhysical(proxyDeviceID: AudioDeviceID, physicalDeviceID: AudioDeviceID) {
        guard let muted = getDeviceMute(proxyDeviceID) else { return }
        _ = setDeviceMute(physicalDeviceID, muted: muted)
    }

    private func getDeviceMute(_ deviceID: AudioDeviceID) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var muted: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &muted) == noErr else { return nil }
        return muted != 0
    }

    private func setDeviceMute(_ deviceID: AudioDeviceID, muted: Bool) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(
            deviceID, &address, 0, nil,
            UInt32(MemoryLayout<UInt32>.size), &value
        ) == noErr
    }

    /// Re-register the proxy volume listener after sleep/wake.
    func reregisterVolumeForwarding(attempt: Int = 1) {
        stopVolumeForwarding()

        guard activeProxyDeviceID != 0 else {
            print("[VolumeForward] No active proxy — skipping re-registration")
            return
        }

        startVolumeForwarding(proxyDeviceID: activeProxyDeviceID)

        if monitoredVolumeElements.isEmpty {
            if attempt < RadioformConfig.wakeRetryMaxAttempts {
                let delay = RadioformConfig.wakeRetryDelays[attempt]
                print("[VolumeForward] Listener registration failed (attempt \(attempt)/\(RadioformConfig.wakeRetryMaxAttempts)) — retrying in \(delay)s")
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.reregisterVolumeForwarding(attempt: attempt + 1)
                }
            } else {
                print("[VolumeForward] ERROR: Listener registration failed after \(RadioformConfig.wakeRetryMaxAttempts) attempts")
            }
            return
        }

        enqueueProxyVolumeForward(force: true)

        let proxyID = activeProxyDeviceID
        let physicalID = activePhysicalDeviceID
        volumeForwardQueue.async { [weak self] in
            self?.forwardProxyMuteToPhysical(proxyDeviceID: proxyID, physicalDeviceID: physicalID)
        }

        if attempt > 1 {
            print("[VolumeForward] Volume and mute listeners re-registered after wake (attempt \(attempt))")
        } else {
            print("[VolumeForward] Volume and mute listeners re-registered after wake")
        }
    }

    private func enqueueProxyVolumeForward(force: Bool = false) {
        let proxyDeviceID = activeProxyDeviceID
        let physicalDeviceID = activePhysicalDeviceID
        guard proxyDeviceID != 0, physicalDeviceID != 0 else {
            return
        }

        volumeForwardQueue.async { [weak self] in
            self?.forwardProxyVolumeToPhysical(
                proxyDeviceID: proxyDeviceID,
                physicalDeviceID: physicalDeviceID,
                force: force
            )
        }
    }

    private func forwardProxyVolumeToPhysical(
        proxyDeviceID: AudioDeviceID,
        physicalDeviceID: AudioDeviceID,
        force: Bool = false
    ) {
        guard let proxyVolume = getDeviceVolume(proxyDeviceID) else {
            return
        }

        if !force, let lastForwardedProxyVolume, abs(proxyVolume - lastForwardedProxyVolume) < volumeForwardEpsilon {
            return
        }

        lastForwardedProxyVolume = proxyVolume
        _ = setDeviceVolume(physicalDeviceID, volume: proxyVolume)
    }
}

private func proxyVolumeChangedCallback(
    _ objectID: AudioObjectID,
    _ numberAddresses: UInt32,
    _ addresses: UnsafePointer<AudioObjectPropertyAddress>,
    _ clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let clientData else { return noErr }
    let manager = Unmanaged<ProxyDeviceManager>.fromOpaque(clientData).takeUnretainedValue()
    manager.enqueueProxyVolumeChanged(from: objectID)
    return noErr
}

private func proxyMuteChangedCallback(
    _ objectID: AudioObjectID,
    _ numberAddresses: UInt32,
    _ addresses: UnsafePointer<AudioObjectPropertyAddress>,
    _ clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let clientData else { return noErr }
    let manager = Unmanaged<ProxyDeviceManager>.fromOpaque(clientData).takeUnretainedValue()
    manager.enqueueProxyMuteChanged(from: objectID)
    return noErr
}
