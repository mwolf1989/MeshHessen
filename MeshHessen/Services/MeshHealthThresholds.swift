import Foundation

/// Every limit behind the mesh health score in one place, ported from the Windows client's
/// `MeshHealthThresholds.cs`. The values were checked there against 80 days of recordings of one
/// station on ShortSlow. That is one site, not a survey: they are named here so they can be
/// corrected when more field data says otherwise.
enum MeshHealthThresholds {
    // MARK: - Paths

    /// Margin above the decoding limit (dB) from which a link counts as fully good.
    static let fullMarginDb = 15.0
    /// Scatter of one link between traceroutes (variance in dB²) that counts as fully unsteady.
    static let fullLinkVariance = 50.0
    /// Path cost up to which the paths count as unremarkable.
    static let pathWarning = 0.3
    static let pathChangeMinComparisons = 4

    // MARK: - Reception rate

    /// Down to this share of the usual rate nothing is deducted.
    static let rxTolerance = 0.7
    /// Below this share the reception counts as low.
    static let rxLow = 0.4
    /// At or below this share of the usual rate it counts as a reception failure.
    static let rxCritical = 0.1

    /// Penalty 0…1 for a reception rate at `ratio` of the usual one.
    static func rxPenalty(_ ratio: Double) -> Double {
        clampToUnit((rxTolerance - ratio) / rxTolerance)
    }

    // MARK: - Own radio (LocalStats of the connected node)

    /// How far back the "current" state of the own radio reaches.
    static let radioWindow: TimeInterval = 3 * 3_600
    /// Reports further apart than this are no pair: the client was not connected in between.
    static let radioMaxReportGap: TimeInterval = 2 * 3_600
    /// Received packets needed before a share of bad packets is formed.
    static let radioMinPackets = 20.0
    /// Share of bad packets (percent) up to which nothing is deducted.
    static let badShareNormal = 20.0
    static let badShareWarning = 30.0
    static let badShareAlert = 40.0
    /// Noise floor above the node's own usual level (dB) up to which nothing is deducted.
    static let noiseRiseNormal = 2.0
    static let noiseRiseWarning = 4.0
    static let noiseRiseAlert = 8.0
    /// Readings needed for a usual noise level.
    static let noiseMinBaseline = 5

    static func badSharePenalty(_ percent: Double) -> Double {
        clampToUnit((percent - badShareNormal) / (badShareAlert - badShareNormal))
    }

    static func noiseRisePenalty(_ riseDb: Double) -> Double {
        clampToUnit((riseDb - noiseRiseNormal) / (noiseRiseAlert - noiseRiseNormal))
    }

    // MARK: - Airtime

    /// Channel utilization (percent) from which the firmware holds back telemetry and position
    /// packets. Full deduction there.
    static let channelUtilizationFull = 25.0
    /// A channel utilization reading older than this says nothing about the channel now.
    static let channelUtilizationMaxAge: TimeInterval = 3 * 3_600
    /// Share of the duty-cycle allowance from which the firmware holds back the same packets.
    static let dutyPoliteShare = 0.5
    /// The allowance is nearly used up.
    static let dutyAlertShare = 0.9

    // MARK: - Weights of the score
    // A part without data takes no part; the weights of the others are scaled up.

    static let weightPathCost = 0.25
    /// Small on purpose: changing paths are normal in a flooding mesh.
    static let weightPathChange = 0.05
    static let weightReception = 0.25
    static let weightChannel = 0.20
    static let weightRadio = 0.15
    static let weightDutyCycle = 0.10
    static let weightTotal = weightPathCost + weightPathChange + weightReception
        + weightChannel + weightRadio + weightDutyCycle

    static let scoreGood = 70.0
    static let scoreWarning = 40.0

    // MARK: - Traceroutes

    /// A request without an answer after this long counts as unanswered.
    static let tracerouteAnswerTimeout: TimeInterval = 180
    /// Requests needed before the success rate is judged.
    static let tracerouteMinRequests = 5
    /// Below this share of answered requests something is wrong on the way.
    static let tracerouteSuccessWarning = 0.5

    // MARK: - Hints

    /// Many bad packets together with at least this channel utilization: probably collisions.
    static let collisionChannelUtilization = 15.0
    /// Own airtime (percent) from which dropped sends point to an overloaded relay.
    static let relayOverloadAirtime = 5.0
    /// Own airtime (percent) from which the reception rate is also related to the listening time.
    static let txCorrectionMinPercent = 2.0
    /// MQTT delivers at least this share of its usual packets: it hides a thin radio side.
    static let mqttMasksRatio = 0.7
    /// Reboots of the radio in 24 hours from which a hint is given.
    static let rebootHintCount = 2

    private static func clampToUnit(_ value: Double) -> Double {
        min(1, max(0, value))
    }
}
