import Foundation
import Testing
import AudioToolbox
import CRadioformAudio
import CRadioformDSP
@testable import RadioformHostCore

struct TestPaths {
    let dir: URL
    let paths: HostPaths

    init() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("radioform-host-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.dir = dir
        self.paths = HostPaths(
            shmDirectory: dir.path,
            shmPrefix: "shm-",
            controlFilePath: dir.appendingPathComponent("radioform-devices.txt").path,
            presetFilePath: dir.appendingPathComponent("preset.json").path
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: dir)
    }
}

func makeDevice(id: AudioDeviceID = 1, name: String, uid: String) -> PhysicalDevice {
    return PhysicalDevice(
        id: id,
        name: name,
        uid: uid,
        manufacturer: "Test",
        transportType: kAudioDeviceTransportTypeBuiltIn,
        isOutput: true,
        validationPassed: true,
        validationNote: nil
    )
}

func writeStereoFrames(
    manager: SharedMemoryManager,
    uid: String,
    left: [Float],
    right: [Float]
) -> UInt32 {
    guard var ring = manager.ringSnapshot(for: uid) else { return 0 }
    let frames = min(left.count, right.count)
    var interleaved = [Float](repeating: 0, count: frames * 2)
    for i in 0..<frames {
        interleaved[i * 2] = left[i]
        interleaved[i * 2 + 1] = right[i]
    }
    return interleaved.withUnsafeBufferPointer { buffer in
        rf_ring_write(&ring, buffer.baseAddress, UInt32(frames))
    }
}

final class PlanarStereoABL {
    let frames: Int
    let left: UnsafeMutablePointer<Float>
    let right: UnsafeMutablePointer<Float>
    let bufferList: UnsafeMutablePointer<AudioBufferList>
    private let storage: UnsafeMutableRawPointer

    init(frames: Int, initial: Float = 0) {
        self.frames = frames
        self.left = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        self.right = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        left.initialize(repeating: initial, count: frames)
        right.initialize(repeating: initial, count: frames)
        let size = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size
        storage = UnsafeMutableRawPointer.allocate(
            byteCount: size,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        bufferList = storage.bindMemory(to: AudioBufferList.self, capacity: 1)
        bufferList.pointee.mNumberBuffers = 2
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        abl[0] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(left)
        )
        abl[1] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(right)
        )
    }

    deinit {
        left.deinitialize(count: frames)
        left.deallocate()
        right.deinitialize(count: frames)
        right.deallocate()
        storage.deallocate()
    }
}

final class InterleavedStereoABL {
    let frames: Int
    let samples: UnsafeMutablePointer<Float>
    let bufferList: UnsafeMutablePointer<AudioBufferList>
    private let storage: UnsafeMutableRawPointer

    init(frames: Int, initial: Float = 0) {
        self.frames = frames
        self.samples = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        samples.initialize(repeating: initial, count: frames * 2)
        let size = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size
        storage = UnsafeMutableRawPointer.allocate(
            byteCount: size,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        bufferList = storage.bindMemory(to: AudioBufferList.self, capacity: 1)
        bufferList.pointee.mNumberBuffers = 1
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        abl[0] = AudioBuffer(
            mNumberChannels: 2,
            mDataByteSize: UInt32(frames * 2 * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(samples)
        )
    }

    deinit {
        samples.deinitialize(count: frames * 2)
        samples.deallocate()
        storage.deallocate()
    }
}

func presetName(_ preset: radioform_preset_t) -> String {
    withUnsafeBytes(of: preset.name) { raw in
        guard let base = raw.baseAddress else { return "" }
        return String(cString: base.assumingMemoryBound(to: CChar.self))
    }
}

func presetBand(_ preset: radioform_preset_t, index: Int) -> radioform_band_t {
    withUnsafeBytes(of: preset.bands) { raw in
        let base = raw.baseAddress!.assumingMemoryBound(to: radioform_band_t.self)
        return base[index]
    }
}
