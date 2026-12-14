import Foundation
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
}
