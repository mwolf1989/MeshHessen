import Foundation
import Testing
@testable import MeshHessen

/// The FROMRADIO reader (port of the Windows client's `BleReadPumpTests`): reads only after a
/// FROMNUM notification, a write or the connect, until the node returns an empty packet; a slow
/// safety poll; three failed reads in a row declare the link lost exactly once.
@Suite("BLE read pump")
struct BleReadPumpTests {
    private static let a = Data([1, 2, 3])
    private static let b = Data([4, 5])

    /// Scripted FROMRADIO: hands out the queued results, then "empty" forever.
    private final class ScriptedRadio: @unchecked Sendable {
        private let lock = NSLock()
        private var script: [BleReadResult]
        private var readCount = 0

        init(_ script: [BleReadResult] = []) {
            self.script = script
        }

        var reads: Int { lock.withLock { readCount } }

        func readOnce() async throws -> BleReadResult {
            lock.withLock {
                readCount += 1
                return script.isEmpty ? .empty : script.removeFirst()
            }
        }
    }

    /// Thread-safe sink for delivered packets, link-lost reasons and delay calls.
    private final class Recorder<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Value] = []
        func append(_ value: Value) { lock.withLock { stored.append(value) } }
        var values: [Value] { lock.withLock { stored } }
    }

    private static let noDelay: BleReadPump.Delay = { _ in }

    private static func makePump(
        _ radio: ScriptedRadio,
        got: Recorder<Data> = Recorder(),
        stats: BleLinkStats = BleLinkStats(),
        pollInterval: Duration = .seconds(10),
        delay: @escaping BleReadPump.Delay = noDelay
    ) -> BleReadPump {
        BleReadPump(
            readOnce: { try await radio.readOnce() },
            onData: { got.append($0) },
            stats: stats,
            pollInterval: pollInterval,
            delay: delay
        )
    }

    private static func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("A drain reads until the node returns empty and delivers in order")
    func drainsUntilEmpty() async {
        let radio = ScriptedRadio([.of(Self.a), .of(Self.b)])
        let got = Recorder<Data>()
        let stats = BleLinkStats()
        let pump = Self.makePump(radio, got: got, stats: stats)

        #expect(await pump.drain(.notify))

        #expect(got.values == [Self.a, Self.b])
        #expect(radio.reads == 3)  // a, b, empty
        let snapshot = stats.snapshot()
        #expect(snapshot.readsTotal == 3)
        #expect(snapshot.readsData == 2)
        #expect(snapshot.readsEmpty == 1)
        #expect(snapshot.bytesIn == 5)
        #expect(snapshot.drainsNotify == 1)
    }

    @Test("A notify drain stops at the first empty read")
    func notifyStopsAtFirstEmpty() async {
        let radio = ScriptedRadio()
        let pump = Self.makePump(radio)

        await pump.drain(.notify)
        #expect(radio.reads == 1)

        await pump.drain(.poll)
        #expect(radio.reads == 2)
    }

    @Test("A drain after a write retries empty reads like the Python CLI")
    func writeRetriesEmptyReads() async {
        let radio = ScriptedRadio([.empty, .empty, .of(Self.a)])
        let got = Recorder<Data>()
        let delays = Recorder<Duration>()
        let pump = Self.makePump(radio, got: got, delay: { delays.append($0) })

        await pump.drain(.write)

        #expect(got.values.count == 1)
        #expect(radio.reads == 4)  // empty, empty, a, empty (no retry after data)
        #expect(delays.values == [BleReadPump.emptyRetryDelay, BleReadPump.emptyRetryDelay])
    }

    @Test("A write drain gives up after the retry budget")
    func writeGivesUpAfterBudget() async {
        let radio = ScriptedRadio()  // empty forever
        let pump = Self.makePump(radio)

        await pump.drain(.write)

        #expect(radio.reads == 1 + BleReadPump.emptyRetriesAfterWrite)
    }

    @Test("Three consecutive failures declare the link lost exactly once")
    func threeFailuresLoseLinkOnce() async {
        let radio = ScriptedRadio([.unreachable("u1"), .failed("f2"), .unreachable("u3")])
        let lost = Recorder<String>()
        let stats = BleLinkStats()
        let pump = Self.makePump(radio, stats: stats)
        pump.onLinkLost = { lost.append($0) }

        #expect(await pump.drain(.poll))   // 1st failure: wait for the next trigger
        #expect(await pump.drain(.poll))   // 2nd
        #expect(!(await pump.drain(.poll)))  // 3rd → lost
        #expect(!(await pump.drain(.poll)))  // stays lost, no second report

        #expect(lost.values.count == 1)
        #expect(lost.values.first?.contains("3 consecutive") == true)
        #expect(stats.snapshot().readFailures == 3)
        #expect(radio.reads == 3)
    }

    @Test("A successful read resets the failure counter")
    func successResetsCounter() async {
        let radio = ScriptedRadio([
            .failed("f1"), .failed("f2"), .of(Self.a), .empty, .failed("f3"), .failed("f4"),
        ])
        let lost = Recorder<String>()
        let pump = Self.makePump(radio)
        pump.onLinkLost = { lost.append($0) }

        for _ in 0..<5 {
            await pump.drain(.poll)
        }

        #expect(lost.values.isEmpty)
        #expect(pump.consecutiveFailureCount == 2)
    }

    @Test("Errors thrown by the read count as failures, not crashes")
    func thrownErrorsAreFailures() async {
        struct Disposed: Error {}
        let calls = Recorder<Int>()
        let lost = Recorder<String>()
        let pump = BleReadPump(
            readOnce: {
                calls.append(1)
                throw Disposed()
            },
            onData: { _ in },
            stats: BleLinkStats(),
            pollInterval: .seconds(10),
            delay: Self.noDelay
        )
        pump.onLinkLost = { lost.append($0) }

        for _ in 0..<3 {
            await pump.drain(.poll)
        }

        #expect(calls.values.count == 3)
        #expect(lost.values.count == 1)
    }

    @Test("The run loop wakes on a signal and polls on its own when nothing is announced")
    func runLoopWakesAndPolls() async {
        let radio = ScriptedRadio([.of(Self.a)])
        let got = Recorder<Data>()
        let stats = BleLinkStats()
        let pump = Self.makePump(radio, got: got, stats: stats, pollInterval: .milliseconds(40))
        let run = Task { await pump.run() }

        pump.signal(.notify)
        await Self.waitUntil { got.values.count == 1 }
        #expect(got.values.count == 1)

        // No further signal: the safety poll must keep looking on its own.
        await Self.waitUntil { stats.snapshot().drainsPoll >= 2 }
        #expect(stats.snapshot().drainsPoll >= 2)

        run.cancel()
        await run.value  // cancellation ends the loop
    }

    @Test("Signals before the pump wakes collapse into one drain with the strongest trigger")
    func signalsCollapse() async {
        let radio = ScriptedRadio()
        let stats = BleLinkStats()
        let pump = Self.makePump(radio, stats: stats)

        pump.signal(.notify)
        pump.signal(.write)  // write beats notify: it brings the empty-read retries
        pump.signal(.notify)
        let run = Task { await pump.run() }

        await Self.waitUntil { radio.reads >= 1 + BleReadPump.emptyRetriesAfterWrite }
        try? await Task.sleep(for: .milliseconds(50))
        run.cancel()
        await run.value

        let snapshot = stats.snapshot()
        #expect(snapshot.drainsWrite == 1)
        #expect(snapshot.drainsNotify == 0)
        #expect(radio.reads == 1 + BleReadPump.emptyRetriesAfterWrite)
    }

    @Test("The poll interval can change while the pump runs")
    func pollIntervalChangesLive() async {
        let radio = ScriptedRadio()
        let stats = BleLinkStats()
        let pump = Self.makePump(radio, stats: stats, pollInterval: .seconds(10))
        let run = Task { await pump.run() }

        pump.pollInterval = .milliseconds(20)
        pump.signal(.notify)  // wakes the 10 s wait; the next wait uses the new interval
        await Self.waitUntil { stats.snapshot().drainsPoll >= 2 }
        #expect(stats.snapshot().drainsPoll >= 2)

        run.cancel()
        await run.value
    }

    @Test("The link-stats log line carries the numbers a bug report needs")
    func logLine() {
        let stats = BleLinkStats()
        let connectedAt = Date(timeIntervalSince1970: 1_800_000_000)
        stats.reset(connectedAt: connectedAt, pollInterval: .milliseconds(250), connectRssiDbm: -78)
        stats.setNotifySubscribed(true, pollInterval: .milliseconds(1500))
        stats.countRead(.data, bytes: 120)
        stats.countRead(.empty, bytes: 0)
        stats.countRead(.empty, bytes: 0)
        stats.countRead(.empty, bytes: 0)
        stats.countRead(.unreachable, bytes: 0)
        stats.countNotify()
        stats.countDrain(.notify)
        stats.countDrain(.poll)
        stats.countWrite(ok: true)
        stats.countWrite(ok: false)

        let snapshot = stats.snapshot(now: connectedAt.addingTimeInterval(3_723))
        #expect(snapshot.emptyReadPercent == 60)  // 3 of 5
        let line = snapshot.toLogLine()
        #expect(line.contains("up 01:02:03"))
        #expect(line.contains("connect RSSI -78 dBm"))
        #expect(line.contains("reads 5 (60 % empty, 1 with data, 1 failed, 120 bytes)"))
        #expect(line.contains("notifies 1 (subscribed: yes)"))
        #expect(line.contains("drains 1 notify / 0 write / 1 poll@1.5s / 0 initial"))
        #expect(line.contains("writes 2 (1 failed)"))
    }

    @Test("Empty percent is zero before the first read; reset clears the counters")
    func emptyPercentAndReset() {
        let stats = BleLinkStats()
        #expect(stats.snapshot().emptyReadPercent == 0)
        #expect(stats.snapshot().toLogLine().contains("connect RSSI n/a"))

        stats.countRead(.empty, bytes: 0)
        stats.countWrite(ok: false)
        stats.reset(connectedAt: Date(), pollInterval: .milliseconds(250), connectRssiDbm: nil)
        let snapshot = stats.snapshot()
        #expect(snapshot.readsTotal == 0)
        #expect(snapshot.writes == 0)
        #expect(snapshot.toLogLine().contains("poll@0.25s"))
    }
}
