import Foundation
import SwiftProtobuf
import Testing

@testable import MeshHessen

/// Plan 043: TCP favourites / recent hosts / network search, auto-connect, header battery
/// and Bluetooth signal, node log over Bluetooth.
@Suite("Connection UX")
struct ConnectionUXTests {
    // MARK: - TCP addresses (Windows IssueFollowupTests #113)

    @Test(
        "An address parses with and without port",
        arguments: [
            ("192.168.1.50", "192.168.1.50", 4403),
            (" meshnode.local ", "meshnode.local", 4403),
            ("192.168.1.50:4404", "192.168.1.50", 4404),
            ("[fe80::1]", "fe80::1", 4403),
            ("[fe80::1]:4500", "fe80::1", 4500),
            ("fe80::1", "fe80::1", 4403),
        ]
    )
    func addressParses(text: String, host: String, port: Int) throws {
        let parsed = try #require(TcpEndpoint.tryParseAddress(text))
        #expect(parsed.host == host)
        #expect(parsed.port == port)
    }

    @Test(
        "What is no address is rejected",
        arguments: ["", "   ", ":4403", "host:", "host:0", "host:70000", "host:44o3", "[fe80::1", "[fe80::1]4403"]
    )
    func addressRejected(text: String) {
        #expect(TcpEndpoint.tryParseAddress(text) == nil)
    }

    @Test("An endpoint keeps any name through the settings encoding")
    func endpointRoundTrip() throws {
        let named = TcpEndpoint(host: "192.168.1.50", port: 4403, name: "Dach | Süd = Solar")
        let v6 = TcpEndpoint(host: "fe80::1", port: 4500)
        let data = try JSONEncoder().encode([named, v6])
        #expect(try JSONDecoder().decode([TcpEndpoint].self, from: data) == [named, v6])
        #expect(v6.address == "[fe80::1]:4500")
        #expect(named.address == "192.168.1.50:4403")
    }

    @Test("Recent addresses are newest first without doubles")
    func recentNewestFirst() {
        var recent: [TcpEndpoint] = []
        TcpEndpointLists.remember(&recent, TcpEndpoint(host: "a", port: 4403, name: "Alpha"))
        TcpEndpointLists.remember(&recent, TcpEndpoint(host: "b", port: 4403))
        TcpEndpointLists.remember(&recent, TcpEndpoint(host: "A", port: 4403))   // same address, no name this time
        #expect(recent.map(\.host) == ["A", "b"])
        #expect(recent[0].name == "Alpha")                                       // the known name stays

        TcpEndpointLists.remember(&recent, TcpEndpoint(host: "a", port: 4404))   // another port is another node
        #expect(recent.count == 3)

        for i in 0..<20 {
            TcpEndpointLists.remember(&recent, TcpEndpoint(host: "h\(i)", port: 4403))
        }
        #expect(recent.count == TcpEndpointLists.maxRecent)
        #expect(recent[0].host == "h19")
    }

    @Test("The connected node's name lands on its recent entry")
    func noteNodeName() {
        var recent = [TcpEndpoint(host: "10.0.0.5", port: 4403), TcpEndpoint(host: "10.0.0.6", port: 4403)]
        #expect(TcpEndpointLists.noteName(&recent, host: "10.0.0.5", port: 4403, name: "Turm Nord"))
        #expect(recent[0].name == "Turm Nord")
        #expect(!TcpEndpointLists.noteName(&recent, host: "10.0.0.5", port: 4403, name: "Turm Nord"))
        #expect(!TcpEndpointLists.noteName(&recent, host: "10.0.0.6", port: 4403, name: "  "))
        #expect(!TcpEndpointLists.noteName(&recent, host: "10.0.0.9", port: 4403, name: "Fremd"))
        #expect(recent[1].name.isEmpty)
    }

