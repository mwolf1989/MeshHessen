import Foundation
import Testing

@testable import MeshHessen

// The mesh health score, ported from the Windows client's MeshHealthAnalysisTests,
// MeshHealthRadioTests, DiagnosticsScenarioTests and AnalysisPeriodTests.

/// A telemetry database with recordings relative to a fixed afternoon in Hessen.
private final class MeshHealthFixture {
    static let me: UInt32 = 0x11
    static let a: UInt32 = 0xA1
    static let b: UInt32 = 0xB2
    static let c: UInt32 = 0xC3
    static let d: UInt32 = 0xD4

    /// 2026-06-10 13:00 UTC, a whole hour.
    static let now = Date(timeIntervalSince1970: 1_781_096_400)

    let database: TelemetryDatabaseService
    private let directory: URL
    private var packetId: UInt32 = 1

    init(ownNode: UInt32 = MeshHealthFixture.me) {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeshHessen-MeshHealth-\(UUID().uuidString)", isDirectory: true)
        database = TelemetryDatabaseService(
            databaseURL: directory.appendingPathComponent("telemetry.sqlite"),
            retentionDays: 0,
            clock: { MeshHealthFixture.now }
        )
        database.setAnalysisOwnNode(ownNode)
        database.setAnalysisLocation(latitude: 50.1, longitude: 8.7)
        database.noteRadioSettings(Self.lora(.shortSlow), at: Self.ago(hours: 24 * 60))
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static func ago(hours: Double) -> Date { now.addingTimeInterval(-hours * 3_600) }

    static func lora(
        _ preset: Meshtastic_Config.LoRaConfig.ModemPreset,
        region: Meshtastic_Config.LoRaConfig.RegionCode = .eu868
    ) -> Meshtastic_Config.LoRaConfig {
        var config = Meshtastic_Config.LoRaConfig()
        config.region = region
        config.usePreset = true
        config.modemPreset = preset
        return config
    }

    var health: MeshHealthReport { database.getMeshHealth(days: 7) }
    var radio: MeshRadioHealth { database.getRadioHealth(days: 7) }

    /// Changed paths and comparisons.
    var routeChanges: [Int] {
        let result = database.getRouteChanges(days: 7)
        return [result.changes, result.comparisons]
    }

    // MARK: Building blocks

    func packet(
        _ node: UInt32, hoursAgo: Double, snr: Float = 4, rssi: Int32 = -92,
        hops: Int? = 0, viaMqtt: Bool = false, receiver: UInt32 = MeshHealthFixture.me
    ) {
        packetId += 1
        database.insertPacketRx(
            nodeId: node, packetId: packetId, timestamp: Self.ago(hours: hoursAgo), snr: snr, rssi: rssi,
            hopCount: hops, viaMqtt: viaMqtt, wantAck: false, rxNode: receiver
        )
    }

    /// Evenly spread direct receptions.
    func heard(_ node: UInt32, from: Double, to: Double = 0, perHour: Double, snr: Float = 4) {
        for hours in stride(from: from - 0.5 / perHour, to: to, by: -1 / perHour) {
            packet(node, hoursAgo: hours, snr: snr)
        }
    }

    func viaMqtt(_ node: UInt32, from: Double, to: Double = 0, perHour: Double) {
        for hours in stride(from: from - 0.5 / perHour, to: to, by: -1 / perHour) {
            packet(node, hoursAgo: hours, snr: 0, rssi: 0, hops: 3, viaMqtt: true)
        }
    }

    func stats(
        hoursAgo: Double, uptime: Double? = nil, rx: Double, bad: Double = 0, duplicates: Double = 0,
        relays: Double = 0, canceled: Double = 0, dropped: Double = 0, noise: Double = 0
    ) {
        database.insertLocalStatsTelemetry(
            nodeId: Self.me,
            timestamp: Self.ago(hours: hoursAgo),
            sample: LocalTelemetrySample(
                uptimeSeconds: uptime ?? (1_000 - hoursAgo) * 3_600,
                packetsRx: rx, packetsRxBad: bad, rxDuplicates: duplicates, txRelays: relays,
                canceledRelays: canceled, txDropped: dropped, noiseFloor: noise
            )
        )
    }

    func device(_ node: UInt32, hoursAgo: Double, channel: Double? = nil, airtime: Double? = nil) {
        database.insertDeviceTelemetrySample(
            nodeId: node, timestamp: Self.ago(hours: hoursAgo), channelUtilization: channel, airUtilTx: airtime
        )
    }

    /// The own radio reporting every half hour.
    func radioReports(
        from: Double, to: Double = 0, rxPerHour: Double = 80, badShare: Double = 0.12,
        channel: Double = 6, airtime: Double = 0.8, droppedPerHour: Double = 0
    ) {
        for hours in stride(from: from, through: to, by: -0.5) {
            let up = from - hours
            stats(
                hoursAgo: hours, uptime: up * 3_600 + 600, rx: 1_000 + up * rxPerHour,
                bad: 100 + up * rxPerHour * badShare, dropped: (up * droppedPerHour).rounded(.down), noise: -104
            )
            device(Self.me, hoursAgo: hours, channel: channel, airtime: airtime)
        }
    }

    /// Four neighbours heard as usual and the radio reporting: one packet a week ago, then the last
    /// 30 hours. Every insert also posts to the main actor, so a full week of packets would hold up
    /// the timing tests that run at the same time.
    func normalWeek(until: Double = 0) {
        packet(Self.a, hoursAgo: 167.9)
        for (node, snr) in [(Self.a, Float(6)), (Self.b, 3), (Self.c, 1), (Self.d, 8)] {
            heard(node, from: 30, to: until, perHour: 5, snr: snr)
        }
        radioReports(from: 30, to: until)
    }

    /// A traceroute over `relay`, both ways, with the given SNR on every link.
    func trace(
        _ requestId: UInt32, to target: UInt32 = MeshHealthFixture.d, hoursAgo: Double, over relay: UInt32,
        snr: Float = 10, source: UInt32 = MeshHealthFixture.me
    ) {
        let time = Self.ago(hours: hoursAgo)
        database.insertTracerouteHops(
            requestId: requestId, sourceNodeId: source, destNodeId: target,
            hops: [(nodeId: relay, snrTowards: snr, snrBack: nil), (nodeId: target, snrTowards: snr, snrBack: nil)],
            returnHops: [(nodeId: relay, snr: snr), (nodeId: source, snr: snr)],
            timestamp: time
        )
        link(relay, hears: source, snr: snr, at: time)
        link(target, hears: relay, snr: snr, at: time)
    }

    func link(_ observer: UInt32, hears neighbor: UInt32, snr: Float, at time: Date) {
        database.upsertRfLink(observer: observer, neighbor: neighbor, snr: snr, source: .traceroute, timestamp: time)
    }

    func request(_ requestId: UInt32, hoursAgo: Double, answered: Bool) {
        let time = Self.ago(hours: hoursAgo)
        database.noteTracerouteRequest(
            requestId: requestId, sourceNodeId: Self.me, destNodeId: Self.d, rfOnly: false, at: time
        )
        guard answered else { return }
        database.noteTracerouteAnswered(
            requestId: requestId, sourceNodeId: Self.me, at: time.addingTimeInterval(8)
        )
    }

    func listening(sinceHours hours: Double?) {
        database.setListeningSince(hours.map(Self.ago(hours:)))
    }
}

private func isClose(_ value: Double?, _ expected: Double, within tolerance: Double = 0.001) -> Bool {
    guard let value else { return false }
    return abs(value - expected) <= tolerance
}

@Suite("Mesh health: radio limits")
struct MeshHealthLimitTests {
    @Test func snrLimitFollowsTheSpreadingFactor() {
        #expect(LoRaAirtime.snrLimitDb(sf: 7) == -7.5)
        #expect(LoRaAirtime.snrLimitDb(sf: 12) == -20)
        #expect(LoRaAirtime.snrLimitDb(for: MeshHealthFixture.lora(.shortSlow)) == -10)
        #expect(LoRaAirtime.snrLimitDb(for: MeshHealthFixture.lora(.longFast)) == -17.5)

        var custom = Meshtastic_Config.LoRaConfig()
        custom.usePreset = false
        custom.spreadFactor = 9
        #expect(LoRaAirtime.snrLimitDb(for: custom) == -12.5)
        custom.spreadFactor = 0
        #expect(LoRaAirtime.snrLimitDb(for: custom) == -17.5)
    }

