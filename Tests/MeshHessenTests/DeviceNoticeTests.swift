import Foundation
import Testing

import SwiftProtobuf

@testable import MeshHessen

/// Device notices (`FromRadio.client_notification`): since firmware 2.8.3 every one carries a type, so the
/// client shows it in the UI language instead of only logging the firmware's English text.
@MainActor
@Suite("Device notices")
struct DeviceNoticeTests {
    private typealias NoticeType = Meshtastic_ClientNotification.NotificationType

    private static var typedCases: [NoticeType] {
        NoticeType.allCases.filter { $0 != .unset }
    }

    private func note(
        _ type: NoticeType,
        _ message: String,
        level: Meshtastic_LogRecord.Level = .warning
    ) -> Meshtastic_ClientNotification {
        var note = Meshtastic_ClientNotification()
        note.type = type
        note.message = message
        note.level = level
        return note
    }

    // MARK: - Texts

    @Test("Every notification type has a title and a text")
    func everyTypeHasText() {
        #expect(Self.typedCases.count == 49)
        for type in Self.typedCases {
            let entry = DeviceNoticeTexts.entry(for: type)
            #expect(entry?.title.isEmpty == false, "\(type): title missing")
            #expect(entry?.text.isEmpty == false, "\(type): text missing")
        }
        #expect(DeviceNoticeTexts.entry(for: .unset) == nil)
    }

    @Test("Every title and text has a German translation")
    func germanCoverage() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("MeshHessen/Localizable.xcstrings")
        let catalog = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        let strings = try #require(catalog["strings"] as? [String: Any])

        func german(_ key: String) -> String? {
            let entry = strings[key] as? [String: Any]
            let localizations = entry?["localizations"] as? [String: Any]
            let de = localizations?["de"] as? [String: Any]
            let unit = de?["stringUnit"] as? [String: Any]
            return unit?["value"] as? String
        }

