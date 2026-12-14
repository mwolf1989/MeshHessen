import Foundation

/// Pacing of the auto-reconnect loop (same numbers as the Windows client).
///
/// The pause before the first attempt grows with the number of recent Bluetooth drops, so a
/// link that keeps failing gets a breather instead of a reconnect storm; the gap between failed
/// attempts grows after a few quick tries (a rebooting node answers within seconds, a node that
/// is gone for minutes is not helped by hammering). Pure functions; all values in seconds.
enum ReconnectBackoff {
    /// Attempts the loop makes before it gives up (≈ 7 minutes in total).
    static let maxAttempts = 15
    /// Quick attempts (3 s apart) before the gap starts doubling — covers a device reboot.
    static let quickAttempts = 5

    static let quickRetry = 3
    static let maxRetry = 60
    static let baseInitialDelay = 5
    static let maxInitialDelay = 60

    /// Window in which unexpected Bluetooth drops count towards the initial delay.
    static let dropWindow: TimeInterval = 10 * 60

    /// Pause before the first attempt: 5 s for the first two drops in the window (a reboot needs
    /// that long anyway), then 10 s more per additional recent drop, capped at 60 s.
    static func initialDelay(recentDrops: Int) -> Int {
        let extra = max(0, recentDrops - 2)
        return min(baseInitialDelay + 10 * extra, maxInitialDelay)
    }

    /// Pause after attempt `failedAttempt` (1-based) failed: 3 s for the first `quickAttempts`,
    /// then 6, 12, 24, 48 s, capped at 60 s.
    static func retryDelay(failedAttempt: Int) -> Int {
        guard failedAttempt > quickAttempts else { return quickRetry }
        let doublings = failedAttempt - quickAttempts  // 1 → 6 s, 2 → 12 s, …
        guard doublings < 8 else { return maxRetry }
        return min(quickRetry << doublings, maxRetry)
    }

    /// Wait before attempt `attempt` (1-based): the initial delay for the first, the retry delay
    /// of the previous attempt otherwise.
    static func delay(forAttempt attempt: Int, recentDrops: Int) -> Int {
        attempt <= 1 ? initialDelay(recentDrops: recentDrops) : retryDelay(failedAttempt: attempt - 1)
    }
}