    @Test func dutyCycleFollowsTheRegion() {
        #expect(LoRaAirtime.dutyCyclePercent(for: MeshHealthFixture.lora(.shortSlow)) == 10)
        #expect(LoRaAirtime.dutyCyclePercent(for: MeshHealthFixture.lora(.shortSlow, region: .eu866)) == 2.5)
        #expect(LoRaAirtime.dutyCyclePercent(for: MeshHealthFixture.lora(.shortSlow, region: .us)) == 100)
        var overridden = MeshHealthFixture.lora(.shortSlow)
        overridden.overrideDutyCycle = true
        #expect(LoRaAirtime.dutyCyclePercent(for: overridden) == 100)
    }

    @Test func signatureIgnoresHopLimitAndPower() {
        let base = LoRaAirtime.radioSettingsSignature(for: MeshHealthFixture.lora(.longFast))
        var sameRadio = MeshHealthFixture.lora(.longFast)
        sameRadio.hopLimit = 7
        sameRadio.txPower = 10
        #expect(LoRaAirtime.radioSettingsSignature(for: sameRadio) == base)
        var otherSlot = MeshHealthFixture.lora(.longFast)
        otherSlot.channelNum = 4
        #expect(LoRaAirtime.radioSettingsSignature(for: otherSlot) != base)
        #expect(LoRaAirtime.radioSettingsSignature(for: MeshHealthFixture.lora(.shortSlow)) != base)
    }

