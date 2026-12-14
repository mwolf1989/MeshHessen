import Foundation

/// What happens to an incoming direct message whose chat the user hid or deleted
/// (Windows `ShouldShowDmSidebar` and the rx_time gate before it).
///
/// Hiding drops only the sidebar row. A packet the radio heard after the hide brings the
/// chat back. A reconnect replay with an older or missing rx_time must not: stored as
/// "now" it would look new and refill a chat the user deleted.
enum HiddenChatPolicy {
    enum Decision: Equatable {
        /// The chat is not hidden.
        case show
        /// Heard after the hide: show the chat again and highlight the message.
        case unhide
        /// Heard before the hide, or a replay: neither stored nor notified.
        case drop
    }

    /// - Parameters:
    ///   - hiddenAt: when the chat was hidden or deleted; nil = not hidden.
    ///   - rxTime: the packet's raw `rx_time`.
    ///   - alreadyStored: the message history already holds this packet.
    static func decide(hiddenAt: Date?, rxTime: UInt32, alreadyStored: Bool, now: Date) -> Decision {
        guard let hiddenAt else { return .show }
        guard rxTime >= PacketTime.earliestPlausible else {
            // No usable clock: it cannot be proven older than the hide. Unless the history
            // already has it (a true replay) it counts as heard now; dropping would lose it.
            return alreadyStored ? .drop : .unhide
        }
        let heardAt = MessageNotificationService.messageDate(rxTime: rxTime, now: now)
        return heardAt > hiddenAt ? .unhide : .drop
    }
}
