// macOS host checks of production security timing; no simulator or biometric prompt.
import Foundation
import SwiftUI

@main struct AppSecurityChecks {
    @MainActor static func main() async throws {
        for delay in AppLockService.LockDelay.allCases {
            let suite = "AppBehavior.Security.\(UUID())"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.set(true, forKey: "kassigner.security.appLockEnabled")
            defaults.set(delay.rawValue, forKey: "kassigner.security.lockDelay")
            var now = Date(timeIntervalSince1970: 1000)
            var accepts = false
            let lock = AppLockService(defaults: defaults, now: { now }, authenticationEvaluator: { _ in accepts })
            precondition(lock.shouldPresentPrivacyCover(enabled: true)) // Cold start.
            let rejected = await lock.unlockFromPrivacyCover()
            precondition(!rejected && lock.requiresForegroundAuthentication)
            accepts = true
            let unlocked = await lock.unlockFromPrivacyCover()
            precondition(unlocked && !lock.shouldPresentPrivacyCover(enabled: true))
            lock.sceneDidEnterBackground()
            if delay != .immediately {
                now += 2
                precondition(!lock.shouldPresentPrivacyCover(enabled: true))
                lock.sceneDidBecomeActive()
                precondition(!lock.isLocked && !lock.shouldPresentPrivacyCover(enabled: true))
                lock.sceneDidEnterBackground()
                now += delay.interval - 1
                precondition(!lock.shouldPresentPrivacyCover(enabled: true))
                now += 1
            }
            // Protection must apply before the foreground callback runs.
            precondition(lock.requiresForegroundAuthentication)
            precondition(lock.shouldPresentPrivacyCover(enabled: true))
            accepts = false
            let beforeCallback = await lock.unlockFromPrivacyCover()
            precondition(!beforeCallback && lock.requiresForegroundAuthentication)
            lock.sceneDidBecomeActive()
            precondition(lock.isLocked && lock.shouldPresentPrivacyCover(enabled: true))
            precondition(!lock.shouldPresentPrivacyCover(enabled: false))
            precondition(!lock.shouldPresentPrivacyCover(enabled: true, deferredUntilBackground: true))
            precondition(lock.requiresForegroundAuthentication) // Deferral never unlocks.
            accepts = false
            let failed = await lock.unlockFromPrivacyCover()
            precondition(!failed && lock.shouldPresentPrivacyCover(enabled: true))
            accepts = true
            _ = await lock.unlockFromPrivacyCover()
            precondition(!lock.requiresForegroundAuthentication)
            let relaunched = AppLockService(defaults: defaults, now: { now }, authenticationEvaluator: { _ in true })
            precondition(relaunched.shouldPresentPrivacyCover(enabled: true)) // No persisted unlocked session.
            defaults.removePersistentDomain(forName: suite)
        }
        let suite = "AppBehavior.Security.Stale.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: "kassigner.security.appLockEnabled")
        var lock: AppLockService!
        lock = AppLockService(defaults: defaults, authenticationEvaluator: { _ in
            lock.sceneDidEnterBackground()
            return true
        })
        let stale = await lock.unlockFromPrivacyCover()
        precondition(!stale && lock.requiresForegroundAuthentication)
        lock.suspendPrivacyCoverForCurrentSession()
        precondition(!lock.shouldPresentPrivacyCover(enabled: true) && lock.requiresForegroundAuthentication)
        defaults.removePersistentDomain(forName: suite)
        for hidden in [false, true] {
            for phase in [ScenePhase.active, .inactive, .background] {
                precondition(AppLockService.shouldCoverContent(needsAuthentication: false, hidePreview: hidden, phase: phase)
                    == (hidden && phase != .active))
            }
        }
        print("Passed all three authentication delays, two-second resumes, exact expiry/first-frame guards, failed and stale authentication, cold-launch locking, cover deferral, and preview privacy")
    }
}