    @Test func weightsAddUpToOne() {
        #expect(isClose(MeshHealthThresholds.weightTotal, 1))
        #expect(isClose(MeshHealthPart.allCases.reduce(0) { $0 + $1.weight }, 1))
    }

    @Test func receptionRateHasATolerance() {
        #expect(MeshHealthThresholds.rxPenalty(1) == 0)
        #expect(MeshHealthThresholds.rxPenalty(0.75) == 0)
        #expect(isClose(MeshHealthThresholds.rxPenalty(0.35), 0.5))
        #expect(MeshHealthThresholds.rxPenalty(0) == 1)
    }

    @Test func unknownHopMatchesAnyNode() {
        let unknown = TracerouteHop.unknownNodeId
        #expect(TelemetryDatabaseService.isSameRoute([1, unknown], [1, 2]))
        #expect(!TelemetryDatabaseService.isSameRoute([1, 3], [1, 2]))
        #expect(!TelemetryDatabaseService.isSameRoute([1], [1, 2]))
    }
}

@Suite("Mesh health: reception rate")
struct MeshReceptionRateTests {
    private typealias Fixture = MeshHealthFixture

    private func measure(_ fixture: MeshHealthFixture) -> MeshReceptionRate {
        fixture.database.getReceptionRate(days: 7)
    }

    @Test func baselineOnlyCountsRecordedHours() {
        // One afternoon three days ago and now: the hours in between were not recorded, not silent.
        let fixture = Fixture()
        fixture.heard(Fixture.a, from: 75, to: 71, perHour: 12)
        fixture.heard(Fixture.a, from: 3, perHour: 12)
        fixture.listening(sinceHours: 3)
        let rate = measure(fixture)
        #expect(rate.isDay)
        #expect(isClose(rate.dayPerHour, 12, within: 0.5))
        #expect(isClose(rate.ratio, 1, within: 0.1))
    }

