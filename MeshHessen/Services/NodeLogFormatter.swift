import Foundation

import SwiftProtobuf

/// Turns a LOGRADIO value (the node's own log, `LogRecord` protobuf; only sent with
/// `config.security.debug_log_api_enabled`) into one app log line: "[NODE] WARN source: message".
enum NodeLogFormatter {
    /// Nil for an empty or undecodable value.
    static func line(from data: Data) -> String? {
        guard !data.isEmpty, let record = try? Meshtastic_LogRecord(serializedBytes: data) else { return nil }
        return line(for: record)
    }

    static func line(for record: Meshtastic_LogRecord) -> String {
        let source = record.source.isEmpty ? "" : " \(record.source)"
        let message = record.message.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        return "[NODE] \(levelName(record.level))\(source): \(message)"
    }

    /// The legacy LOGRADIO characteristic (firmware < 2.5) may carry plain text instead of a record.
    static func plainTextLine(from data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
        else { return nil }
        return "[NODE] \(text)"
    }

    static func levelName(_ level: Meshtastic_LogRecord.Level) -> String {
        switch level {
        case .critical: return "CRIT"
        case .error: return "ERROR"
        case .warning: return "WARN"
        case .info: return "INFO"
        case .debug: return "DEBUG"
        case .trace: return "TRACE"
        default: return "LOG"
        }
    }
}