    @Test("The host list shows favourites, then recent, then found — each address once")
    func hostListOrder() {
        var favorites: [TcpEndpoint] = []
        TcpEndpointLists.setFavorite(&favorites, TcpEndpoint(host: "10.0.0.2", port: 4403, name: "Turm"))
        TcpEndpointLists.setFavorite(&favorites, TcpEndpoint(host: "10.0.0.1", port: 4403, name: "Dach"))
        TcpEndpointLists.setFavorite(&favorites, TcpEndpoint(host: "10.0.0.2", port: 4403, name: "Kirchturm"))  // rename
        #expect(favorites.map(\.name) == ["Dach", "Kirchturm"])

        let recent = [TcpEndpoint(host: "10.0.0.1", port: 4403, name: "DACH"), TcpEndpoint(host: "10.0.0.9", port: 4403)]
        let found = [
            TcpEndpoint(host: "10.0.0.9", port: 4403, name: "X"),
            TcpEndpoint(host: "10.0.0.7", port: 4403, name: "NEU (!a1b2c3d4)"),
        ]

        let choices = TcpEndpointLists.buildChoices(favorites: favorites, recent: recent, discovered: found)
        #expect(choices.map(\.kind) == [.favorite, .favorite, .recent, .discovered])
        #expect(choices.map(\.host) == ["10.0.0.1", "10.0.0.2", "10.0.0.9", "10.0.0.7"])
        #expect(choices[0].label.contains("Dach"))
        #expect(choices[0].label.contains("10.0.0.1:4403"))
        #expect(choices[0].label.hasPrefix("★"))
        #expect(choices[2].label.hasPrefix("🕘"))
        #expect(choices[3].label.hasPrefix("🔍"))
        #expect(choices[3].port == 4403)
        #expect(Set(choices.map(\.id)).count == choices.count)

        #expect(TcpEndpointLists.removeFavorite(&favorites, TcpEndpoint(host: "10.0.0.1", port: 4403)))
        #expect(!TcpEndpointLists.removeFavorite(&favorites, TcpEndpoint(host: "10.0.0.1", port: 4403)))
    }

    // MARK: - Settings

    private func withSuite(_ name: String, _ body: (UserDefaults) throws -> Void) throws {
        let suiteName = "MeshHessenTests.ConnectionUX.\(name).\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try body(defaults)
    }

    @Test("Favourite and recent hosts persist across SettingsService instances")
    func hostListsRoundTrip() throws {
        try withSuite("RoundTrip") { defaults in
            let settings = SettingsService(defaults: defaults)
            #expect(settings.tcpFavoriteHosts.isEmpty)
            #expect(settings.tcpRecentHosts.isEmpty)

            settings.tcpFavoriteHosts = [TcpEndpoint(host: "meshnode.local", port: 4403, name: "Dach")]
            settings.rememberTcpHost("10.0.0.5", port: 4404)
            settings.noteTcpNodeName("Turm Nord", host: "10.0.0.5", port: 4404)

            let reloaded = SettingsService(defaults: defaults)
            #expect(reloaded.tcpFavoriteHosts == [TcpEndpoint(host: "meshnode.local", port: 4403, name: "Dach")])
            #expect(reloaded.tcpRecentHosts == [TcpEndpoint(host: "10.0.0.5", port: 4404, name: "Turm Nord")])

            reloaded.tcpRecentHosts = []
            #expect(SettingsService(defaults: defaults).tcpRecentHosts.isEmpty)
        }
    }

    @Test("The single last TCP host of older versions seeds the recent hosts once")
    func lastTcpHostMigration() throws {
        try withSuite("Migration") { defaults in
            defaults.set("192.168.4.20", forKey: "lastTcpHost")
            defaults.set(4410, forKey: "lastTcpPort")
            let settings = SettingsService(defaults: defaults)
            #expect(settings.tcpRecentHosts == [TcpEndpoint(host: "192.168.4.20", port: 4410)])

            // Cleared by the user: not seeded again.
            settings.tcpRecentHosts = []
            #expect(SettingsService(defaults: defaults).tcpRecentHosts.isEmpty)
        }
        try withSuite("NoMigration") { defaults in
            #expect(SettingsService(defaults: defaults).tcpRecentHosts.isEmpty)
        }
    }

    // MARK: - Network search

    @Test("A node's TXT record becomes \"SHORT (!id)\"")
    func txtDisplayName() {
        #expect(MeshtasticServiceBrowser.displayName(txt: ["shortname": "NEU", "id": "!a1b2c3d4"]) == "NEU (!a1b2c3d4)")
        #expect(MeshtasticServiceBrowser.displayName(txt: ["shortname": " NEU "]) == "NEU")
        #expect(MeshtasticServiceBrowser.displayName(txt: ["id": "!a1b2c3d4", "pio_env": "heltec-v3"]) == "!a1b2c3d4")
        #expect(MeshtasticServiceBrowser.displayName(txt: [:]) == "")
    }