        var keys = [DeviceNoticeTexts.genericTitle]
        for type in Self.typedCases {
            if let entry = DeviceNoticeTexts.entry(for: type) {
                keys.append(entry.title)
                keys.append(entry.text)
            }
        }
        let missing = keys.filter { german($0)?.isEmpty != false }
        #expect(missing.isEmpty, "No German text for: \(missing)")
    }

    // MARK: - Describe

    @Test("The firmware wording is the detail only where it names specifics")
    func detailOnlyForDetailTypes() {
        let dutyCycle = DeviceNotice(note(
            .dutyCycleLimitExceeded, "Duty cycle limit exceeded. You can send again in 12 mins"
        )).describe()
        #expect(dutyCycle.title == "Duty cycle limit reached")
        #expect(dutyCycle.detail.contains("12 mins"))

        let traceroute = DeviceNotice(note(.tracerouteRateLimited, "Traceroute rate limited")).describe()
        #expect(traceroute.title == "Traceroute rate limited")
        #expect(!traceroute.text.isEmpty)
        #expect(traceroute.detail.isEmpty)
    }

    @Test("Untyped and unknown notices show the firmware text under a generic title")
    func fallbackForUntypedNotices() {
        let untyped = DeviceNotice(note(.unset, "  Some old firmware text \n")).describe()
        #expect(untyped.title == "Notice from the device")
        #expect(untyped.text == "Some old firmware text")
        #expect(untyped.detail.isEmpty)

        let future = DeviceNotice(type: NoticeType(rawValue: 4242) ?? .unset, level: .warning, message: "Future")
        #expect(future.type == .UNRECOGNIZED(4242))
        let described = future.describe()
        #expect(described.title == "Notice from the device")
        #expect(described.text == "Future")
        #expect(described.detail.isEmpty)
    }

    @Test("Severity follows the level, progress types stay calm")
    func severity() {
        #expect(DeviceNotice(type: .mqttServerUnreachable, level: .error, message: "").severity == .error)
        #expect(DeviceNotice(type: .otaRebooting, level: .critical, message: "").severity == .error)
        #expect(DeviceNotice(type: .otaRebooting, level: .warning, message: "").severity == .info)
        #expect(DeviceNotice(type: .channelBlankPsk, level: .info, message: "").severity == .info)
        #expect(DeviceNotice(type: .channelBlankPsk, level: .warning, message: "").severity == .warning)
        #expect(DeviceNotice(type: .channelBlankPsk, level: .unset, message: "").severity == .warning)
    }

    // MARK: - Deduplication

    @Test("The same notice is shown at most once per 30 s")
    func deduplicator() {
        var deduplicator = DeviceNoticeDeduplicator()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = deduplicator.accept("2|limited", now: start)
        let repeated = deduplicator.accept("2|limited", now: start.addingTimeInterval(29))
        let otherMessage = deduplicator.accept("2|other", now: start.addingTimeInterval(29))
        let afterGap = deduplicator.accept("2|limited", now: start.addingTimeInterval(30))
        #expect(first)
        #expect(!repeated)
        #expect(otherMessage)
        #expect(afterGap)
    }

    @Test("Stale keys are pruned once more than 64 are remembered")
    func deduplicatorPrunes() {
        var deduplicator = DeviceNoticeDeduplicator()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<64 {
            _ = deduplicator.accept("old-\(index)", now: start)
        }
        #expect(deduplicator.lastSeen.count == 64)
        let accepted = deduplicator.accept("new", now: start.addingTimeInterval(60))
        #expect(accepted)
        #expect(deduplicator.lastSeen.keys.sorted() == ["new"])
    }

    @Test("A repeated notice inside 30 s does not replace the banner")
    func centreDeduplicates() {
        let notices = DeviceNoticeCenter()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        notices.receive(note(.tracerouteRateLimited, "limited"), now: start)
        let first = notices.current
        #expect(first?.title == "Traceroute rate limited")
        notices.receive(note(.tracerouteRateLimited, "limited"), now: start.addingTimeInterval(5))
        #expect(notices.current?.id == first?.id)
        notices.dismiss()
        #expect(notices.current == nil)
    }

    // MARK: - Interceptor (plan 038)

    @Test("An intercepted notice shows nothing, keeps its dedupe slot free and still reaches the firmware")
    func interceptor() {
        let notices = DeviceNoticeCenter()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var firmware: [String] = []
        var intercepted: [NoticeType] = []
        notices.interceptor = { note in
            intercepted.append(note.type)
            return note.type == .keyVerificationNumberRequest
        }
        let request = note(.keyVerificationNumberRequest, "Enter the number")

        AppCoordinator.fanOutClientNotification(request, firmware: { firmware.append($0) }, notices: notices)
        #expect(firmware == ["Enter the number"])
        #expect(intercepted == [.keyVerificationNumberRequest])
        #expect(notices.current == nil)

        notices.receive(request, now: start)
        #expect(notices.current == nil)

        notices.receive(note(.keyVerificationLicensedUnavailable, "Not in ham mode"), now: start)
        #expect(notices.current != nil)
        notices.dismiss()

        notices.interceptor = nil
        notices.receive(request, now: start.addingTimeInterval(1))
        #expect(notices.current?.title == "Key verification: enter the number")
    }

    // MARK: - Refused requests (plan 033)

    @Test("A rate-limited traceroute shows no refusal banner; other refusals do")
    func refusalSkip() {
        #expect(!DeviceNoticeCenter.showsRequestRefusal(kind: "Traceroute", error: .rateLimitExceeded))
        #expect(DeviceNoticeCenter.showsRequestRefusal(kind: "Traceroute", error: .noRoute))
        #expect(DeviceNoticeCenter.showsRequestRefusal(kind: "Position", error: .rateLimitExceeded))

        let notices = DeviceNoticeCenter()
        notices.showRequestRefused(nodeName: "Gipfel", kind: "Traceroute", error: .rateLimitExceeded)
        #expect(notices.current == nil)

        notices.showRequestRefused(nodeName: "Gipfel", kind: "Position", error: .rateLimitExceeded)
        #expect(notices.current?.severity == .warning)
        #expect(notices.current?.title == "Request to Gipfel refused")
        #expect(notices.current?.text == RoutingError.rateLimitExceeded.explanation)
        #expect(notices.current?.detail == "Position [RATE_LIMIT_EXCEEDED]")
    }

    // MARK: - Wiring

    @Test("A ClientNotification frame from the device reaches the banner")
    func frameReachesCentre() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-DeviceNoticeTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = MeshtasticProtocolService(telemetryDatabase: TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0
        ))
        service.appState = AppState()
        let notices = DeviceNoticeCenter()
        service.onClientNotification = { notices.receive($0) }

        try deliverNoticeFrame(note(.unset, "   "), to: service)
        #expect(notices.current == nil)

        try deliverNoticeFrame(note(.channelBlankPsk, "Channel 1 has a blank PSK"), to: service)
        #expect(notices.current?.title == "Channel has no encryption")
        #expect(notices.current?.detail == "Channel 1 has a blank PSK")
    }

    @Test("The firmware consumer gets the text before the banner, and the banner works without it")
    func fanOutOrder() {
        let notices = DeviceNoticeCenter()
        var order: [String] = []
        let dutyCycle = note(.dutyCycleLimitExceeded, "wait 3 mins")

        AppCoordinator.fanOutClientNotification(
            dutyCycle,
            firmware: { message in
                order.append(notices.current == nil ? "firmware:\(message)" : "firmware-after-banner")
            },
            notices: notices
        )
        if notices.current != nil { order.append("banner") }
        #expect(order == ["firmware:wait 3 mins", "banner"])

        let other = DeviceNoticeCenter()
        AppCoordinator.fanOutClientNotification(dutyCycle, firmware: nil, notices: other)
        #expect(other.current?.title == "Duty cycle limit reached")
    }

    private func deliverNoticeFrame(_ note: Meshtastic_ClientNotification, to service: MeshtasticProtocolService) throws {
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.clientNotification = note
        let payload = try fromRadio.serializedData()
        var frame = Data([0x94, 0xC3, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        frame.append(payload)
        service.onDataReceived(frame)
    }
}