    @Test func mqttIsNoReception() {
        let fixture = Fixture()
        fixture.heard(Fixture.a, from: 27, to: 23, perHour: 12)
        fixture.viaMqtt(Fixture.c, from: 3, perHour: 30)
        fixture.listening(sinceHours: 3)
        let rate = measure(fixture)
        #expect(rate.isKnown)
        #expect(rate.currentPerHour == 0)
        #expect(rate.ratio == 0)
    }

    @Test func notListeningIsNotSilence() {
        let fixture = Fixture()
        fixture.heard(Fixture.a, from: 27, to: 23, perHour: 12)
        fixture.listening(sinceHours: nil)
        #expect(!measure(fixture).isKnown)
        #expect(measure(fixture).ratio == 1)
    }

    @Test func breakBetweenTwoSessionsIsNotSilence() {
        let fixture = Fixture()
        fixture.heard(Fixture.a, from: 27, to: 23, perHour: 12)
        fixture.heard(Fixture.a, from: 5, to: 1.85, perHour: 12)
        fixture.heard(Fixture.a, from: 1.0 / 3, perHour: 12)
        fixture.listening(sinceHours: 1.0 / 3)
        #expect(measure(fixture).isKnown)
        #expect(isClose(measure(fixture).currentPerHour, 12, within: 0.5))
    }

    @Test func aReconnectKeepsTheWindow() {
        let fixture = Fixture()
        fixture.heard(Fixture.a, from: 27, to: 23, perHour: 12)
        fixture.heard(Fixture.a, from: 4, to: 0.13, perHour: 12)
        fixture.listening(sinceHours: 0.08)
        #expect(measure(fixture).isKnown)
        #expect(measure(fixture).ratio > 0.8)
    }

    @Test func justConnectedWaitsBeforeJudging() {
        let fixture = Fixture()
        fixture.heard(Fixture.a, from: 27, to: 23, perHour: 12)
        fixture.packet(Fixture.a, hoursAgo: 0.03)
        fixture.listening(sinceHours: 0.08)
        #expect(!measure(fixture).isKnown)
    }

    @Test func anotherOwnDeviceDoesNotCount() {
        let fixture = Fixture()
        fixture.heard(Fixture.a, from: 27, to: 23, perHour: 12)
        for minute in 0..<60 {
            fixture.packet(Fixture.a, hoursAgo: Double(minute) / 60 + 0.01, receiver: 0x22)
        }
        fixture.listening(sinceHours: 3)
        #expect(measure(fixture).currentPerHour == 0)
    }
}

@Suite("Mesh health: own radio")
struct MeshRadioHealthTests {
    private typealias Fixture = MeshHealthFixture

    @Test func withoutOwnNodeThereIsNoVerdict() {
        let fixture = Fixture(ownNode: 0)
        fixture.stats(hoursAgo: 0.5, rx: 100, bad: 10)
        fixture.stats(hoursAgo: 0.25, rx: 200, bad: 20)
        #expect(fixture.radio.state == .noData)
    }

    @Test func sharesComeFromTheIncreaseInTheWindow() {
        let fixture = Fixture()
        fixture.stats(hoursAgo: 0.75, rx: 9_000, bad: 500, duplicates: 4_000, relays: 1_000, canceled: 900)
        fixture.stats(hoursAgo: 0.5, rx: 9_100, bad: 512, duplicates: 4_040, relays: 1_010, canceled: 910)
        fixture.stats(hoursAgo: 0.25, rx: 9_200, bad: 530, duplicates: 4_080, relays: 1_020, canceled: 920)
        let radio = fixture.radio
        #expect(radio.packetsRx == 200)
        #expect(isClose(radio.badSharePercent, 15))
        #expect(isClose(radio.duplicateSharePercent, 40))
        #expect(isClose(radio.canceledRelaySharePercent, 50))
        #expect(radio.state == .good)
        #expect(radio.penalty == 0)
    }

