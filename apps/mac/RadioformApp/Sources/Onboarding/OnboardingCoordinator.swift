import Foundation
import SwiftUI
import AppKit
import RadioformAppCore

/// Coordinates the onboarding window lifecycle and flow
class OnboardingCoordinator: ObservableObject {
    @Published var currentWindow: OnboardingWindow?
    var onComplete: (() -> Void)?
    private var isCompleting = false

    /// Show the onboarding window
    func show(onComplete: @escaping () -> Void) {
        self.onComplete = onComplete
        isCompleting = false

        // Close existing window if any
        close()

        // Create and configure new window (pass self as coordinator)
        let window = OnboardingWindow(coordinator: self)
        window.center()
        window.makeKeyAndOrderFront(nil)

        self.currentWindow = window

        print("Onboarding window shown")
    }

    /// Close the onboarding window
    func close() {
        currentWindow?.close()
        currentWindow = nil
        print("Onboarding window closed")
    }

    /// Handle onboarding completion (idempotent to avoid duplicate status items)
    func complete() {
        guard !isCompleting else {
            print("Onboarding already completing, ignoring duplicate completion")
            return
        }
        isCompleting = true
        print("OnboardingCoordinator.complete() called")
        OnboardingState.markCompleted(driverInstalled: VersionManager.isDriverInstalled())
        close()

        let completion = onComplete
        onComplete = nil
        print("Calling onComplete handler...")
        completion?()
        print("Onboarding completed")
    }
}
