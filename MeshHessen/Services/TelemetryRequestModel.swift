import Foundation
import Observation

/// The "Request Now" buttons of a node's telemetry window: what was asked, and what became of it.
/// Buttons that ask for the same thing share one state, so only one request goes on the air.
@Observable
@MainActor
final class TelemetryRequestModel {
    enum Status: Equatable {
        case waiting(since: Date)
        case answered(Date)
        case unanswered
        case refused(String)
        case notSent
    }

    /// An answer over several hops takes a while, and the firmware delays some of them.
    static let answerTimeout: TimeInterval = 90
    /// The firmware takes one telemetry packet from an app every ten seconds, whichever node it is for,
    /// and refuses the next one. One second more, so that a request right after the pause gets through.
    static let telemetryPause: TimeInterval = 11

    private(set) var statuses: [NodeInfoRequestType: Status] = [:]
    /// Seconds until the radio takes the next telemetry request.
    private(set) var pause = 0
    @ObservationIgnored private var marks: [NodeInfoRequestType: Double] = [:]
    @ObservationIgnored private var isSending = false

    func isWaiting(for type: NodeInfoRequestType) -> Bool {
        if case .waiting = statuses[type] { return true }
        return false
    }

    /// `lastRequest` counts requests from anywhere in the app, also automatic ones.
    func updatePause(lastRequest: Date?, now: Date = Date()) {
        let rest = lastRequest.map { Self.telemetryPause - now.timeIntervalSince($0) } ?? 0
        // A clock set back must not lock the buttons for longer than one pause.
        let seconds = Int(min(Self.telemetryPause, max(0, rest)).rounded(.up))
        if pause != seconds { pause = seconds }
    }

    func request(
        _ type: NodeInfoRequestType,
        now: Date = Date(),
        mark: () async -> Double,
        send: () async -> Bool
    ) async {
        guard !isSending, !isWaiting(for: type), pause == 0 || !type.sharesTelemetryLimit else { return }
        isSending = true
        defer { isSending = false }
        statuses[type] = .waiting(since: now)
        // Taken before sending: a direct neighbor may answer at once.
        marks[type] = await mark()
        if await !send() { statuses[type] = .notSent }
    }

    /// Looks for answers. Returns true when one has arrived.
    func checkAnswers(
        now: Date = Date(),
        hasAnswer: (NodeInfoRequestType, Double) async -> Bool
    ) async -> Bool {
        var arrived = false
        for (type, status) in statuses {
            guard case .waiting(let since) = status, let mark = marks[type] else { continue }
            let answered = await hasAnswer(type, mark)
            // A refusal may have come in meanwhile.
            guard statuses[type] == status else { continue }
            if answered {
                statuses[type] = .answered(now)
                arrived = true
            } else if now.timeIntervalSince(since) >= Self.answerTimeout {
                statuses[type] = .unanswered
            }
        }
        return arrived
    }

    func noteRefusal(_ refusal: RequestRefusal) {
        for type in statuses.keys where isWaiting(for: type) && type.displayName == refusal.kind {
            statuses[type] = .refused(refusal.reason)
        }
    }
}