    // MARK: - Auto-connect at launch

    private func autoConnectSettings(_ defaults: UserDefaults) -> SettingsService {
        let settings = SettingsService(defaults: defaults)
        settings.autoConnectOnStart = true
        return settings
    }

    @Test("Auto-connect is off by default and with the setting off")
    func autoConnectOff() throws {
        try withSuite("AutoOff") { defaults in
            let settings = SettingsService(defaults: defaults)
            #expect(!settings.autoConnectOnStart)
            settings.lastConnectionType = .tcp
            settings.lastTcpHost = "10.0.0.5"
            #expect(AppCoordinator.autoConnectTarget(settings: settings, availablePorts: []) == nil)
        }
    }

    @Test("Serial auto-connect needs the last port to be present")
    func autoConnectSerial() throws {
        try withSuite("AutoSerial") { defaults in
            let settings = autoConnectSettings(defaults)
            settings.lastConnectionType = .serial
            settings.lastComPort = "/dev/cu.usbserial-1"
            #expect(AppCoordinator.autoConnectTarget(settings: settings, availablePorts: ["/dev/cu.other"]) == nil)

            let target = try #require(
                AppCoordinator.autoConnectTarget(settings: settings, availablePorts: ["/dev/cu.usbserial-1"])
            )
            #expect(target.0 == .serial)
            guard case .serial(let port, _) = target.1 else {
                Issue.record("expected serial parameters")
                return
            }
            #expect(port == "/dev/cu.usbserial-1")
        }
    }

    @Test("Bluetooth auto-connect needs a stored peripheral identifier")
    func autoConnectBluetooth() throws {
        try withSuite("AutoBle") { defaults in
            let settings = autoConnectSettings(defaults)
            settings.lastConnectionType = .bluetooth
            settings.lastBluetoothDeviceName = "Meshtastic_1a2b"
            #expect(AppCoordinator.autoConnectTarget(settings: settings, availablePorts: []) == nil)

            let identifier = UUID().uuidString
            settings.lastBluetoothDeviceIdentifier = identifier
            let target = try #require(AppCoordinator.autoConnectTarget(settings: settings, availablePorts: []))
            #expect(target.0 == .bluetooth)
            guard case .bluetooth(let address, let name) = target.1 else {
                Issue.record("expected Bluetooth parameters")
                return
            }
            #expect(address == identifier)
            #expect(name == "Meshtastic_1a2b")
        }
    }

    @Test("TCP auto-connect uses the last used address, not a favourite")
    func autoConnectTcp() throws {
        try withSuite("AutoTcp") { defaults in
            let settings = autoConnectSettings(defaults)
            settings.lastConnectionType = .tcp
            settings.lastTcpHost = "10.0.0.5"
            settings.lastTcpPort = 4404
            settings.tcpFavoriteHosts = [TcpEndpoint(host: "10.0.0.1", port: 4403, name: "Aaa first by name")]

            let target = try #require(AppCoordinator.autoConnectTarget(settings: settings, availablePorts: []))
            #expect(target.0 == .tcp)
            guard case .tcp(let host, let port) = target.1 else {
                Issue.record("expected TCP parameters")
                return
            }
            #expect(host == "10.0.0.5")
            #expect(port == 4404)

            settings.lastTcpHost = "  "
            #expect(AppCoordinator.autoConnectTarget(settings: settings, availablePorts: []) == nil)
        }
    }

    @Test("TCP auto-connect does not dial the placeholder host when none was ever stored")
    func autoConnectTcpFreshInstall() throws {
        try withSuite("AutoTcpFresh") { defaults in
            let settings = autoConnectSettings(defaults)
            settings.lastConnectionType = .tcp
            #expect(!settings.hasStoredTcpHost)
            #expect(AppCoordinator.autoConnectTarget(settings: settings, availablePorts: []) == nil)
        }
    }

    // MARK: - Header battery and Bluetooth signal

    @Test("Battery header text: plug, percent, voltage only, nothing")
    func batteryHeaderText() {
        #expect(BatteryDisplay.headerText(level: 101, voltage: 4.2) == "🔌")
        #expect(BatteryDisplay.headerText(level: 87, voltage: 3.98) == "🔋 87 %")
        #expect(BatteryDisplay.headerText(level: 0, voltage: 3.98) == "🔋 3.98 V")
        #expect(BatteryDisplay.headerText(level: 0, voltage: 0) == "")
        #expect(BatteryReading(level: 0, voltage: 0) == nil)
    }

    @Test("Battery warning colour: none on external power, amber below 50, red below 20")
    func batteryWarning() {
        #expect(BatteryDisplay.warning(level: 101) == nil)
        #expect(BatteryDisplay.warning(level: 0) == nil)
        #expect(BatteryDisplay.warning(level: 50) == nil)
        #expect(BatteryDisplay.warning(level: 45) == .low)
        #expect(BatteryDisplay.warning(level: 20) == .low)
        #expect(BatteryDisplay.warning(level: 15) == .critical)
    }

    @Test("A node's battery reading follows its device metrics")
    func batteryReadingFromNode() throws {
        let node = NodeInfo(id: 0x1234, nodeId: "!00001234", shortName: "T", longName: "Test")
        #expect(BatteryReading(node: node) == nil)
        node.batteryLevel = 101
        let reading = try #require(BatteryReading(node: node))
        #expect(reading.isExternallyPowered == node.isExternallyPowered)
        #expect(BatteryDisplay.headerText(reading) == "🔌")
    }

    @Test(
        "Bluetooth signal wording: good from -70, fair from -85, weak below",
        arguments: [(-50, BleSignalQuality.good), (-70, .good), (-71, .fair), (-85, .fair), (-86, .weak), (-100, .weak)]
    )
    func bleSignalQuality(rssi: Int, expected: BleSignalQuality) {
        #expect(BleSignalQuality(rssi: rssi) == expected)
    }

    @Test("The Bluetooth header prefers the live RSSI over the one heard when connecting")
    func bleHeaderText() {
        let stats = BleLinkStats()
        stats.reset(connectedAt: Date(), pollInterval: .milliseconds(1500), connectRssiDbm: -87)
        let snapshot = stats.snapshot()
        #expect(BleLinkStatsText.headerText(snapshot, liveRssiDbm: nil) == "📶 -87 dBm")
        #expect(BleLinkStatsText.headerText(snapshot, liveRssiDbm: -66) == "📶 -66 dBm")
        stats.reset(connectedAt: Date(), pollInterval: .milliseconds(1500), connectRssiDbm: nil)
        #expect(BleLinkStatsText.headerText(stats.snapshot(), liveRssiDbm: nil) == "📶 ?")
        #expect(BleLinkStatsText.formatUptime(75) == "1:15")
        #expect(BleLinkStatsText.formatUptime(3_725) == "1:02:05")
    }

    // MARK: - Node log over Bluetooth

    private func logRecord(_ level: Meshtastic_LogRecord.Level, source: String, message: String) throws -> Data {
        var record = Meshtastic_LogRecord()
        record.level = level
        record.source = source
        record.message = message
        return try record.serializedData()
    }

    @Test(
        "A log record becomes \"[NODE] LEVEL source: message\"",
        arguments: [
            (Meshtastic_LogRecord.Level.critical, "CRIT"),
            (.error, "ERROR"),
            (.warning, "WARN"),
            (.info, "INFO"),
            (.debug, "DEBUG"),
            (.trace, "TRACE"),
            (.unset, "LOG"),
        ]
    )
    func nodeLogLevels(level: Meshtastic_LogRecord.Level, name: String) throws {
        let data = try logRecord(level, source: "RadioIf", message: "Packet sent\r\n")
        #expect(NodeLogFormatter.line(from: data) == "[NODE] \(name) RadioIf: Packet sent")
    }

    @Test("A log record without source has no source part")
    func nodeLogWithoutSource() throws {
        let data = try logRecord(.info, source: "", message: "Booted\n")
        #expect(NodeLogFormatter.line(from: data) == "[NODE] INFO: Booted")
    }

    @Test("Garbage and empty values give no log line")
    func nodeLogGarbage() {
        #expect(NodeLogFormatter.line(from: Data([0xFF, 0xFF, 0xFF, 0xFF])) == nil)
        #expect(NodeLogFormatter.line(from: Data()) == nil)
        #expect(NodeLogFormatter.plainTextLine(from: Data("DEBUG | 12:00:01 hello\n".utf8)) == "[NODE] DEBUG | 12:00:01 hello")
    }
}
