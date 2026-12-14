import AppKit
import Foundation
import Observation
import UserNotifications

import SwiftProtobuf

/// What the banner under the connection status shows.
struct DeviceNoticePresentation: Identifiable, Equatable {
    let id = UUID()
    let severity: DeviceNoticeSeverity
    let title: String
    let text: String
    /// Firmware wording or request details below the text; empty = none.
    let detail: String
}

/// Keeps the same notice from flapping: one channel warning per channel write, a tracker announcing its
/// sleep on every interval.
struct DeviceNoticeDeduplicator {
    static let repeatGap: TimeInterval = 30
    /// Above this many remembered keys, stale ones are pruned.
    static let pruneThreshold = 64

    private(set) var lastSeen: [String: Date] = [:]

    /// True when `key` was not accepted within the last `repeatGap` seconds (and remembers it).
    mutating func accept(_ key: String, now: Date) -> Bool {
        if let last = lastSeen[key], now.timeIntervalSince(last) < Self.repeatGap {
            return false
        }
        lastSeen[key] = now
        if lastSeen.count > Self.pruneThreshold {
            lastSeen = lastSeen.filter { now.timeIntervalSince($0.value) <= Self.repeatGap }
        }
        return true
    }
}

/// The one notice surface of the main window: the firmware's own notices (`ClientNotification`), refused
/// requests (plan 033) and later node renumbering (plan 037). Shows one banner at a time that clears itself.
@MainActor
@Observable
final class DeviceNoticeCenter {
    private(set) var current: DeviceNoticePresentation?

    /// Returns true to swallow a notice before it is deduplicated or shown (plan 038: the key-verification
    /// dialog owns the `keyVerification*` types while it runs).
    @ObservationIgnored var interceptor: ((Meshtastic_ClientNotification) -> Bool)?

    @ObservationIgnored private var deduplicator = DeviceNoticeDeduplicator()
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored private let infoDuration: Duration
    @ObservationIgnored private let otherDuration: Duration

    init(infoDuration: Duration = .seconds(8), otherDuration: Duration = .seconds(15)) {
        self.infoDuration = infoDuration
        self.otherDuration = otherDuration
    }

    // MARK: - Device notices

    func receive(_ note: Meshtastic_ClientNotification, now: Date = Date()) {
        let notice = DeviceNotice(note)
        if notice.type == .unset && notice.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return
        }
        if interceptor?(note) == true { return }
        guard deduplicator.accept(notice.dedupeKey, now: now) else { return }

        let (title, text, detail) = notice.describe()
        show(severity: notice.severity, title: title, text: text, detail: detail)

        guard !(NSApp?.isActive ?? false), SettingsService.shared.messageNotificationsEnabled else { return }
        let body = detail.isEmpty ? text : "\(text)\n\(detail)".trimmingCharacters(in: .whitespacesAndNewlines)
        let identifier = "mh-device-notice-\(notice.dedupeKey.hashValue)"
        Task { await Self.postSystemNotification(identifier: identifier, title: title, body: body) }
    }

    // MARK: - Refused requests

    /// The firmware announces a rate-limited traceroute itself (typed notice since 2.8.3), so the
    /// NAK for it shows no second banner (as on Windows). `kind` is the protocol's request kind.
    nonisolated static func showsRequestRefusal(kind: String, error: RoutingError) -> Bool {
        !(kind == "Traceroute" && error == .rateLimitExceeded)
    }

    /// One of our own requests came back with a NAK (e.g. RATE_LIMIT_EXCEEDED on firmware 2.8.3).
    func showRequestRefused(nodeName: String, kind: String, error: RoutingError) {
        guard Self.showsRequestRefusal(kind: kind, error: error) else { return }
        show(
            severity: .warning,
            title: String(localized: "Request to \(nodeName) refused"),
            text: error.explanation,
            detail: "\(kind) [\(error.wireName)]"
        )
    }

    // MARK: - Presentation

    /// Shows a banner and restarts its timer (8 s for info, 15 s otherwise unless `duration` is given).
    func show(
        severity: DeviceNoticeSeverity,
        title: String,
        text: String,
        detail: String = "",
        duration: Duration? = nil
    ) {
        let presentation = DeviceNoticePresentation(severity: severity, title: title, text: text, detail: detail)
        current = presentation
        hideTask?.cancel()
        let delay = duration ?? (severity == .info ? infoDuration : otherDuration)
        let id = presentation.id
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            // A cancelled sleep returns at once; the id check keeps a newer banner up.
            guard !Task.isCancelled, let self, self.current?.id == id else { return }
            self.current = nil
        }
    }

    func dismiss() {
        hideTask?.cancel()
        hideTask = nil
        current = nil
    }

    // MARK: - System notification

    private nonisolated static func postSystemNotification(identifier: String, title: String, body: String) async {
        // UNUserNotificationCenter traps outside an app bundle (e.g. `swift test`).
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        guard await MessageNotificationService.isAuthorized(center) else {
            AppLogger.shared.log("[Notifications] Device notice notification not authorized", debug: true)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        do {
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        } catch {
            AppLogger.shared.log(
                "[Notifications] Device notice notification failed: \(error.localizedDescription)",
                debug: true
            )
        }
    }
}
