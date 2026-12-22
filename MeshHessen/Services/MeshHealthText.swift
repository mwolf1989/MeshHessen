import Foundation

/// The texts behind the mesh health score, shared by the status strip and the dashboard widget.
/// A part without data is named as such instead of showing a zero, and what is only an indication
/// is worded as one. Numbers are formatted first, so the texts themselves only hold strings.
enum MeshHealthText {
    typealias NodeName = (UInt32) -> String?

    // MARK: - Whole report

    /// Tooltip of the mesh health score: first what must not be averaged away, then each part,
    /// then what the value stands on and what it is about.
    static func summary(_ report: MeshHealthReport, now: Date = Date(), nameOf: NodeName) -> String {
        var lines = [scoreLine(report)]
        lines += report.issues.sorted { $0.severity > $1.severity }.map { "⚠ " + text(for: $0) }
        if report.scoreState != .noData, !report.missingParts.isEmpty {
            let parts = report.missingParts.map(name(of:)).joined(separator: ", ")
            lines.append(String(localized: "Without data and therefore not in the value: \(parts)"))
        }
        lines += pathLines(report, nameOf: nameOf)
        lines += receptionLines(report)
        lines += channelLines(report, nameOf: nameOf)
        lines += radioLines(report.radio, now: now)
        if !report.hints.isEmpty {
            lines.append(String(localized: "Hints from the readings taken together:"))
            lines += report.hints.map { "• " + text(for: $0) }
        }
        lines += basisLines(report)
        return lines.joined(separator: "\n")
    }

    /// "Mesh Health: 94 %, data coverage 35 %". The score comes from the parts that have data; the
    /// coverage says how much of its weight that is.
    static func scoreLine(_ report: MeshHealthReport) -> String {
        guard report.scoreState != .noData else { return String(localized: "Mesh Health: no data") }
        let score = percent(report.score)
        let coverage = percent(report.coverage * 100)
        return String(localized: "Mesh Health: \(score), data coverage \(coverage)")
    }

    static func reserve(_ reserve: MeshNodeReserve) -> String {
        let value = decibel(reserve.reserveDb)
        return String(localized: "\(value) reserve")
    }

    // MARK: - Parts

    static func name(of part: MeshHealthPart) -> String {
        switch part {
        case .pathCost: return String(localized: "path quality")
        case .pathChange: return String(localized: "path changes")
        case .reception: return String(localized: "reception rate")
        case .channel: return String(localized: "channel utilization")
        case .radio: return String(localized: "own radio")
        case .dutyCycle: return String(localized: "own airtime")
        }
    }

    private static func pathLines(_ report: MeshHealthReport, nameOf: NodeName) -> [String] {
        var lines: [String] = []
        let cost = report.hopCost
        if !report.hasTraceroutes {
            lines.append(String(localized: "Paths: no traceroute data in the window"))
        } else if cost.samples == 0 {
            lines.append(String(localized: "Radio links: no SNR readings in the window"))
        } else {
            let median = decibel(cost.medianSnr)
            let margin = decibel(cost.marginDb)
            let limit = decibel(report.snrLimitDb)
            let count = whole(cost.samples)
            lines.append(String(localized: "Radio links: median \(median), that is \(margin) above the decoding limit of \(limit) (readings: \(count))"))
        }
        if cost.samples > 1, let weakest = cost.weakestLink {
            let link = "\(node(weakest.neighbor, nameOf)) → \(node(weakest.observer, nameOf))"
            let margin = decibel(weakest.marginDb)
            lines.append(String(localized: "Weakest link: \(link), reserve \(margin)"))
        }
        if report.routeComparisons > 0 {
            let changes = whole(report.routeChanges)
            let comparisons = whole(report.routeComparisons)
            lines.append(String(localized: "Path changes: \(changes) of \(comparisons) consecutive traceroutes"))
        }
        if report.traceRequests > 0 {
            let answered = whole(report.traceAnswered)
            let requests = whole(report.traceRequests)
            lines.append(String(localized: "Traceroutes: \(answered) of \(requests) answered"))
        }
        return lines
    }

    private static func receptionLines(_ report: MeshHealthReport) -> [String] {
        let reception = report.reception
        guard reception.isKnown else {
            return [String(localized: "Reception rate: no comparison possible yet (too little history, or not connected long enough)")]
        }
        let current = perHour(reception.currentPerHour)
        let usual = perHour(reception.expectedPerHour)
        var lines = [
            reception.isDay
                ? String(localized: "Reception rate: \(current), usual by day \(usual)")
                : String(localized: "Reception rate: \(current), usual by night \(usual)")
        ]
        if let corrected = report.receptionPerListeningHour {
            let rate = perHour(corrected)
            lines.append(String(localized: "Related to the time the radio could listen: \(rate)"))
        }
        return lines
    }

    private static func channelLines(_ report: MeshHealthReport, nameOf: NodeName) -> [String] {
        guard let average = report.channelUtilization else {
            return [String(localized: "Channel utilization: no reading from the last 3 hours")]
        }
        let value = percent(average, digits: 1)
        let count = whole(report.channelNodes.count)
        let nodes = report.channelNodes.prefix(5).map { entry in
            "  \(node(entry.nodeId, nameOf)): \(percent(entry.median, digits: 1))"
        }
        return [String(localized: "Channel utilization: \(value) (own node and direct neighbors, nodes with a reading: \(count))")]
            + nodes
    }