    @Test func aRebootIsNeitherNegativeNorInflated() {
        let fixture = Fixture()
        fixture.stats(hoursAgo: 2, uptime: 500_000, rx: 182_000, bad: 21_000)
        fixture.stats(hoursAgo: 1, uptime: 503_600, rx: 184_000, bad: 21_240)
        fixture.stats(hoursAgo: 0.1, uptime: 600, rx: 230, bad: 20)
        let radio = fixture.radio
        #expect(radio.reboots24h == 1)
        #expect(radio.packetsRx == 2_000)
        #expect(isClose(radio.badSharePercent, 12))
        #expect(isClose(radio.coveredHours, 1))
    }

    @Test func aGapBetweenReportsIsSkipped() {
        let fixture = Fixture()
        fixture.stats(hoursAgo: 9, rx: 1_000, bad: 100)
        fixture.stats(hoursAgo: 2.9, rx: 9_000, bad: 900)
        fixture.stats(hoursAgo: 2.4, rx: 9_100, bad: 910)
        fixture.stats(hoursAgo: 1.9, rx: 9_200, bad: 920)
        #expect(fixture.radio.packetsRx == 200)
        #expect(isClose(fixture.radio.coveredHours, 1))
    }

    @Test func manyBadPacketsWarnThenAlert() {
        let fixture = Fixture()
        fixture.stats(hoursAgo: 0.5, rx: 1_000, bad: 100)
        fixture.stats(hoursAgo: 0.25, rx: 1_100, bad: 135)
        #expect(fixture.radio.state == .warning)
        fixture.stats(hoursAgo: 0.1, rx: 1_300, bad: 235)
        #expect(fixture.radio.state == .alert)
        #expect(fixture.radio.penalty == 1)
    }

    @Test func noiseFloorIsJudgedAgainstTheUsualLevel() {
        let fixture = Fixture()
        for hours in stride(from: 144.0, to: 3, by: -6) { fixture.stats(hoursAgo: hours, rx: 0, noise: -101) }
        fixture.stats(hoursAgo: 0.7, rx: 0, noise: -96)
        fixture.stats(hoursAgo: 0.4, rx: 0, noise: -96)
        fixture.stats(hoursAgo: 0.2, rx: 0, noise: -95)
        #expect(fixture.radio.noiseFloorNow == -96)
        #expect(fixture.radio.noiseFloorBaseline == -101)
        #expect(fixture.radio.noiseRiseDb == 5)
        #expect(fixture.radio.state == .warning)
    }

    @Test func aNoiseFloorOfZeroIsNotReported() {
        let fixture = Fixture()
        fixture.stats(hoursAgo: 0.5, rx: 100)
        #expect(fixture.radio.noiseFloorNow == nil)
    }

    @Test func airtimeIsJudgedAgainstTheAllowance() {
        let fixture = Fixture()
        fixture.device(Fixture.me, hoursAgo: 0.2, airtime: 0.7)
        #expect(isClose(fixture.radio.dutyShare, 0.07))
        #expect(fixture.radio.state == .good)
        fixture.device(Fixture.me, hoursAgo: 0.1, airtime: 6)
        #expect(fixture.radio.state == .warning)
        fixture.device(Fixture.me, hoursAgo: 0.05, airtime: 9.5)
        #expect(fixture.radio.state == .alert)
    }
}

@Suite("Mesh health: paths")
struct MeshPathTests {
    private typealias Fixture = MeshHealthFixture

