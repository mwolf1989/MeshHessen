import Foundation
import Testing

@testable import MeshHessen

/// Sensor values in a node's telemetry window and the "Request Now" buttons.
@Suite("Sensor readings")
struct SensorReadingTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let locale = Locale(identifier: "en_US")

    private static func reading(
        _ metric: TelemetrySeriesMetric,
        _ latest: Double,
        at date: Date = now,
        count: Int = 1
    ) -> SensorReading {
        SensorReading(
            metric: metric, latest: latest, latestAt: date,
            minimum: latest - 1, maximum: latest + 1, average: latest, count: count
        )
    }

    @Test("The database returns the newest value per metric and the spread of the period")
    func databaseReadings() async throws {
        let (db, directory) = makeDatabase()
        defer { try? FileManager.default.removeItem(at: directory) }

        func insert(_ node: UInt32, _ age: TimeInterval, _ sample: EnvironmentTelemetrySample) {
            db.insertEnvironmentTelemetrySample(nodeId: node, timestamp: Self.now.addingTimeInterval(-age), sample: sample)
        }
        insert(1, 90_000, EnvironmentTelemetrySample(temperature: 40))
        insert(1, 300, EnvironmentTelemetrySample(temperature: 10, relativeHumidity: 60))
        insert(1, 200, EnvironmentTelemetrySample(temperature: 22))
        insert(1, 100, EnvironmentTelemetrySample(temperature: 16))
        insert(2, 50, EnvironmentTelemetrySample(temperature: -5))

        let readings = await db.sensorReadings(nodeId: 1, since: Self.now.addingTimeInterval(-86_400))
        let temperature = try #require(readings[.temperature])
        #expect(temperature.latest == 16)
        #expect(temperature.latestAt == Self.now.addingTimeInterval(-100))
        #expect(temperature.minimum == 10)
        #expect(temperature.maximum == 22)
        #expect(temperature.average == 16)
        #expect(temperature.count == 3)
        #expect(readings[.relativeHumidity]?.latestAt == Self.now.addingTimeInterval(-300))
    }

    @Test("Only the asked node and the asked kind of value count as an answer, even with an old time")
    func answerDetection() async {
        let (db, directory) = makeDatabase()
        defer { try? FileManager.default.removeItem(at: directory) }

        db.insertEnvironmentTelemetrySample(nodeId: 1, timestamp: Self.now, sample: .init(temperature: 1))
        let mark = await db.requestMark(for: .environmentMetrics, nodeId: 1)
        db.insertEnvironmentTelemetrySample(nodeId: 2, timestamp: Self.now, sample: .init(temperature: 1))
        db.insertDeviceTelemetrySample(nodeId: 1, timestamp: Self.now, batteryPercent: 50)
        #expect(await !db.hasAnswer(to: .environmentMetrics, nodeId: 1, since: mark))
        #expect(await db.hasAnswer(to: .deviceMetrics, nodeId: 1, since: mark))
        // The node's clock is wrong.
        db.insertEnvironmentTelemetrySample(nodeId: 1, timestamp: Self.now.addingTimeInterval(-9_999), sample: .init(temperature: 2))
        #expect(await db.hasAnswer(to: .environmentMetrics, nodeId: 1, since: mark))

        let links = await db.requestMark(for: .neighborInfo, nodeId: 1)
        db.upsertRfLink(observer: 1, neighbor: 2, snr: 5, source: .rx, timestamp: Self.now)
        #expect(await !db.hasAnswer(to: .neighborInfo, nodeId: 1, since: links))
        db.upsertRfLink(observer: 1, neighbor: 2, snr: 5, source: .neighborInfo, timestamp: Self.now)
        #expect(await db.hasAnswer(to: .neighborInfo, nodeId: 1, since: links))
    }

    @Test("Dew point: known values and the limits of the formula")
    func dewPoint() throws {
        #expect(abs(try #require(SensorRow.dewPoint(temperature: 20, humidity: 50)) - 9.3) < 0.1)
        #expect(abs(try #require(SensorRow.dewPoint(temperature: 12, humidity: 100)) - 12) < 0.001)
        #expect(SensorRow.dewPoint(temperature: 20, humidity: 0) == nil)
        #expect(SensorRow.dewPoint(temperature: 20, humidity: 101) == nil)
        #expect(SensorRow.dewPoint(temperature: -46, humidity: 50) == nil)
        #expect(SensorRow.dewPoint(temperature: 61, humidity: 50) == nil)
    }

    @Test("The dew point follows the humidity, but only for values from the same hour")
    func dewPointRow() {
        let early = Self.now.addingTimeInterval(-3_600)
        var readings = [
            TelemetrySeriesMetric.temperature: Self.reading(.temperature, 20),
            .relativeHumidity: Self.reading(.relativeHumidity, 50, at: early),
        ]
        let rows = SensorRow.rows(for: .environment, readings: readings, locale: Self.locale)
        #expect(rows.map(\.id) == ["temperature", TelemetrySeriesMetric.relativeHumidity.rawValue, "dew_point"])
        #expect(rows.last?.latest == "9.3 °C")
        #expect(rows.last?.latestAt == early)

        readings[.relativeHumidity] = Self.reading(.relativeHumidity, 50, at: early.addingTimeInterval(-1))
        #expect(SensorRow.rows(for: .environment, readings: readings, locale: Self.locale).count == 2)
    }

    @Test("A single value has no spread, and wind directions have no average")
    func spread() {
        let readings = [
            TelemetrySeriesMetric.temperature: Self.reading(.temperature, 20),
            .windSpeed: Self.reading(.windSpeed, 4, count: 2),
            .windDirection: Self.reading(.windDirection, 90, count: 2),
        ]
        let rows = SensorRow.rows(for: .environment, readings: readings, locale: Self.locale)
        #expect(rows.count == 3)
        #expect(rows[0].minimum == nil && rows[0].maximum == nil && rows[0].average == nil)
        #expect(rows[1].minimum == "89 °")
        #expect(rows[1].average == nil)
        #expect(rows[2].average == "4.0 m/s")
    }

    @Test("No metric is listed in two groups")
    func groupsAreDisjoint() {
        let metrics = SensorGroup.allCases.flatMap(\.metrics)
        #expect(Set(metrics).count == metrics.count)
    }
}

