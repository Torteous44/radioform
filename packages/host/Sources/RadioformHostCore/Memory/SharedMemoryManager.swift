import Foundation
import Darwin
import CRadioformAudio

/// Owns the shared-memory ring mappings and publishes the active ring to the
/// realtime render thread through an atomic pointer + generation handshake.
///
/// Realtime contract:
///  - The render thread only reads `renderState` (atomic target pointer and
///    generation) and the mapped ring memory. It never takes locks, never
///    touches dictionaries, and never reads device/proxy state.
///  - Mappings retired by `removeMemory` stay mapped until the render thread
///    has acknowledged a newer generation (or the audio unit is stopped and
///    `reclaimRetired(force: true)` / `cleanup()` is called).
final class SharedMemoryManager {
    private var entries: [String: UnsafeMutablePointer<RFRenderTarget>] = [:]
    private var entryOrder: [String] = []
    private var publishedTarget: UnsafeMutablePointer<RFRenderTarget>?
    private var retiredTargets: [UnsafeMutablePointer<RFRenderTarget>] = []
    private var nextGeneration: UInt64 = 1
    private var activeUID: String?

    private var totalUnmapped: Int = 0
    private var lock = os_unfair_lock()
    private var heartbeatTimer: DispatchSourceTimer?

    let paths: HostPaths
    let renderState: UnsafeMutablePointer<RFRenderState>

    init(paths: HostPaths = .default) {
        self.paths = paths
        let state = UnsafeMutablePointer<RFRenderState>.allocate(capacity: 1)
        var initial = RFRenderState()
        rf_render_state_init(&initial)
        state.initialize(to: initial)
        self.renderState = state
    }

    deinit {
        cleanup()
        renderState.deallocate()
    }

    // MARK: - Creation

    func createMemory(for devices: [PhysicalDevice]) {
        for device in devices {
            _ = createMemory(for: device.uid)
        }
    }

    @discardableResult
    func createMemory(for uid: String) -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        if entries[uid] != nil {
            return true
        }

        let shmPath = paths.sharedMemoryPath(uid: uid)
        let frames = rf_frames_for_duration(RadioformConfig.sampleRate, RadioformConfig.durationMs)
        let bytesPerSample = rf_bytes_per_sample(RadioformConfig.format)
        let shmSize = rf_shared_audio_size(frames, RadioformConfig.channels, bytesPerSample)

        var errBuf = [CChar](repeating: 0, count: 256)
        let fd: Int32 = shmPath.withCString { cPath in
            errBuf.withUnsafeMutableBufferPointer { buf in
                rf_create_secure_shm_file(cPath, buf.baseAddress, buf.count)
            }
        }
        guard fd >= 0 else {
            let message = String(cString: errBuf)
            print("[Shm] ERROR: refusing/failed to create \(shmPath): \(message)")
            return false
        }