    @Test func theSameLinksCostMoreCloserToTheDecodingLimit() {
        // Without a known own node, link readings need no matching traceroute.
        let fixture = Fixture(ownNode: 0)
        for hours in 0..<4 {
            fixture.link(Fixture.a, hears: Fixture.me, snr: 5, at: Fixture.ago(hours: Double(hours)))
            fixture.link(Fixture.d, hears: Fixture.a, snr: -15, at: Fixture.ago(hours: Double(hours)))
        }
        fixture.database.noteRadioSettings(Fixture.lora(.longFast))
        let longFast = fixture.database.getHopCost(days: 7)
        #expect(longFast.samples == 8)
        #expect(longFast.medianSnr == -5)
        #expect(longFast.marginDb == 12.5)
        #expect(isClose(longFast.cost, 0.7 * (1 - 12.5 / 15)))

        fixture.database.noteRadioSettings(Fixture.lora(.shortSlow))
        let shortSlow = fixture.database.getHopCost(days: 7)
        #expect(shortSlow.marginDb == 5)
        #expect(isClose(shortSlow.cost, 0.7 * (1 - 5.0 / 15)))
    }

    @Test func theWeakestLinkIsNamed() {
        let fixture = Fixture()
        for index in 0..<6 {
            let hours = 5 - Double(index) / 6
            fixture.trace(UInt32(300 + index), hoursAgo: hours, over: Fixture.a, snr: 12)
            fixture.link(Fixture.a, hears: Fixture.b, snr: -9.5, at: Fixture.ago(hours: hours))
        }
        let cost = fixture.database.getHopCost(days: 7)
        #expect(cost.marginDb > 15)
        #expect(cost.weakestLink?.observer == Fixture.a)
        #expect(cost.weakestLink?.neighbor == Fixture.b)
        #expect(isClose(cost.weakestLink?.marginDb, 0.5))
        #expect(isClose(cost.p10MarginDb, 0.5))
    }

    @Test func routesAreOnlyComparedWithinTheSameDestination() {
        let fixture = Fixture()
        for index in 0..<3 {
            let hours = 10 - Double(index) * 2
            fixture.trace(UInt32(10 + index), to: Fixture.d, hoursAgo: hours, over: Fixture.a)
            fixture.trace(UInt32(20 + index), to: Fixture.c, hoursAgo: hours - 1, over: Fixture.b)
            // Another own device over another relay: not ours to judge.
            fixture.trace(UInt32(30 + index), hoursAgo: hours - 0.5, over: Fixture.b, source: 0x22)
        }
        #expect(fixture.routeChanges == [0, 4])
        fixture.trace(40, to: Fixture.d, hoursAgo: 1, over: Fixture.b)
        #expect(fixture.routeChanges == [1, 5])
    }

    @Test func rowsWithoutAWayBackAreNotCompared() {
        let fixture = Fixture()
        for index in 0..<3 {
            fixture.database.insertTracerouteHops(
                requestId: UInt32(index + 1), sourceNodeId: Fixture.me, destNodeId: Fixture.d,
                hops: [(nodeId: UInt32(index + 100), snrTowards: 5, snrBack: nil)],
                timestamp: Fixture.ago(hours: Double(index + 1))
            )
        }
        #expect(fixture.routeChanges == [0, 0])
        #expect(fixture.health.hasTraceroutes)
    }
}

@Suite("Mesh health: score")
struct MeshHealthScoreTests {
    private typealias Fixture = MeshHealthFixture

    @Test func withoutDataThereIsNoScore() {
        let health = Fixture().health
        #expect(health.state == .noData)
        #expect(health.coverage == 0)
        #expect(health.missingParts == MeshHealthPart.allCases)
        #expect(!health.hasTraceroutes)
    }

    @Test func aPartWithoutDataIsLeftOut() {
        let fixture = Fixture()
        fixture.device(Fixture.me, hoursAgo: 0.1, channel: 0, airtime: 10)
        fixture.stats(hoursAgo: 0.5, rx: 1_000, bad: 100)
        fixture.stats(hoursAgo: 0.25, rx: 1_100, bad: 140)
        let health = fixture.health
        // Channel (weight 0.20, nothing deducted), radio (0.15) and duty cycle (0.10) in full.
        #expect(isClose(health.score, 100 * (1 - 0.25 / 0.45), within: 0.01))
        #expect(isClose(health.coverage, 0.45))
        #expect(health.missingParts == [.pathCost, .pathChange, .reception])
    }

