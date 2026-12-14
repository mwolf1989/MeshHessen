import Foundation

/// Maps Mac input onto the device's input events for the display mirror's remote
/// control (port of the Windows client's `DisplayMirrorInput.cs`).
enum DisplayMirrorInput {
    // MARK: - Firmware input_broker_event codes (src/input/InputBroker.h)

    static let select: UInt32 = 10
    static let selectLong: UInt32 = 11
    static let up: UInt32 = 17
    static let down: UInt32 = 18
    static let left: UInt32 = 19
    static let right: UInt32 = 20
    static let back: UInt32 = 27
    static let userPress: UInt32 = 28
    static let anyKey: UInt32 = 0xFF
}