        guard ftruncate(fd, off_t(shmSize)) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            _ = shmPath.withCString { unlink($0) }
            print("[Shm] ERROR: ftruncate(\(shmPath)) failed: \(message)")
            return false
        }

        let raw = mmap(nil, shmSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        close(fd)

        guard raw != MAP_FAILED, let rawMemory = raw else {
            let message = String(cString: strerror(errno))
            _ = shmPath.withCString { unlink($0) }
            print("[Shm] ERROR: mmap(\(shmPath)) failed: \(message)")
            return false
        }

        let mem = rawMemory.assumingMemoryBound(to: RFSharedAudio.self)
        guard rf_shared_audio_init(
            mem,
            RadioformConfig.sampleRate,
            RadioformConfig.channels,
            RadioformConfig.format,
            RadioformConfig.durationMs
        ) else {
            munmap(rawMemory, shmSize)
            _ = shmPath.withCString { unlink($0) }
            print("[Shm] ERROR: rf_shared_audio_init failed for \(shmPath)")
            return false
        }

        var ring = RFRing()
        guard rf_ring_attach_checked(&ring, mem, shmSize) else {
            munmap(rawMemory, shmSize)
            _ = shmPath.withCString { unlink($0) }
            print("[Shm] ERROR: ring validation failed for \(shmPath)")
            return false
        }

        let target = UnsafeMutablePointer<RFRenderTarget>.allocate(capacity: 1)
        var renderTarget = RFRenderTarget()
        renderTarget.ring = ring
        renderTarget.generation = 0
        renderTarget.raw_memory = mem
        renderTarget.raw_size = shmSize
        target.initialize(to: renderTarget)

        entries[uid] = target
        entryOrder.append(uid)
        publishIfNeededLocked()

        print("[Shm] Created \(shmPath) (\(frames) frames @ \(RadioformConfig.sampleRate) Hz)")
        return true
    }

    // MARK: - Activation / removal

    /// Select which device's ring the render thread reads. `nil` falls back to
    /// the first available ring (original behavior when no proxy is active).
    func setActiveUID(_ uid: String?) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard activeUID != uid else { return }
        activeUID = uid
        publishIfNeededLocked()
    }

    func removeMemory(for uid: String) {
        let shmPath = paths.sharedMemoryPath(uid: uid)

        os_unfair_lock_lock(&lock)
        guard let target = entries.removeValue(forKey: uid) else {
            os_unfair_lock_unlock(&lock)
            return
        }
        entryOrder.removeAll { $0 == uid }

        // Tell the driver this endpoint is gone before the file disappears.
        if let mem = target.pointee.raw_memory {
            rf_set_host_connected(mem, 0)
        }

        if publishedTarget == target {
            // Publish the replacement (or nil) at a new generation so the
            // render thread can acknowledge that it left this target behind.
            let desired = chooseTargetLocked()
            publishLocked(desired)
        }

        if target.pointee.generation == 0 {
            // Never published to the render thread; safe to unmap immediately.
            destroyTargetLocked(target)
        } else {
            retiredTargets.append(target)
        }

        _ = shmPath.withCString { unlink($0) }
        reclaimRetiredLocked(force: false)
        os_unfair_lock_unlock(&lock)
    }

    /// Unmap retired mappings once the render thread has moved past them.
    /// Pass `force: true` only after the audio unit has been stopped.
    func reclaimRetired(force: Bool = false) {
        os_unfair_lock_lock(&lock)
        reclaimRetiredLocked(force: force)
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Heartbeat

    func startHeartbeat() {
        guard heartbeatTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now(), repeating: RadioformConfig.heartbeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            os_unfair_lock_lock(&self.lock)
            for target in self.entries.values {
                if let mem = target.pointee.raw_memory {
                    rf_update_host_heartbeat(mem)
                }
            }
            self.reclaimRetiredLocked(force: false)
            os_unfair_lock_unlock(&self.lock)
        }
        timer.resume()
        heartbeatTimer = timer
        print("[Heartbeat] Started - updating every \(RadioformConfig.heartbeatInterval)s")
    }

    func stopHeartbeat() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    /// Shutdown: mark each endpoint disconnected, unmap everything and unlink
    /// the shared-memory files. Call only after the audio unit has stopped.
    func cleanup() {
        stopHeartbeat()

        os_unfair_lock_lock(&lock)
        let uids = entryOrder
        var toDestroy: [UnsafeMutablePointer<RFRenderTarget>] = []
        toDestroy.append(contentsOf: entries.values)
        toDestroy.append(contentsOf: retiredTargets)
        if let published = publishedTarget, !toDestroy.contains(where: { $0 == published }) {
            toDestroy.append(published)
        }

        entries.removeAll()
        entryOrder.removeAll()
        retiredTargets.removeAll()
        publishedTarget = nil
        activeUID = nil

        let gen = nextGeneration
        nextGeneration += 1
        rf_render_state_publish(renderState, nil, gen)

        for target in toDestroy {
            if let mem = target.pointee.raw_memory {
                rf_set_host_connected(mem, 0)
            }
            destroyTargetLocked(target)
        }

        for uid in uids {
            let shmPath = paths.sharedMemoryPath(uid: uid)
            _ = shmPath.withCString { unlink($0) }
        }
        os_unfair_lock_unlock(&lock)
    }

    // MARK: - Test/diagnostic accessors

    func ringSnapshot(for uid: String) -> RFRing? {
        os_unfair_lock_lock(&lock)
        guard let target = entries[uid], let mem = target.pointee.raw_memory else {
            os_unfair_lock_unlock(&lock)
            return nil
        }
        let size = target.pointee.raw_size
        os_unfair_lock_unlock(&lock)

        var ring = RFRing()
        return rf_ring_attach_checked(&ring, mem, size) ? ring : nil
    }

    var entryCount: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return entries.count
    }

    var retiredTargetCount: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return retiredTargets.count
    }

    var unmappedTargetCount: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return totalUnmapped
    }

    // MARK: - Private

    private func chooseTargetLocked() -> UnsafeMutablePointer<RFRenderTarget>? {
        if let activeUID, let target = entries[activeUID] {
            return target
        }
        if let first = entryOrder.first, let target = entries[first] {
            return target
        }
        return nil
    }

    private func publishIfNeededLocked() {
        let desired = chooseTargetLocked()
        guard desired != publishedTarget else { return }
        publishLocked(desired)
    }

    private func publishLocked(_ newTarget: UnsafeMutablePointer<RFRenderTarget>?) {
        let gen = nextGeneration
        nextGeneration += 1
        if let target = newTarget {
            target.pointee.generation = gen
        }
        publishedTarget = newTarget
        rf_render_state_publish(renderState, newTarget, gen)
        reclaimRetiredLocked(force: false)
    }

    private func reclaimRetiredLocked(force: Bool) {
        guard !retiredTargets.isEmpty else { return }
        let observed = rf_render_state_observed_generation(renderState)
        var remaining: [UnsafeMutablePointer<RFRenderTarget>] = []
        remaining.reserveCapacity(retiredTargets.count)
        for target in retiredTargets {
            if force || observed > target.pointee.generation {
                destroyTargetLocked(target)
            } else {
                remaining.append(target)
            }
        }
        retiredTargets = remaining
    }

    private func destroyTargetLocked(_ target: UnsafeMutablePointer<RFRenderTarget>) {
        if let mem = target.pointee.raw_memory {
            munmap(UnsafeMutableRawPointer(mem), target.pointee.raw_size)
        }
        target.deinitialize(count: 1)
        target.deallocate()
        totalUnmapped += 1
    }
}
