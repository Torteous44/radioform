import Foundation

/// Keys for storing onboarding-related state in UserDefaults
public enum OnboardingKey {
    public static let hasCompletedOnboarding = "hasCompletedOnboarding"
    public static let driverInstallDate = "driverInstallDate"
    public static let lastDriverVersionCheck = "lastDriverVersionCheck"
}

/// Manages onboarding state persistence using UserDefaults
public struct OnboardingState {
    /// Check if user has completed onboarding
    public static func hasCompleted(defaults: UserDefaults = .standard) -> Bool {
        return defaults.bool(forKey: OnboardingKey.hasCompletedOnboarding)
    }

    /// Mark onboarding as completed. Records an install date only when a driver is actually installed.
    public static func markCompleted(
        driverInstalled: Bool = VersionManager.isDriverInstalled(),
        defaults: UserDefaults = .standard
    ) {
        defaults.set(true, forKey: OnboardingKey.hasCompletedOnboarding)
        if driverInstalled {
            defaults.set(Date(), forKey: OnboardingKey.driverInstallDate)
        } else {
            defaults.removeObject(forKey: OnboardingKey.driverInstallDate)
        }
        print("Onboarding marked as completed")
    }

    /// Reset onboarding state (for testing and --reset-onboarding)
    public static func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: OnboardingKey.hasCompletedOnboarding)
        defaults.removeObject(forKey: OnboardingKey.driverInstallDate)
        defaults.removeObject(forKey: OnboardingKey.lastDriverVersionCheck)
        print("Onboarding state cleared")
    }

    /// Get the date when driver was installed (if available)
    public static func driverInstallDate(defaults: UserDefaults = .standard) -> Date? {
        return defaults.object(forKey: OnboardingKey.driverInstallDate) as? Date
    }

    /// Get last driver version that was successfully verified after an update
    public static func lastDriverVersionCheck(defaults: UserDefaults = .standard) -> String? {
        return defaults.string(forKey: OnboardingKey.lastDriverVersionCheck)
    }

    /// Update last verified driver version
    public static func updateLastDriverVersionCheck(_ version: String, defaults: UserDefaults = .standard) {
        defaults.set(version, forKey: OnboardingKey.lastDriverVersionCheck)
    }
}
