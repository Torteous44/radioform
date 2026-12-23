import Testing
import Foundation
@testable import RadioformAppCore

private final class ReadBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _errors: [String] = []
    private var _reads = 0
    private var _writing = true

    func recordError(_ message: String) {
        lock.lock()
        _errors.append(message)
        lock.unlock()
    }

    func recordRead() {
        lock.lock()
        _reads += 1
        lock.unlock()
    }

    func finishWriting() {
        lock.lock()
        _writing = false
        lock.unlock()
    }

    var isWriting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _writing
    }

    var errors: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _errors
    }

    var reads: Int {
        lock.lock()
        defer { lock.unlock() }
        return _reads
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    func increment() {
        lock.lock()
        _value += 1
        lock.unlock()
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }
}

private func preset(name: String, bypass: Bool) -> EQPreset {
    let bands = (0..<10).map { index in
        EQBand(
            frequencyHz: EQPreset.standardFrequencies[index],
            gainDb: Float(index) / 2.0,
            qFactor: 1.0,
            filterType: .peak,
            enabled: index % 2 == 0
        )
    }
    return EQPreset(
        name: name,
        bands: bands,
        preampDb: -1,
        limiterEnabled: true,
        limiterThresholdDb: -0.5,
        bypass: bypass
    )
}

@Suite("Atomic IPC writer")
struct AtomicIPCTests {
    @Test func concurrentReaderNeverSeesMissingOrPartialJSON() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("radioform-ipc-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let destination = dir.appendingPathComponent("preset.json")
        let notifications = CounterBox()
        let writer = PresetIPCWriter(
            destinationURL: destination,
            queueLabel: "com.radioform.test.ipc.\(UUID().uuidString)",
            notify: { notifications.increment() }
        )

        try writer.writeSync(preset(name: "Seed", bypass: false))

        let box = ReadBox()
        let ready = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            ready.signal()
            while true {
                do {
                    let data = try Data(contentsOf: destination)
                    let decoded = try PresetJSONCodec.decodePreset(data)
                    #expect(decoded.name == "Seed" || decoded.name == "A" || decoded.name == "B")
                    box.recordRead()
                } catch {
                    box.recordError("\(error)")
                }
                if !box.isWriting {
                    // One final read after writer completion.
                    break
                }
            }
            group.leave()
        }

        ready.wait()
        for iteration in 0..<500 {
            let current = preset(name: iteration % 2 == 0 ? "A" : "B", bypass: iteration % 2 == 1)
            try writer.writeSync(current)
            if iteration % 10 == 0 {
                usleep(100)
            }
        }
        box.finishWriting()
        group.wait()

        #expect(box.errors.isEmpty)
        #expect(box.reads > 0)
        #expect(notifications.value == 501)

        let contents = try fm.contentsOfDirectory(atPath: dir.path)
        #expect(contents == ["preset.json"])
        let finalData = try Data(contentsOf: destination)
        let finalPreset = try PresetJSONCodec.decodePreset(finalData)
        #expect(finalPreset.name == "B")
        #expect(finalPreset.bypass == true)
    }

    @Test func asyncWritesAreSerializedAndFlushable() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("radioform-ipc-async-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let destination = dir.appendingPathComponent("preset.json")

        let notifications = CounterBox()
        let writer = PresetIPCWriter(
            destinationURL: destination,
            queueLabel: "com.radioform.test.ipc.async.\(UUID().uuidString)",
            notify: { notifications.increment() }
        )

        for index in 0..<100 {
            writer.write(preset(name: index % 2 == 0 ? "A" : "B", bypass: false))
        }
        writer.flush()

        #expect(notifications.value == 100)
        let finalPreset = try PresetJSONCodec.decodePreset(Data(contentsOf: destination))
        #expect(finalPreset.name == "B")
        #expect(try fm.contentsOfDirectory(atPath: dir.path) == ["preset.json"])
    }
}
