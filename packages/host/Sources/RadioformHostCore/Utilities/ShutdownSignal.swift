import Darwin
import Foundation

/// Turns termination signals into a flag plus a call on the main thread.
///
/// Signals arrive on a background queue, so they are noticed even while startup
/// blocks the main thread; startup polls `isRequested` between steps. Once the
/// main run loop is running, it delivers the handler.
final class ShutdownSignal {
    private let queue = DispatchQueue(label: "com.radioform.signals")
    private let lock = NSLock()
    private var requested = false
    private var sources: [DispatchSourceSignal] = []

    var isRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }

    func listen(for signals: [Int32], onMain handler: @escaping () -> Void) {
        for number in signals {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [weak self] in
                print("\n[Signal] Received signal \(number)")
                self?.markRequested()
                DispatchQueue.main.async(execute: handler)
            }
            source.resume()
            sources.append(source)
        }
    }

    private func markRequested() {
        lock.lock()
        requested = true
        lock.unlock()
    }
}