    @Test func aNormalWeekIsGood() {
        let fixture = Fixture()
        fixture.normalWeek()
        fixture.listening(sinceHours: 48)
        let health = fixture.health
        #expect(health.state == .good)
        #expect(health.issues.isEmpty)
        #expect(health.hints.isEmpty)
        #expect(health.directNeighbors == 4)
        #expect(isClose(health.observedDays, 7, within: 0.1))
    }

    @Test func channelUtilizationIsTheMedianOfDirectNeighbors() {
        let fixture = Fixture()
        fixture.packet(Fixture.a, hoursAgo: 5)
        fixture.packet(Fixture.b, hoursAgo: 5)
        fixture.viaMqtt(Fixture.c, from: 5, to: 4, perHour: 2)
        fixture.device(Fixture.a, hoursAgo: 4, channel: 44)      // too old
        fixture.device(Fixture.c, hoursAgo: 0.2, channel: 90)    // only over MQTT
        for (minutes, value) in [(170.0, 5.0), (110, 6), (50, 31), (12, 5)] {
            fixture.device(Fixture.b, hoursAgo: minutes / 60, channel: value)
        }
        fixture.device(Fixture.me, hoursAgo: 0.05, channel: 7)
        let health = fixture.health
        #expect(health.channelNodes.map(\.nodeId) == [Fixture.me, Fixture.b])
        #expect(health.channelNodes.last == MeshChannelUtilization(
            nodeId: Fixture.b, median: 5.5, peak: 31, count: 4, ageMinutes: 12
        ))
        #expect(isClose(health.channelUtilization, 6.25))
    }

    @Test func aReceptionFailureOutranksAGoodScore() {
        let fixture = Fixture()
        fixture.normalWeek(until: 3)
        fixture.radioReports(from: 3, rxPerHour: 0, channel: 1)
        for index in 0..<6 {
            fixture.trace(UInt32(50 + index), hoursAgo: 60 - Double(index) * 6, over: Fixture.a)
        }
        fixture.listening(sinceHours: 48)
        let health = fixture.health
        #expect(health.score > 70)
        #expect(health.scoreState == .good)
        #expect(health.state == .alert)
        #expect(health.issues.count == 1)
        #expect(health.issues.first?.severity == .alert)
    }

    @Test func mqttHidesAThinRadioSide() {
        let fixture = Fixture()
        fixture.normalWeek(until: 4)
        for node in [Fixture.a, Fixture.b, Fixture.c, Fixture.d] { fixture.heard(node, from: 4, perHour: 0.75) }
        fixture.viaMqtt(0xF0, from: 30, perHour: 10)
        fixture.listening(sinceHours: 48)
        let health = fixture.health
        #expect(health.reception.ratio < 0.4)
        #expect(health.hints.contains {
            if case .mqttMasksRadio(_, let mqtt) = $0 { return (80...120).contains(mqtt) }
            return false
        })
    }

    @Test func anOverloadedRelayIsNamed() {
        let fixture = Fixture()
        fixture.heard(Fixture.a, from: 30, perHour: 10)
        fixture.radioReports(from: 3, airtime: 9.6, droppedPerHour: 14)
        fixture.listening(sinceHours: 48)
        let health = fixture.health
        #expect(health.state == .alert)
        #expect(health.issues.map(\.severity).sorted() == [.warning, .alert])
        #expect(health.hints.contains {
            if case .relayOverload = $0 { return true }
            return false
        })
        let factor = (health.receptionPerListeningHour ?? 0) / health.reception.currentPerHour
        #expect(isClose(factor, 1 / (1 - 0.096)))
    }

    @Test func dropsFromLongAgoAreNoCurrentCondition() {
        let fixture = Fixture()
        fixture.radioReports(from: 60, to: 40, droppedPerHour: 5)
        fixture.radioReports(from: 39)
        #expect(fixture.radio.txDropped == 0)
        #expect(fixture.health.issues.isEmpty)
    }

    @Test func unansweredTraceroutesPointToTheRemoteMesh() {
        let fixture = Fixture()
        for index in 0..<10 {
            fixture.request(UInt32(100 + index), hoursAgo: 30 - Double(index) * 2, answered: index == 2 || index == 7)
        }
        fixture.request(999, hoursAgo: 20.0 / 3_600, answered: false)    // still open
        let health = fixture.health
        #expect(health.traceRequests == 10)
        #expect(health.traceAnswered == 2)
        #expect(health.hints == [.remoteMesh(answered: 2, requests: 10)])
    }
}

