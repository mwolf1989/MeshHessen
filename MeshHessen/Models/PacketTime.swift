import Foundation

/// Plausibility rule for a packet's `rx_time` (Windows `PacketHeardAt`).
enum PacketTime {
    /// 2020-01-01 00:00:00 UTC: radios without a valid clock stamp 0 or 1970.
    static let earliestPlausible: UInt32 = 1_577_836_800
    /// A radio clock ahead of ours by more than this is capped at `now`.
    static let maxFutureSkew: TimeInterval = 300

    /// The time the radio heard the packet, or `now` when `rx_time` is 0,
    /// before 2020 or more than five minutes in the future.
    nonisolated static func heardAt(rxTime: UInt32, now: Date) -> Date {
        guard rxTime >= earliestPlausible else { return now }
        let heard = Date(timeIntervalSince1970: TimeInterval(rxTime))
        return heard.timeIntervalSince(now) > maxFutureSkew ? now : heard
    }
}
