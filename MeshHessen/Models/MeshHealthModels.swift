import Foundation

/// What the analyses behind the mesh health score need to know about the connected node.
struct MeshAnalysisContext: Sendable {
    /// Our own node once a connection reported it (0 = unknown, then nothing is filtered by node).
    var ownNodeId: UInt32 = 0
    /// Since when the client has been receiving in the current session (nil = not connected).
    var listeningSince: Date?
    /// Decoding limit of the node's modem settings, dB.
    var snrLimitDb = LoRaAirtime.defaultSnrLimitDb
    /// Transmit airtime the region allows, percent (100 = no limit).
    var dutyCyclePercent = 100.0
    /// Position for sunrise and sunset; 0/0 falls back to fixed hours.
    var latitude = 0.0
    var longitude = 0.0
    /// Start of the current analysis period (Unix seconds), 0 when the whole history counts.
    var epoch = 0.0
}

/// One of the six parts of the mesh health score.
enum MeshHealthPart: CaseIterable, Sendable {
    case pathCost, pathChange, reception, channel, radio, dutyCycle

    var weight: Double {
        switch self {
        case .pathCost: return MeshHealthThresholds.weightPathCost
        case .pathChange: return MeshHealthThresholds.weightPathChange
        case .reception: return MeshHealthThresholds.weightReception
        case .channel: return MeshHealthThresholds.weightChannel
        case .radio: return MeshHealthThresholds.weightRadio
        case .dutyCycle: return MeshHealthThresholds.weightDutyCycle
        }
    }
}

/// An operating condition that takes precedence over the colour of the score.
enum MeshHealthIssue: Equatable, Sendable {
    case receptionLost(currentPerHour: Double, usualPerHour: Double)
    case dutyCycleLimit(airtimePercent: Double, allowedPercent: Double)
    case transmitQueueOverflow(dropped: Int, hours: Double)

    var severity: TelemetryHealthState {
        switch self {
        case .receptionLost, .dutyCycleLimit: return .alert
        case .transmitQueueOverflow: return .warning
        }
    }
}

/// What a combination of readings points to. Hints colour nothing.
enum MeshHealthHint: Equatable, Sendable {
    case collisions(badPercent: Double, channelUtilization: Double)
    case badPacketsWithoutLoad(badPercent: Double, channelUtilization: Double)
    case relayOverload(dropped: Int, airtimePercent: Double)
    case remoteMesh(answered: Int, requests: Int)
    case mqttMasksRadio(radioPercent: Double, mqttPercent: Double)
    case reboots(Int)
}

/// Path cost 0…1 (higher = worse) from the link SNRs that traceroutes measured.
struct MeshHopCost: Equatable, Sendable {
    var cost = 0.0
    var samples = 0
    var medianSnr = 0.0
    /// The median above the decoding limit, dB.
    var marginDb = 0.0
    /// The weakest tenth of the readings above the decoding limit, dB.
    var p10MarginDb: Double?
    var weakestLink: WeakestLink?

    struct WeakestLink: Equatable, Sendable {
        /// The node that heard …
        var observer: UInt32
        /// … and the node it heard.
        var neighbor: UInt32
        var marginDb: Double
    }
}

/// Reception rate of our radio in packets per hour: usual level by day and night, and now.
struct MeshReceptionRate: Equatable, Sendable {
    var dayPerHour = 0.0
    var nightPerHour = 0.0
    var currentPerHour = 0.0
    /// False while the current window is too short to be compared.
    var hasCurrent = false
    var isDay = true

    var expectedPerHour: Double { isDay ? dayPerHour : nightPerHour }
    var isKnown: Bool { hasCurrent && expectedPerHour > 0 }
    /// Current against usual rate, capped at 1; 1 when nothing can be said.
    var ratio: Double { isKnown ? min(1, currentPerHour / expectedPerHour) : 1 }
}

/// The own radio as the firmware reports it in LocalStats. A value without data is nil.
struct MeshRadioHealth: Equatable, Sendable {
    var state: TelemetryHealthState = .noData
    var packetsRx = 0
    var badSharePercent: Double?
    var duplicateSharePercent: Double?
    var canceledRelaySharePercent: Double?
    /// Packets dropped in the window because the transmit queue was full.
    var txDropped = 0
    /// Time inside the window the counters actually cover, hours.
    var coveredHours = 0.0
    var reboots24h = 0
    var lastReport: Date?
    var noiseFloorNow: Double?
    var noiseFloorBaseline: Double?
    /// The node's own transmit airtime of the last hour, percent.
    var airUtilTx: Double?
    var dutyCyclePercent = 100.0

    var noiseRiseDb: Double? {
        guard let noiseFloorNow, let noiseFloorBaseline else { return nil }
        return noiseFloorNow - noiseFloorBaseline
    }

    /// Share of the duty-cycle allowance in use; nil without a limit or without a reading.
    var dutyShare: Double? {
        guard let airUtilTx, dutyCyclePercent > 0, dutyCyclePercent < 100 else { return nil }
        return airUtilTx / dutyCyclePercent
    }

    /// Penalty 0…1: the worse of bad packets and noise floor, nil when neither can be judged.
    var penalty: Double? {
        let bad = badSharePercent.map(MeshHealthThresholds.badSharePenalty)
        let noise = noiseRiseDb.map(MeshHealthThresholds.noiseRisePenalty)
        guard bad != nil || noise != nil else { return nil }
        return max(bad ?? 0, noise ?? 0)
    }
}

/// Channel utilization of one node inside the evaluation window.
struct MeshChannelUtilization: Equatable, Sendable {
    var nodeId: UInt32
    var median: Double
    var peak: Double
    var count: Int
    var ageMinutes: Int
}

/// Mesh health score (0…100, higher = better) with everything it rests on. It describes the radio
/// surroundings of the connected node, not the state of the whole mesh.
struct MeshHealthReport: Equatable, Sendable {
    var score = 0.0
    /// Never better than the worst entry of `issues`.
    var state: TelemetryHealthState = .noData
    /// What the weighted score alone gives.
    var scoreState: TelemetryHealthState = .noData
    /// Share of the score's weight that has data behind it, 0…1.
    var coverage = 0.0
    var missingParts: [MeshHealthPart] = []
    var issues: [MeshHealthIssue] = []
    var hints: [MeshHealthHint] = []

    var hopCost = MeshHopCost()
    var hasTraceroutes = false
    var routeChanges = 0
    var routeComparisons = 0
    var traceRequests = 0
    var traceAnswered = 0
    var snrLimitDb = LoRaAirtime.defaultSnrLimitDb

    var reception = MeshReceptionRate()
    /// Reception rate related to the time the radio could listen; nil with little own airtime.
    var receptionPerListeningHour: Double?

    /// Per node, highest first.
    var channelNodes: [MeshChannelUtilization] = []
    var channelUtilization: Double? {
        guard !channelNodes.isEmpty else { return nil }
        return channelNodes.reduce(0) { $0 + $1.median } / Double(channelNodes.count)
    }

    var radio = MeshRadioHealth()

    var observedDays = 0.0
    var directNeighbors = 0
    /// Set when the window was cut short because the node's radio settings changed then.
    var analysisSince: Date?
}

/// Median of the direct receptions of one node, against the decoding limit.
struct MeshNodeReserve: Equatable, Sendable {
    var medianSnr: Double
    var reserveDb: Double
    var samples: Int

    /// Steps of the Windows client's `SignalRating`: from 10 dB good, down to the limit marginal.
    var state: TelemetryHealthState {
        if reserveDb >= 10 { return .good }
        return reserveDb >= 0 ? .warning : .alert
    }
}