    static func radioLines(_ radio: MeshRadioHealth, now: Date) -> [String] {
        var lines: [String] = []
        if let bad = radio.badSharePercent {
            let share = percent(bad)
            let received = whole(radio.packetsRx)
            lines.append(String(localized: "Bad packets: \(share) of \(received) received"))
        }
        if let noise = radio.noiseFloorNow {
            let current = "\(whole(Int(noise.rounded()))) dBm"
            if let baseline = radio.noiseFloorBaseline {
                let usual = "\(whole(Int(baseline.rounded()))) dBm"
                lines.append(String(localized: "Noise floor: \(current), usual \(usual)"))
            } else {
                lines.append(String(localized: "Noise floor: \(current) (no usual value to compare with yet)"))
            }
        }
        if let duplicates = radio.duplicateSharePercent {
            let share = percent(duplicates)
            lines.append(String(localized: "Heard more than once: \(share) of the packets"))
        }
        if let canceled = radio.canceledRelaySharePercent {
            let share = percent(canceled)
            lines.append(String(localized: "Canceled relays: \(share) (another node was faster)"))
        }
        if let airtime = radio.airUtilTx {
            let own = percent(airtime, digits: 1)
            if radio.dutyShare != nil {
                let allowed = percent(radio.dutyCyclePercent, digits: 1)
                lines.append(String(localized: "Own airtime: \(own) of an allowed \(allowed) per hour"))
            } else {
                lines.append(String(localized: "Own airtime: \(own) (no duty-cycle limit in this region)"))
            }
        }
        if radio.reboots24h > 0 {
            let count = whole(radio.reboots24h)
            lines.append(String(localized: "Reboots of the radio in 24 hours: \(count)"))
        }
        if lines.isEmpty {
            return [String(localized: "Own radio: no readings yet. The shares need two reports, about five minutes apart.")]
        }
        // A value that stopped moving is not a good value.
        if let last = radio.lastReport, now.timeIntervalSince(last) >= 20 * 60 {
            let minutes = whole(Int(now.timeIntervalSince(last) / 60))
            lines.append(String(localized: "Stale: the last report of the radio is \(minutes) min old"))
        }
        return lines
    }

    private static func basisLines(_ report: MeshHealthReport) -> [String] {
        var lines: [String] = []
        if report.scoreState != .noData {
            let days = number(report.observedDays, digits: 1)
            let neighbors = whole(report.directNeighbors)
            lines.append(String(localized: "Data basis: recorded over \(days) days, direct neighbors in the window: \(neighbors)"))
        }
        if let since = report.analysisSince {
            let date = since.formatted(date: .abbreviated, time: .shortened)
            lines.append(String(localized: "Evaluated only from \(date) on: the node got other radio settings then, older readings are not comparable."))
        }
        lines.append(String(localized: "The value describes the radio surroundings of the connected node, not the state of the whole mesh."))
        return lines
    }

    // MARK: - Issues and hints

    static func text(for issue: MeshHealthIssue) -> String {
        switch issue {
        case .receptionLost(let currentRate, let usualRate):
            let current = perHour(currentRate)
            let usual = perHour(usualRate)
            return String(localized: "Radio reception has failed: currently \(current), usual are \(usual).")
        case .dutyCycleLimit(let airtime, let limit):
            let own = percent(airtime, digits: 1)
            let allowed = percent(limit, digits: 1)
            return String(localized: "Own airtime at the duty-cycle limit: \(own) of an allowed \(allowed).")
        case .transmitQueueOverflow(let dropped, let coveredHours):
            let count = whole(dropped)
            let hours = number(coveredHours, digits: 1)
            return String(localized: "The transmit queue is overflowing. Dropped packets in \(hours) h: \(count).")
        }
    }

    static func text(for hint: MeshHealthHint) -> String {
        switch hint {
        case .collisions(let badPercent, let utilization):
            let bad = percent(badPercent)
            let channel = percent(utilization)
            return String(localized: "\(bad) bad packets at \(channel) channel utilization: probably collisions.")
        case .badPacketsWithoutLoad(let badPercent, let utilization):
            let bad = percent(badPercent)
            let channel = percent(utilization)
            return String(localized: "\(bad) bad packets at only \(channel) channel utilization: collisions hardly explain that. Weak signals, an interferer or the receiver are possible.")
        case .relayOverload(let dropped, let airtime):
            let count = whole(dropped)
            let own = percent(airtime, digits: 1)
            return String(localized: "\(count) dropped sends at \(own) own airtime: the node may be overloaded as a relay.")
        case .remoteMesh(let answeredCount, let requestCount):
            let answered = whole(answeredCount)
            let requests = whole(requestCount)
            return String(localized: "Only \(answered) of \(requests) traceroutes answered while your own reception is unremarkable: the problem is more likely in remote parts of the mesh or at the target.")
        case .mqttMasksRadio(let radioPercent, let mqttPercent):
            let radio = percent(radioPercent)
            let mqtt = percent(mqttPercent)
            return String(localized: "Radio delivers \(radio) of the usual packets, MQTT \(mqtt): the node currently depends on the MQTT path.")
        case .reboots(let rebootCount):
            let count = whole(rebootCount)
            return String(localized: "The radio rebooted \(count) times in 24 hours: check the power supply.")
        }
    }

    // MARK: - Numbers

    private static func node(_ id: UInt32, _ nameOf: NodeName) -> String {
        if let name = nameOf(id), !name.isEmpty { return name }
        return String(format: "!%08x", id)
    }

    private static func whole(_ value: Int) -> String { value.formatted() }

    private static func number(_ value: Double, digits: Int) -> String {
        value.formatted(.number.precision(.fractionLength(digits)))
    }

    private static func percent(_ value: Double, digits: Int = 0) -> String {
        number(value, digits: digits) + " %"
    }

    private static func decibel(_ value: Double) -> String { number(value, digits: 1) + " dB" }

    private static func perHour(_ value: Double) -> String {
        let count = number(value, digits: 1)
        return String(localized: "\(count) packets/h")
    }
}
