import Foundation
import CoreAudio
import AudioToolbox
import CRadioformAudio
import CRadioformDSP

/// Realtime-safe renderer. Everything in `render` is allocation-free and
/// lock-free: it reads only the manager's atomic render state and the mapped
/// ring memory, and processes planar/interleaved buffers in place.
final class AudioRenderer {
    // Retained so the render state outlives the renderer.
    private let memoryManager: SharedMemoryManager
    private let renderState: UnsafeMutablePointer<RFRenderState>
    private let dspEngine: OpaquePointer?
    private let useTestTone: Bool
    private let bypassDSP: Bool
    private let testTonePhaseIncrement: Double
    private var testTonePhase: Double = 0

    init(
        memoryManager: SharedMemoryManager,
        dspProcessor: DSPProcessor,
        useTestTone: Bool? = nil,
        bypassDSP: Bool? = nil
    ) {
        self.memoryManager = memoryManager
        self.renderState = memoryManager.renderState
        self.dspEngine = dspProcessor.engine
        self.useTestTone = useTestTone ?? (ProcessInfo.processInfo.environment["RF_TEST_TONE"] == "1")
        self.bypassDSP = bypassDSP ?? (ProcessInfo.processInfo.environment["RF_BYPASS_DSP"] == "1")
        self.testTonePhaseIncrement = 2.0 * Double.pi * 440.0 / Double(RadioformConfig.sampleRate)
    }

    func createRenderCallback() -> AURenderCallback {
        return { (
            inRefCon,
            _,
            _,
            _,
            inNumberFrames,
            ioData
        ) -> OSStatus in
            guard let bufferList = ioData else {
                return noErr
            }
            let renderer = Unmanaged<AudioRenderer>.fromOpaque(inRefCon).takeUnretainedValue()
            renderer.render(bufferList: bufferList, frameCount: inNumberFrames)
            return noErr
        }
    }

    /// Render entry point (internal so tests can drive a hand-built AudioBufferList).
    func render(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: UInt32) {
        guard frameCount > 0 else { return }

        let target = rf_render_state_begin(renderState)
        let numBuffers = Int(bufferList.pointee.mNumberBuffers)

        if numBuffers >= 2 {
            renderPlanar(bufferList: bufferList, frameCount: frameCount, numBuffers: numBuffers, target: target)
        } else if numBuffers == 1 {
            renderInterleaved(bufferList: bufferList, frameCount: frameCount, target: target)
        }
    }

    private func renderPlanar(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: UInt32,
        numBuffers: Int,
        target: UnsafeMutablePointer<RFRenderTarget>?
    ) {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        let b0 = buffers[0]
        let b1 = buffers[1]

        guard let leftRaw = b0.mData, let rightRaw = b1.mData else {
            zeroBuffer(b0.mData, maxFrames: frameCount, byteSize: b0.mDataByteSize)
            zeroBuffer(b1.mData, maxFrames: frameCount, byteSize: b1.mDataByteSize)
            zeroExtraChannels(buffers, from: 2, numBuffers: numBuffers)
            return
        }

        let left = leftRaw.assumingMemoryBound(to: Float.self)
        let right = rightRaw.assumingMemoryBound(to: Float.self)

        let maxByBytes = min(b0.mDataByteSize, b1.mDataByteSize) / UInt32(MemoryLayout<Float>.size)
        let frames = min(frameCount, maxByBytes)

        if frames > 0 {
            if useTestTone {
                fillTestTonePlanar(left, right, frames: frames)
            } else if let target {
                _ = rf_render_target_read_planar(target, left, right, frames)
            } else {
                memset(leftRaw, 0, Int(frames) * MemoryLayout<Float>.size)
                memset(rightRaw, 0, Int(frames) * MemoryLayout<Float>.size)
            }

            if !bypassDSP, let engine = dspEngine {
                radioform_dsp_process_planar(engine, left, right, left, right, frames)
            }
        }

        zeroExtraChannels(buffers, from: 2, numBuffers: numBuffers)
    }

    private func renderInterleaved(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: UInt32,
        target: UnsafeMutablePointer<RFRenderTarget>?
    ) {
        let b0 = bufferList.pointee.mBuffers
        guard let raw = b0.mData else { return }

        let channels = Int(max(1, b0.mNumberChannels))
        let bytesPerFrame = MemoryLayout<Float>.size * channels
        let maxByBytes = UInt32(b0.mDataByteSize) / UInt32(bytesPerFrame)
        let frames = min(frameCount, maxByBytes)
        guard frames > 0 else { return }

        let ptr = raw.assumingMemoryBound(to: Float.self)

        if useTestTone {
            fillTestToneInterleaved(ptr, channels: channels, frames: frames)
        } else if let target, channels >= 2 {
            _ = rf_render_target_read_interleaved(target, ptr, frames)
        } else {
            memset(raw, 0, Int(frames) * bytesPerFrame)
        }

        if !bypassDSP, let engine = dspEngine, channels == 2 {
            radioform_dsp_process_interleaved(engine, ptr, ptr, frames)
        }
    }

    private func zeroBuffer(_ raw: UnsafeMutableRawPointer?, maxFrames: UInt32, byteSize: UInt32) {
        guard let raw else { return }
        let capFrames = byteSize / UInt32(MemoryLayout<Float>.size)
        let frames = min(maxFrames, capFrames)
        if frames > 0 {
            memset(raw, 0, Int(frames) * MemoryLayout<Float>.size)
        }
    }

    private func zeroExtraChannels(
        _ buffers: UnsafeMutableAudioBufferListPointer,
        from start: Int,
        numBuffers: Int
    ) {
        guard numBuffers > start else { return }
        for i in start..<numBuffers {
            let buffer = buffers[i]
            if let raw = buffer.mData {
                memset(raw, 0, Int(buffer.mDataByteSize))
            }
        }
    }

    // MARK: - Test tone (RF_TEST_TONE=1)

    private func fillTestTonePlanar(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, frames: UInt32) {
        var phase = testTonePhase
        let inc = testTonePhaseIncrement
        let twoPi = 2.0 * Double.pi
        for i in 0..<Int(frames) {
            let sample = Float(sin(phase) * 0.2)
            left[i] = sample
            right[i] = sample
            phase += inc
            if phase > twoPi { phase -= twoPi }
        }
        testTonePhase = phase
    }

    private func fillTestToneInterleaved(_ ptr: UnsafeMutablePointer<Float>, channels: Int, frames: UInt32) {
        var phase = testTonePhase
        let inc = testTonePhaseIncrement
        let twoPi = 2.0 * Double.pi
        for i in 0..<Int(frames) {
            let sample = Float(sin(phase) * 0.2)
            let base = i * channels
            ptr[base] = sample
            if channels > 1 { ptr[base + 1] = sample }
            if channels > 2 {
                for c in 2..<channels { ptr[base + c] = 0 }
            }
            phase += inc
            if phase > twoPi { phase -= twoPi }
        }
        testTonePhase = phase
    }
}