@Suite("Mesh health: analysis period")
struct MeshAnalysisPeriodTests {
    private typealias Fixture = MeshHealthFixture

    @Test func otherRadioSettingsStartANewPeriod() {
        let fixture = Fixture()
        fixture.heard(Fixture.a, from: 168, perHour: 1)
        #expect(fixture.health.analysisSince == nil)
        #expect(isClose(fixture.health.observedDays, 7, within: 0.1))

        let change = Fixture.ago(hours: 47)
        fixture.database.noteRadioSettings(Fixture.lora(.longFast), at: change)
        #expect(fixture.health.analysisSince == change)
        #expect(isClose(fixture.health.observedDays, 47.0 / 24, within: 0.1))

        // The period belongs to the node, not to the client.
        fixture.database.setAnalysisOwnNode(0x22)
        #expect(fixture.health.analysisSince == nil)
        fixture.database.setAnalysisOwnNode(Fixture.me)
        #expect(fixture.health.analysisSince == change)
    }

    @Test func aNewNodeNumberKeepsItsHistory() {
        let fixture = Fixture()
        fixture.heard(Fixture.a, from: 168, perHour: 1)
        fixture.request(1, hoursAgo: 5, answered: true)
        let change = Fixture.ago(hours: 47)
        fixture.database.noteRadioSettings(Fixture.lora(.longFast), at: change)
        fixture.database.migrateNodeId(old: Fixture.me, new: 0x77, keyBase64: "k")
        fixture.database.setAnalysisOwnNode(0x77)
        let health = fixture.health
        #expect(health.analysisSince == change)
        #expect(health.directNeighbors == 1)
        #expect(health.traceRequests == 1)
    }

    @Test func reservesNeedDirectReceptions() {
        let fixture = Fixture()
        fixture.heard(Fixture.a, from: 5, perHour: 2, snr: 2)
        fixture.packet(Fixture.b, hoursAgo: 1, hops: 2)
        let reserves = fixture.database.getNodeReserves(nodeIds: [Fixture.a, Fixture.b], days: 7)
        #expect(reserves == [Fixture.a: MeshNodeReserve(medianSnr: 2, reserveDb: 12, samples: 10)])
        #expect(reserves[Fixture.a]?.state == .good)
    }
}

@Suite("Mesh health: texts")
struct MeshHealthTextTests {
    @Test func staleReportsAreNamed() {
        var radio = MeshRadioHealth()
        radio.badSharePercent = 15
        radio.packetsRx = 200
        radio.lastReport = MeshHealthFixture.ago(hours: 0.1)
        #expect(MeshHealthText.radioLines(radio, now: MeshHealthFixture.now).count == 1)
        radio.lastReport = MeshHealthFixture.ago(hours: 0.9)
        #expect(MeshHealthText.radioLines(radio, now: MeshHealthFixture.now).count == 2)
        #expect(MeshHealthText.radioLines(MeshRadioHealth(), now: MeshHealthFixture.now).count == 1)
    }

    @Test func summaryUsesNodeNames() {
        var report = MeshHealthReport()
        report.channelNodes = [MeshChannelUtilization(nodeId: 0xA1, median: 5, peak: 5, count: 1, ageMinutes: 1)]
        #expect(MeshHealthText.summary(report) { _ in "Alpha" }.contains("Alpha"))
        #expect(MeshHealthText.summary(report) { _ in nil }.contains("!000000a1"))
    }
}
