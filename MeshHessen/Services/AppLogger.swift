import Foundation

/// Application-wide rotating log (file + in-memory for Debug view)
final class AppLogger {
    static let shared = AppLogger()

    private let fileURL: URL
    private let queue = DispatchQueue(label: "logger", qos: .background)
    /// Serialises file appends of the background queue and `logSync`.
    private let writeLock = NSLock()
    private let maxFileSize: Int = 5 * 1024 * 1024  // 5 MB

    var logFileURL: URL { fileURL }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("MeshHessen", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("meshhessen.log")

        // Bug reports arrive as bare log files: say which build wrote them.
        log("=== MeshHessen started ===")
        log("Version: \(Self.describeBuild())")
        log("Log file: \(fileURL.path)")
        log("Crash reports (Swift runtime traps are not logged here): ~/Library/Logs/DiagnosticReports")
    }

    /// Log a message to file and optionally post to the debug view
    func log(_ message: String, debug: Bool = false) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(message)\n"

        queue.async {
            self.append(line)
        }

        // Post to AppState debug tab on main thread
        if debug {
            Task { @MainActor in
                // Truncate very long log lines to prevent UI issues
                let maxLength = 2000
                let displayMessage = message.count > maxLength ? String(message.prefix(maxLength)) + "..." : message
                NotificationCenter.default.post(
                    name: .appLogLine,
                    object: nil,
                    userInfo: ["line": "[\(ts)] \(displayMessage)"]
                )
            }
        }
    }

    /// Writes on the caller's thread (crash handler: the process may end right after).
    /// Queued lines that were not written yet may follow this one.
    func logSync(_ message: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        append("[\(ts)] \(message)\n")
    }

    /// Blocks until every queued line is on disk (quit). Not for the crash handler: it may run on the logger queue.
    func flush() {
        queue.sync {}
    }

    private func append(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        // Bounded: a crash on the logger queue itself must not deadlock `logSync`.
        guard writeLock.lock(before: Date().addingTimeInterval(1)) else { return }
        defer { writeLock.unlock() }
        rotateIfNeeded()
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileHandle.append(data, to: fileURL)
        } else {
            try? data.write(to: fileURL)
        }
    }

    private func rotateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? Int, size > maxFileSize
        else { return }
        let rotated = fileURL.deletingLastPathComponent()
            .appendingPathComponent("meshhessen.log.old")
        try? FileManager.default.removeItem(at: rotated)
        try? FileManager.default.moveItem(at: fileURL, to: rotated)
    }

    // MARK: - Build description

    /// App version, OS and architecture in one line, e.g.
    /// `v1.2.1 (42) | macOS 15.2 (Build 24C101) | arm64`.
    static func describeBuild(bundle: Bundle = .main, processInfo: ProcessInfo = .processInfo) -> String {
        let info = bundle.infoDictionary ?? [:]
        return describeBuild(
            version: info["CFBundleShortVersionString"] as? String,
            build: info["CFBundleVersion"] as? String,
            osVersion: processInfo.operatingSystemVersion,
            osVersionString: processInfo.operatingSystemVersionString,
            architecture: currentArchitecture
        )
    }

    static func describeBuild(
        version: String?,
        build: String?,
        osVersion: OperatingSystemVersion,
        osVersionString: String,
        architecture: String
    ) -> String {
        var app = "v\(version ?? "?")"
        if let build, !build.isEmpty { app += " (\(build))" }

        var os = "macOS \(osVersion.majorVersion).\(osVersion.minorVersion)"
        if osVersion.patchVersion > 0 { os += ".\(osVersion.patchVersion)" }
        // `operatingSystemVersionString` reads "Version 15.2 (Build 24C101)".
        if let range = osVersionString.range(of: #"Build [^)]+"#, options: .regularExpression) {
            os += " (\(osVersionString[range]))"
        }
        return "\(app) | \(os) | \(architecture)"
    }

    private static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    // MARK: - Crash logging

    /// Logs uncaught Objective-C exceptions (AppKit, Foundation) before the process ends.
    ///
    /// Swift runtime traps (`fatalError`, force-unwrapping nil, array index out of range) are
    /// signals, not exceptions, and are **not** caught here; macOS writes a crash report to
    /// `~/Library/Logs/DiagnosticReports` for those. Signal handlers are deliberately not
    /// installed: they are hard to keep async-signal-safe in Swift.
    static func installUncaughtExceptionHandler() {
        NSSetUncaughtExceptionHandler { exception in
            let symbols = exception.callStackSymbols.joined(separator: "\n")
            AppLogger.shared.logSync(
                "[FATAL] Uncaught exception: \(exception.name.rawValue), reason: \(exception.reason ?? "none")\n\(symbols)"
            )
        }
    }
}

extension Notification.Name {
    static let appLogLine = Notification.Name("MeshHessen.appLogLine")
}

extension FileHandle {
    /// Adds `data` at the end of an existing file.
    static func append(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }
}
