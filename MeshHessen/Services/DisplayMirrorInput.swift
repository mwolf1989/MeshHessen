import Foundation
import SwiftUI

/// Maps Mac input onto the device's input events for the display mirror's remote
/// control (port of the Windows client's `DisplayMirrorInput.cs`, as the Android
/// app's mirror does it): arrow keys / Return / Escape are navigation codes, typed
/// text and Delete / Tab travel as characters (`anyKey` + `kb_char`), a click on
/// the mirrored image is a touch at panel coordinates.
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

    /// LVGL's backspace and next-focus key values, sent as characters so a text
    /// field deletes / moves on instead of the UI navigating back.
    static let charBackspace: UInt32 = 8
    static let charTab: UInt32 = 9

    /// One input event for the device.
    struct Event: Equatable, Sendable {
        let eventCode: UInt32
        var kbChar: UInt32 = 0
        var touchX: UInt32 = 0
        var touchY: UInt32 = 0
    }

    // MARK: - Keys

    /// Navigation event for a key, or nil when the key is not one.
    static func navigationEvent(for key: KeyEquivalent) -> UInt32? {
        switch key.character {
        case KeyEquivalent.upArrow.character: return up
        case KeyEquivalent.downArrow.character: return down
        case KeyEquivalent.leftArrow.character: return left
        case KeyEquivalent.rightArrow.character: return right
        case KeyEquivalent.return.character: return select
        case KeyEquivalent.escape.character: return back
        default: return nil
        }
    }

    /// Character a control key stands for (Delete = backspace, Tab), or nil.
    static func controlChar(for key: KeyEquivalent) -> UInt32? {
        switch key.character {
        case KeyEquivalent.delete.character, "\u{7F}": return charBackspace // AppKit's Delete is DEL
        case KeyEquivalent.tab.character: return charTab
        default: return nil
        }
    }

    /// Unicode code points of typed text. Control characters and DEL are dropped
    /// (Return, Delete and Tab are sent from the key itself), and so are AppKit's
    /// function-key characters (U+F700–U+F8FF: arrows, F-keys, Home …).
    static func codePoints(_ text: String) -> [UInt32] {
        text.unicodeScalars
            .map(\.value)
            .filter { $0 >= 32 && $0 != 127 && !(0xF700...0xF8FF).contains($0) }
    }

    /// What one key press sends to the device; nil when the press is not for the
    /// device. ⌘ and ⌃ chords always stay with the Mac (⌘W, ⌘Q …). ⌥ is not
    /// filtered for typed text — German layouts need it for @ € [ ] { } | \ ~ —
    /// only navigation and control keys require it to be up (as on Windows).
    static func events(
        for key: KeyEquivalent,
        characters: String,
        modifiers: EventModifiers
    ) -> [Event]? {
        guard modifiers.isDisjoint(with: [.command, .control]) else { return nil }
        if !modifiers.contains(.option) {
            if let navigation = navigationEvent(for: key) {
                return [Event(eventCode: navigation)]
            }
            // The characters are checked too, in case the key arrives without the
            // matching KeyEquivalent (Delete reports "\u{7F}", Tab "\t").
            if let control = controlChar(for: key)
                ?? characters.first.flatMap({ controlChar(for: KeyEquivalent($0)) }) {
                return [Event(eventCode: anyKey, kbChar: control)]
            }
        }
        let typed = codePoints(characters)
        guard !typed.isEmpty else { return nil }
        return typed.map { Event(eventCode: anyKey, kbChar: $0) }
    }

    // MARK: - Clicks

    /// Scales a position on the rendered (scaled) mirror image back to panel pixels,
    /// clamped to the panel. nil when the image has no size yet.
    static func toPanel(
        x: Double,
        y: Double,
        renderWidth: Double,
        renderHeight: Double,
        panelWidth: Int,
        panelHeight: Int
    ) -> (x: UInt32, y: UInt32)? {
        guard renderWidth > 0, renderHeight > 0, panelWidth > 0, panelHeight > 0,
              x.isFinite, y.isFinite else { return nil }
        func clamp(_ value: Double, _ size: Int) -> UInt32 {
            UInt32(min(max(value.rounded(.towardZero), 0), Double(size - 1)))
        }
        return (
            clamp(x / renderWidth * Double(panelWidth), panelWidth),
            clamp(y / renderHeight * Double(panelHeight), panelHeight)
        )
    }
}
