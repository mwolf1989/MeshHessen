import Foundation

/// Logs messages to per-channel and per-DM log files in
/// `~/Library/Application Support/MeshHessen/logs/`.
///
/// Log format:  `[YYYY-MM-DD HH:mm:ss] sender: message`
///
/// The `load*` methods serve the one-time import into Core Data.
final class MessageLogger {
    static let shared = MessageLogger(isEnabled: { SettingsService.shared.messageHistoryEnabled })

    let logsDir: URL
    /// Nothing is written while the message history is turned off.
    private let isEnabled: () -> Bool
    private let queue = DispatchQueue(label: "msg-logger", qos: .background)

    /// Maximum lines kept per log file (older lines are trimmed on rotation).
    private let maxLinesPerFile = 5_000

    /// Maximum messages returned when loading history.
    private let defaultLoadLimit = 200

    // ISO-style formatter for log lines (includes date)
    private static let lineDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    init(logsDir: URL? = nil, isEnabled: @escaping () -> Bool = { true }) {
        self.isEnabled = isEnabled
        if let logsDir {
            self.logsDir = logsDir
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.logsDir = support.appendingPathComponent("MeshHessen/logs", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.logsDir, withIntermediateDirectories: true)
    }

    // MARK: - Write

    func logChannelMessage(_ msg: MessageItem) {
        guard isEnabled() else { return }
        let fileName = channelFileName(index: msg.channelIndex, name: msg.channelName)
        append(line: formatLine(msg), to: fileName)
    }

    func logDirectMessage(_ msg: MessageItem, partnerName: String, partnerNodeId: UInt32) {
        guard isEnabled() else { return }
        let fileName = dmFileName(partnerNodeId: partnerNodeId, partnerName: partnerName)
        append(line: formatLine(msg), to: fileName)
    }

    // MARK: - Read (load history)

    /// Loads the last `limit` channel messages from the log file.
    func loadChannelMessages(channelIndex: Int, channelName: String, limit: Int? = nil) -> [MessageItem] {
        let fileName = channelFileName(index: channelIndex, name: channelName)
        return loadMessages(from: fileName, channelIndex: channelIndex, channelName: channelName, limit: limit ?? defaultLoadLimit)
    }

    /// Loads the last `limit` DM messages from the log file.
    func loadDirectMessages(partnerNodeId: UInt32, partnerName: String, limit: Int? = nil) -> [MessageItem] {
        let fileName = dmFileName(partnerNodeId: partnerNodeId, partnerName: partnerName)
        return loadMessages(from: fileName, channelIndex: 0, channelName: "", limit: limit ?? defaultLoadLimit)
    }

    // MARK: - Delete

    /// Removes every legacy log for a channel, including files written before a
    /// channel rename. The serial logger queue ensures earlier appends finish first.
    @discardableResult
    func deleteChannelMessages(channelIndex: Int) -> Int {
        deleteLogFiles(withPrefix: "Channel_\(channelIndex)_")
    }

    /// Removes every legacy log for a direct-message partner, regardless of the
    /// display name that was part of the original file name.
    @discardableResult
    func deleteDirectMessages(partnerNodeId: UInt32) -> Int {
        deleteLogFiles(withPrefix: "DM_\(String(format: "%08x", partnerNodeId))_")
    }

    /// A DM partner moved to a new number (plan 037): its legacy logs are renamed
    /// `DM_<old>_* → DM_<new>_*`, so deleting the conversation finds them. A log the new number already has with the same name gets
    /// the old lines appended. Runs on the logger queue after earlier appends.
    @discardableResult
    func remapDirectMessageLogs(from old: UInt32, to new: UInt32) -> Int {
        guard old != new else { return 0 }
        let oldPrefix = "DM_\(String(format: "%08x", old))_"
        let newPrefix = "DM_\(String(format: "%08x", new))_"
        return queue.sync {
            let fileManager = FileManager.default
            guard let files = try? fileManager.contentsOfDirectory(atPath: logsDir.path) else { return 0 }
            var moved = 0
            for file in files where file.hasPrefix(oldPrefix) && file.hasSuffix(".log") {
                let source = logsDir.appendingPathComponent(file)
                let target = logsDir.appendingPathComponent(newPrefix + file.dropFirst(oldPrefix.count))
                do {
                    if fileManager.fileExists(atPath: target.path) {
                        let lines = try Data(contentsOf: source)
                        let handle = try FileHandle(forWritingTo: target)
                        handle.seekToEndOfFile()
                        handle.write(lines)
                        try handle.close()
                        try fileManager.removeItem(at: source)
                    } else {
                        try fileManager.moveItem(at: source, to: target)
                    }
                    moved += 1
                } catch {
                    AppLogger.shared.log("[History] Failed to re-file \(file): \(error.localizedDescription)")
                }
            }
            return moved
        }
    }

    /// Returns all DM log file names with their partner node IDs.
    /// Useful for discovering which conversations have history.
    func discoverDMLogFiles() -> [(nodeId: UInt32, name: String, fileName: String)] {
        var results: [(nodeId: UInt32, name: String, fileName: String)] = []
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: logsDir.path) else { return results }
        for file in files where file.hasPrefix("DM_") && file.hasSuffix(".log") {
            // DM_{8-hex}_{name}.log
            let stripped = String(file.dropFirst(3).dropLast(4)) // remove "DM_" and ".log"
            guard stripped.count > 9 else { continue } // at least 8 hex + "_"
            let hexPart = String(stripped.prefix(8))
            let namePart = String(stripped.dropFirst(9)) // skip hex + "_"
            guard let nodeId = UInt32(hexPart, radix: 16) else { continue }
            results.append((nodeId: nodeId, name: namePart, fileName: file))
        }
        return results
    }

