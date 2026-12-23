import Darwin
import Foundation
import Testing
@testable import RadioformHostCore

@Suite("Shutdown signals")
struct ShutdownSignalTests {
    /// Startup blocks the main thread, so the request has to be visible there
    /// before the main queue gets a chance to run anything.
    @MainActor
    @Test func requestIsVisibleWhileTheMainThreadIsBlocked() {
        let shutdown = ShutdownSignal()
        shutdown.listen(for: [SIGUSR2]) {}
        #expect(!shutdown.isRequested)

        kill(getpid(), SIGUSR2)
        let deadline = Date().addingTimeInterval(2)
        while !shutdown.isRequested && Date() < deadline {
            usleep(1000)
        }
        #expect(shutdown.isRequested)
    }

    @Test func handlerRunsOnTheMainThread() async {
        let shutdown = ShutdownSignal()
        let onMain = await withCheckedContinuation { continuation in
            shutdown.listen(for: [SIGUSR1]) {
                continuation.resume(returning: Thread.isMainThread)
            }
            kill(getpid(), SIGUSR1)
        }
        #expect(onMain)
    }
}
