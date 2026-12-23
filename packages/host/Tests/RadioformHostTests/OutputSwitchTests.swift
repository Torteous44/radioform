import CoreAudio
import Testing
@testable import RadioformHostCore

private final class FakeOutput: SwitchableOutput {
    var device: AudioDeviceID
    var running: Bool
    var formatConfiguredFor: AudioDeviceID?
    var rejectedDevices: Set<AudioDeviceID> = []
    var devicesFailingFormat: Set<AudioDeviceID> = []
    var devicesFailingStart: Set<AudioDeviceID> = []

    init(device: AudioDeviceID, running: Bool) {
        self.device = device
        self.running = running
        self.formatConfiguredFor = device
    }

    func setDevice(_ deviceID: AudioDeviceID) -> OSStatus {
        if rejectedDevices.contains(deviceID) { return -10851 }
        device = deviceID
        formatConfiguredFor = nil
        return noErr
    }

    func configureFormat() throws {
        if devicesFailingFormat.contains(device) { throw AudioEngineError.setFormatFailed(-10868) }
        formatConfiguredFor = device
    }

    func start() -> OSStatus {
        if devicesFailingStart.contains(device) { return -66681 }
        running = true
        return noErr
    }

    func stop() { running = false }
}

@Suite("Output device switching")
struct OutputSwitchTests {
    @Test func switchesAndKeepsPlaying() throws {
        let output = FakeOutput(device: 1, running: true)
        try OutputSwitch.perform(on: output, from: 1, to: 2, shouldRun: true)
        #expect(output.device == 2)
        #expect(output.formatConfiguredFor == 2)
        #expect(output.running)
    }

    @Test func resumesWhenTheOldDeviceDisappearedAndStoppedTheUnit() throws {
        let output = FakeOutput(device: 1, running: false)
        try OutputSwitch.perform(on: output, from: 1, to: 2, shouldRun: true)
        #expect(output.device == 2)
        #expect(output.running)
    }

    @Test func doesNotStartAnEngineThatWasNeverStarted() throws {
        let output = FakeOutput(device: 1, running: false)
        try OutputSwitch.perform(on: output, from: 1, to: 2, shouldRun: false)
        #expect(output.device == 2)
        #expect(!output.running)
    }

    @Test(arguments: ["device", "format", "start"])
    func failureAtAnyStepReturnsToThePreviousDevice(step: String) {
        let output = FakeOutput(device: 1, running: true)
        switch step {
        case "device": output.rejectedDevices = [2]
        case "format": output.devicesFailingFormat = [2]
        default: output.devicesFailingStart = [2]
        }
        #expect(throws: AudioEngineError.self) {
            try OutputSwitch.perform(on: output, from: 1, to: 2, shouldRun: true)
        }
        #expect(output.device == 1)
        #expect(output.formatConfiguredFor == 1)
        #expect(output.running)
    }

    @Test func reportsTheOriginalErrorWhenRestoringAlsoFails() {
        let output = FakeOutput(device: 1, running: true)
        output.devicesFailingStart = [2]
        output.rejectedDevices = [1]
        do {
            try OutputSwitch.perform(on: output, from: 1, to: 2, shouldRun: true)
            Issue.record("expected the switch to fail")
        } catch AudioEngineError.startFailed(let status) {
            #expect(status == -66681)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}
