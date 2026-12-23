import Testing
import AudioToolbox
import Foundation
import CRadioformAudio
import CRadioformDSP
@testable import RadioformHostCore

@Suite("AudioRenderer realtime path")
struct RendererTests {
    private func makeInput(_ frames: Int) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            left[i] = Float((i % 37) - 18) / 64.0
            right[i] = -left[i] * 0.75
        }
        return (left, right)
    }

    @Test func planarRenderReadsRingAndFlatDSPPassthrough() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        let uid = "Render:Device"
        #expect(manager.createMemory(for: uid))
        let processor = DSPProcessor()
        let flat = processor.createFlatPreset()
        #expect(processor.applyPreset(flat))
        processor.setBypass(false)

        let renderer = AudioRenderer(memoryManager: manager, dspProcessor: processor)
        let frames = 512
        let input = makeInput(frames)
        let written = writeStereoFrames(manager: manager, uid: uid, left: input.left, right: input.right)
        #expect(written == UInt32(frames))

        // Reference DSP-flat processing of the same input on a fresh engine.
        let reference = DSPProcessor()
        #expect(reference.applyPreset(reference.createFlatPreset()))
        let refLeft = input.left
        let refRight = input.right
        let outLeft = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let outRight = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer { outLeft.deallocate(); outRight.deallocate() }
        refLeft.withUnsafeBufferPointer { l in
            refRight.withUnsafeBufferPointer { r in
                radioform_dsp_process_planar(reference.engine!, l.baseAddress, r.baseAddress, outLeft, outRight, UInt32(frames))
            }
        }

        let abl = PlanarStereoABL(frames: frames, initial: 99)
        renderer.render(bufferList: abl.bufferList, frameCount: UInt32(frames))

        for i in 0..<frames {
            #expect(abs(abl.left[i] - outLeft[i]) < 1e-6)
            #expect(abs(abl.right[i] - outRight[i]) < 1e-6)
        }
    }

    @Test func bypassModePassesInputThrough() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        let uid = "Bypass"
        #expect(manager.createMemory(for: uid))
        let processor = DSPProcessor()
        var active = processor.createFlatPreset()
        active.num_bands = 1
        withUnsafeMutablePointer(to: &active.bands) { bandsPtr in
            let bands = UnsafeMutableRawPointer(bandsPtr)
                .assumingMemoryBound(to: radioform_band_t.self)
            bands[0].frequency_hz = 1000
            bands[0].gain_db = 12
            bands[0].q_factor = 1
            bands[0].type = RADIOFORM_FILTER_PEAK
            bands[0].enabled = true
        }
        #expect(processor.applyPreset(active))
        processor.setBypass(true)
        #expect(processor.isBypassed())

        // Let the DSP's click-free bypass crossfade settle before checking bit-perfect passthrough.
        let renderer = AudioRenderer(memoryManager: manager, dspProcessor: processor)
        let warmup = PlanarStereoABL(frames: 512, initial: 0)
        renderer.render(bufferList: warmup.bufferList, frameCount: 512)
        renderer.render(bufferList: warmup.bufferList, frameCount: 512)

        let frames = 256
        let input = makeInput(frames)
        #expect(writeStereoFrames(manager: manager, uid: uid, left: input.left, right: input.right) == UInt32(frames))

        let abl = PlanarStereoABL(frames: frames, initial: 5)
        renderer.render(bufferList: abl.bufferList, frameCount: UInt32(frames))

        for i in 0..<frames {
            #expect(abs(abl.left[i] - input.left[i]) < 1e-6)
            #expect(abs(abl.right[i] - input.right[i]) < 1e-6)
        }
    }

    @Test func underrunZeroFillsMissingFrames() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        let uid = "Underrun"
        #expect(manager.createMemory(for: uid))
        let processor = DSPProcessor()
        #expect(processor.applyPreset(processor.createFlatPreset()))

        let renderer = AudioRenderer(memoryManager: manager, dspProcessor: processor, bypassDSP: true)
        let available = 100
        let requested = 256
        let input = makeInput(available)
        #expect(writeStereoFrames(manager: manager, uid: uid, left: input.left, right: input.right) == UInt32(available))

        let abl = PlanarStereoABL(frames: requested, initial: 7)
        renderer.render(bufferList: abl.bufferList, frameCount: UInt32(requested))

        for i in 0..<available {
            #expect(abs(abl.left[i] - input.left[i]) < 1e-6)
            #expect(abs(abl.right[i] - input.right[i]) < 1e-6)
        }
        for i in available..<requested {
            #expect(abl.left[i] == 0)
            #expect(abl.right[i] == 0)
        }
    }

    @Test func nilRingOutputsSilence() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        let processor = DSPProcessor()
        let renderer = AudioRenderer(memoryManager: manager, dspProcessor: processor)

        let frames = 128
        let abl = PlanarStereoABL(frames: frames, initial: 9)
        renderer.render(bufferList: abl.bufferList, frameCount: UInt32(frames))

        for i in 0..<frames {
            #expect(abl.left[i] == 0)
            #expect(abl.right[i] == 0)
        }
    }

    @Test func interleavedSingleBufferPath() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        let uid = "Interleaved"
        #expect(manager.createMemory(for: uid))
        let processor = DSPProcessor()
        #expect(processor.applyPreset(processor.createFlatPreset()))

        let renderer = AudioRenderer(memoryManager: manager, dspProcessor: processor, bypassDSP: true)
        let frames = 128
        let input = makeInput(frames)
        #expect(writeStereoFrames(manager: manager, uid: uid, left: input.left, right: input.right) == UInt32(frames))

        let abl = InterleavedStereoABL(frames: frames, initial: 3)
        renderer.render(bufferList: abl.bufferList, frameCount: UInt32(frames))

        for i in 0..<frames {
            #expect(abs(abl.samples[i * 2] - input.left[i]) < 1e-6)
            #expect(abs(abl.samples[i * 2 + 1] - input.right[i]) < 1e-6)
        }
    }

    @Test(arguments: [1, 2, 4])
    func testToneHandlesAnyInterleavedChannelCount(channels: Int) throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        let renderer = AudioRenderer(
            memoryManager: manager,
            dspProcessor: DSPProcessor(),
            useTestTone: true,
            bypassDSP: true
        )
        let frames = 64
        var samples = [Float](repeating: 9, count: frames * channels)
        samples.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels),
                    mDataByteSize: UInt32(raw.count),
                    mData: raw.baseAddress
                )
            )
            renderer.render(bufferList: &list, frameCount: UInt32(frames))
        }

        for i in 0..<frames {
            let expected = Float(sin(2.0 * Double.pi * 440.0 / 48000.0 * Double(i)) * 0.2)
            for c in 0..<channels {
                #expect(abs(samples[i * channels + c] - (c < 2 ? expected : 0)) < 1e-6)
            }
        }
    }

    @Test func renderPathIsAllocationFree() throws {
        let temp = try TestPaths()
        defer { temp.cleanup() }

        let manager = SharedMemoryManager(paths: temp.paths)
        let uid = "AllocFree"
        #expect(manager.createMemory(for: uid))
        let processor = DSPProcessor()
        #expect(processor.applyPreset(processor.createFlatPreset()))

        let renderer = AudioRenderer(memoryManager: manager, dspProcessor: processor)
        let frames = 256
        let input = makeInput(1024)
        #expect(writeStereoFrames(manager: manager, uid: uid, left: input.left, right: input.right) == 1024)
        let abl = PlanarStereoABL(frames: frames, initial: 0)

        // Warm up once so any one-time lazy runtime metadata is not counted.
        var warmup = 0
        while warmup < 10 {
            renderer.render(bufferList: abl.bufferList, frameCount: UInt32(frames))
            warmup += 1
        }

        // Use a while loop: unoptimized Swift `for-in` allocates in debug builds.
        rf_malloc_counter_start()
        var iteration = 0
        while iteration < 1000 {
            renderer.render(bufferList: abl.bufferList, frameCount: UInt32(frames))
            iteration += 1
        }
        rf_malloc_counter_stop()
        let allocations = rf_malloc_counter_value()
        #expect(allocations == 0, "Render path performed \(allocations) allocation(s)")
    }
}
