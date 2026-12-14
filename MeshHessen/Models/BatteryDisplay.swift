import Foundation

/// Battery values a node reported in its device metrics. `batteryLevel` is a non-optional
/// `UInt32` on the wire, so level 0 together with voltage 0 means "not reported".
struct BatteryReading: Equatable, Sendable {
    var level: UInt32
    var voltage: Float

    /// Nil when the node has reported neither a level nor a voltage.
    init?(level: UInt32, voltage: Float) {
        guard level > 0 || voltage > 0 else { return nil }
        self.level = level
        self.voltage = voltage
    }

    init?(node: NodeInfo) {
        self.init(level: node.batteryLevel, voltage: node.voltage)
    }

    /// The firmware reports 101 (MAGIC_USB_BATTERY_LEVEL) for "externally powered or no battery".
    var isExternallyPowered: Bool { level > 100 }
}

/// How low a battery is, for the header colour.
enum BatteryWarning: Equatable, Sendable {
    /// Below 50 % (amber).
    case low
    /// Below 20 % (red).
    case critical
}

/// Battery wording of the connection header (Windows `BatteryDisplay`).
enum BatteryDisplay {
    /// "🔌", "🔋 87 %", or "🔋 3.98 V" when only the voltage is known; empty when nothing was reported.
    static func headerText(level: UInt32, voltage: Float) -> String {
        guard let reading = BatteryReading(level: level, voltage: voltage) else { return "" }
        return headerText(reading)
    }

    static func headerText(_ reading: BatteryReading) -> String {
        if reading.isExternallyPowered { return "🔌" }
        if reading.level > 0 { return "🔋 \(reading.level) %" }
        return "🔋 " + String(format: "%.2f V", reading.voltage)
    }

    /// Amber below 50 %, red below 20 %; none for external power or an unknown level.
    static func warning(level: UInt32) -> BatteryWarning? {
        switch level {
        case 0, 101...: return nil
        case ..<20: return .critical
        case ..<50: return .low
        default: return nil
        }
    }

    /// Tooltip lines: power source or level, and the voltage when known.
    static func tooltip(_ reading: BatteryReading) -> String {
        var lines: [String] = []
        if reading.isExternallyPowered {
            lines.append(String(localized: "Connected node: external power"))
        } else if reading.level > 0 {
            lines.append(String(localized: "Connected node: battery \(Int(reading.level)) %"))
        }
        if reading.voltage > 0 {
            lines.append(String(localized: "Voltage: \(String(format: "%.2f", reading.voltage)) V"))
        }
        return lines.joined(separator: "\n")
    }
}