@Suite("Telemetry requests")
@MainActor
struct TelemetryRequestModelTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func ask(_ model: TelemetryRequestModel, _ type: NodeInfoRequestType, sent: Bool = true) async -> Bool {
        var didSend = false
        await model.request(type, now: start, mark: { 7 }, send: { didSend = true; return sent })
        return didSend
    }

    @Test("A waiting request is not sent again and ends with the answer")
    func answered() async {
        let model = TelemetryRequestModel()
        #expect(await ask(model, .localStats))
        #expect(await !ask(model, .localStats))
        #expect(model.isWaiting(for: .localStats))

        #expect(await !model.checkAnswers(now: start) { _, _ in false })
        let later = start.addingTimeInterval(5)
        #expect(await model.checkAnswers(now: later) { type, mark in type == .localStats && mark == 7 })
        #expect(model.statuses[.localStats] == .answered(later))
    }

    @Test("Without an answer the request ends after 90 seconds")
    func unanswered() async {
        let model = TelemetryRequestModel()
        _ = await ask(model, .hostMetrics)
        _ = await model.checkAnswers(now: start.addingTimeInterval(89)) { _, _ in false }
        #expect(model.isWaiting(for: .hostMetrics))
        _ = await model.checkAnswers(now: start.addingTimeInterval(90)) { _, _ in false }
        #expect(model.statuses[.hostMetrics] == .unanswered)
    }

    @Test("A refusal ends only the request it belongs to")
    func refused() async {
        let model = TelemetryRequestModel()
        _ = await ask(model, .hostMetrics)
        _ = await ask(model, .neighborInfo)
        model.noteRefusal(RequestRefusal(nodeId: 1, kind: NodeInfoRequestType.hostMetrics.displayName, reason: "Busy"))
        #expect(model.statuses[.hostMetrics] == .refused("Busy"))
        #expect(model.isWaiting(for: .neighborInfo))
    }

    @Test("A request that did not go out says so")
    func notSent() async {
        let model = TelemetryRequestModel()
        _ = await ask(model, .hostMetrics, sent: false)
        #expect(model.statuses[.hostMetrics] == .notSent)
    }

    @Test("Telemetry requests pause together, the neighbor table does not")
    func pause() async {
        let model = TelemetryRequestModel()
        model.updatePause(lastRequest: start, now: start.addingTimeInterval(4))
        #expect(model.pause == 7)
        #expect(await !ask(model, .powerMetrics))
        #expect(await ask(model, .neighborInfo))
        model.updatePause(lastRequest: start, now: start.addingTimeInterval(11))
        #expect(model.pause == 0)
        #expect(await ask(model, .powerMetrics))
    }

    @Test("A message dot takes the node's current colour, the stored one only for unknown nodes")
    func messageColour() {
        let state = AppState()
        let message = MessageItem(
            time: "", from: "Node", fromId: 5, toId: 0xFFFF_FFFF, message: "Hi",
            channelIndex: 0, channelName: "Primary", senderColorHex: "#FF0000"
        )
        #expect(state.senderColorHex(of: message) == "#FF0000")
        let node = NodeInfo(id: 5, nodeId: "!00000005", shortName: "N", longName: "Node")
        node.colorHex = "#00FF00"
        state.upsertNode(node)
        #expect(state.senderColorHex(of: message) == "#00FF00")
        node.colorHex = ""
        #expect(state.senderColorHex(of: message).isEmpty)
    }
}