    /// Returns all channel log file names with their indices.
    func discoverChannelLogFiles() -> [(index: Int, name: String, fileName: String)] {
        var results: [(index: Int, name: String, fileName: String)] = []
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: logsDir.path) else { return results }
        for file in files where file.hasPrefix("Channel_") && file.hasSuffix(".log") {
            // Channel_{index}_{name}.log
            let stripped = String(file.dropFirst(8).dropLast(4)) // remove "Channel_" and ".log"
            guard let underscoreIdx = stripped.firstIndex(of: "_") else { continue }
            let indexStr = String(stripped[stripped.startIndex..<underscoreIdx])
            let namePart = String(stripped[stripped.index(after: underscoreIdx)...])
            guard let index = Int(indexStr) else { continue }
            results.append((index: index, name: namePart, fileName: file))
        }
        return results
    }

    // MARK: - Rotation

    /// Trims a log file to `maxLinesPerFile` if it exceeds that limit.
    /// Called periodically (e.g. on app launch or after many writes).
    func rotateIfNeeded() {
        queue.async { [self] in
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(atPath: logsDir.path) else { return }
            for file in files where file.hasSuffix(".log") {
                let url = logsDir.appendingPathComponent(file)
                guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }
                if lines.count > maxLinesPerFile {
                    let trimmed = lines.suffix(maxLinesPerFile).joined(separator: "\n") + "\n"
                    try? trimmed.write(to: url, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    // MARK: - Private: file naming

    private func channelFileName(index: Int, name: String) -> String {
        let safeName = name.isEmpty ? "Channel_\(index)" : name
        return "Channel_\(index)_\(sanitize(safeName)).log"
    }

    private func dmFileName(partnerNodeId: UInt32, partnerName: String) -> String {
        "DM_\(String(format: "%08x", partnerNodeId))_\(sanitize(partnerName)).log"
    }

    // MARK: - Private: formatting

    private func formatLine(_ msg: MessageItem) -> String {
        let timestamp = Self.lineDateFormatter.string(from: Date())
        let sender = msg.from.components(separatedBy: .newlines).joined(separator: " ")
        return "[\(timestamp)] \(sender): \(Self.escapeLineBreaks(msg.message))\n"
    }

    /// One message is one line of the log: line breaks are written as `\n`.
    static func escapeLineBreaks(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: .newlines)
            .joined(separator: "\\n")
    }

    static func unescapeLineBreaks(_ text: String) -> String {
        var result = ""
        var isEscaped = false
        for character in text {
            if isEscaped {
                switch character {
                case "n": result.append("\n")
                case "\\": result.append("\\")
                default: result += "\\\(character)" // written before line breaks were escaped
                }
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else {
                result.append(character)
            }
        }
        return isEscaped ? result + "\\" : result
    }

    private func sanitize(_ name: String) -> String {
        name.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).inverted)
            .joined(separator: "_")
    }

    // MARK: - Private: file I/O

    private func append(line: String, to fileName: String) {
        let url = logsDir.appendingPathComponent(fileName)
        queue.async {
            guard let data = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: url.path) {
                if let fh = try? FileHandle(forWritingTo: url) {
                    fh.seekToEndOfFile()
                    fh.write(data)
                    try? fh.close()
                }
            } else {
                try? data.write(to: url)
            }
        }
    }

    private func deleteLogFiles(withPrefix prefix: String) -> Int {
        queue.sync {
            let fileManager = FileManager.default
            guard let files = try? fileManager.contentsOfDirectory(atPath: logsDir.path) else { return 0 }

            var deleted = 0
            for file in files where file.hasPrefix(prefix) && file.hasSuffix(".log") {
                let url = logsDir.appendingPathComponent(file)
                do {
                    try fileManager.removeItem(at: url)
                    deleted += 1
                } catch {
                    AppLogger.shared.log("[History] Failed to delete \(file): \(error.localizedDescription)")
                }
            }
            return deleted
        }
    }

    /// Parses log lines from a file and returns `MessageItem` instances.
    /// Format: `[YYYY-MM-DD HH:mm:ss] sender: message`
    ///
    /// Falls back to legacy format `[HH:mm:ss] sender: message` for older log files.
    private func loadMessages(from fileName: String, channelIndex: Int, channelName: String, limit: Int) -> [MessageItem] {
        let url = logsDir.appendingPathComponent(fileName)
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }

        let rawLines = content.components(separatedBy: "\n").filter { !$0.isEmpty }
        let linesToParse = rawLines.suffix(limit)

        var messages: [MessageItem] = []
        for line in linesToParse {
            guard let parsed = parseLine(line, channelIndex: channelIndex, channelName: channelName) else { continue }
            messages.append(parsed)
        }
        return messages
    }

    /// Parses a single log line into a `MessageItem`.
    ///
    /// Supported formats:
    /// - `[2026-02-22 14:30:05] UserName: Hello world`
    /// - `[14:30:05] UserName: Hello world`  (legacy, no date)
    private func parseLine(_ line: String, channelIndex: Int, channelName: String) -> MessageItem? {
        // Must start with '['
        guard line.hasPrefix("[") else { return nil }
        guard let closeBracket = line.firstIndex(of: "]") else { return nil }

        let timestampStr = String(line[line.index(after: line.startIndex)..<closeBracket])

        // After "] " comes "sender: message"
        let afterBracket = line.index(closeBracket, offsetBy: 2, limitedBy: line.endIndex) ?? line.endIndex
        let rest = String(line[afterBracket...])

        guard let colonIdx = rest.firstIndex(of: ":") else { return nil }
        let sender = String(rest[rest.startIndex..<colonIdx]).trimmingCharacters(in: .whitespaces)
        let messageStart = rest.index(colonIdx, offsetBy: 2, limitedBy: rest.endIndex) ?? rest.index(after: colonIdx)
        let messageText = Self.unescapeLineBreaks(
            String(rest[messageStart...]).trimmingCharacters(in: .whitespaces)
        )

        // Extract display time: use just the time portion for display
        let displayTime: String
        if timestampStr.count > 10 {
            // "YYYY-MM-DD HH:mm:ss" → extract "HH:mm:ss"
            displayTime = String(timestampStr.suffix(8))
        } else {
            // Legacy "HH:mm:ss"
            displayTime = timestampStr
        }

        return MessageItem(
            time: displayTime,
            from: sender,
            fromId: 0,      // not recoverable from log
            toId: 0,         // not recoverable from log
            message: messageText,
            channelIndex: channelIndex,
            channelName: channelName
        )
    }
}
