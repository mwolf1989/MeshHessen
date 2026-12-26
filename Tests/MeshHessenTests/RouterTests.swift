import Testing
import Foundation
@testable import MeshHessen

// MARK: - Router URL Parsing Tests

@MainActor
@Suite("Router URL Routing")
struct RouterTests {

    // MARK: - Helpers

    private func makeRouter() -> Router {
        Router()
    }

    private func url(_ string: String) -> URL {
        URL(string: string)!
    }

    // MARK: - Basic Tab Navigation

    @Test("Each tab has a plain link", arguments: [
        ("messages", NavigationState.Tab.messages), ("nodes", .nodes), ("map", .map),
        ("channels", .channels), ("debug", .debug), ("info", .info),
    ])
    func routePlainTab(path: String, tab: NavigationState.Tab) {
        let router = makeRouter()
        #expect(router.route(url: url("meshhessen:///\(path)")))
        #expect(router.navigationState.selectedTab == tab)
    }

    @Test("Standard host-style deep links are accepted")
    func routeHostStyleURL() {
        let router = makeRouter()
        let handled = router.route(url: url("meshhessen://settings/lora"))

        #expect(handled)
        #expect(router.navigationState.selectedTab == .settings)
        #expect(router.navigationState.settings == .lora)
    }

    // MARK: - URL Parameters

    @Test("Route to messages with channelId parameter")
    func routeMessagesWithChannelId() {
        let router = makeRouter()
        let handled = router.route(url: url("meshhessen:///messages?channelId=3"))
        #expect(handled)
        #expect(router.navigationState.selectedTab == .messages)
        if case .channels(channelId: let id, messageId: _) = router.navigationState.messages {
            #expect(id == 3)
        } else {
            Issue.record("Expected .channels navigation state")
        }
    }

    @Test("Route to messages with userNum for DM")
    func routeMessagesWithUserNum() {
        let router = makeRouter()
        let handled = router.route(url: url("meshhessen:///messages?userNum=12345"))
        #expect(handled)
        #expect(router.navigationState.selectedTab == .messages)
        if case .directMessages(userNum: let num, messageId: _) = router.navigationState.messages {
            #expect(num == 12345)
        } else {
            Issue.record("Expected .directMessages navigation state")
        }
    }

    @Test("Route to nodes with nodenum parameter")
    func routeNodesWithNodenum() {
        let router = makeRouter()
        let handled = router.route(url: url("meshhessen:///nodes?nodenum=99887766"))
        #expect(handled)
        #expect(router.navigationState.selectedTab == .nodes)
        #expect(router.navigationState.nodeListSelectedNodeNum == 99887766)
    }

    @Test("Route to map with nodenum parameter")
    func routeMapWithNodenum() {
        let router = makeRouter()
        let handled = router.route(url: url("meshhessen:///map?nodenum=55443322"))
        #expect(handled)
        #expect(router.navigationState.selectedTab == .map)
        if case .selectedNode(let num) = router.navigationState.map {
            #expect(num == 55443322)
        } else {
            Issue.record("Expected .selectedNode map state")
        }
    }

    @Test("Hexadecimal Meshtastic node IDs are accepted")
    func routeHexNodeNumber() {
        let router = makeRouter()
        let handled = router.route(url: url("meshhessen://map?nodenum=!aabbccdd"))

        #expect(handled)
        if case .selectedNode(let num) = router.navigationState.map {
            #expect(num == 0xAABBCCDD)
        } else {
            Issue.record("Expected .selectedNode map state")
        }
    }

    // MARK: - Settings Sub-Paths

    @Test("Route to settings/bluetooth")
    func routeSettingsBluetooth() {
        let router = makeRouter()
        let handled = router.route(url: url("meshhessen:///settings/bluetooth"))
        #expect(handled)
        #expect(router.navigationState.selectedTab == .settings)
        #expect(router.navigationState.settings == .bluetooth)
    }

    @Test("Route to settings base path")
    func routeSettingsBase() {
        let router = makeRouter()
        let handled = router.route(url: url("meshhessen:///settings"))
        #expect(handled)
        #expect(router.navigationState.selectedTab == .settings)
    }

    // MARK: - Invalid URLs

    @Test("Unknown path returns false")
    func unknownPath() {
        let router = makeRouter()
        let handled = router.route(url: url("meshhessen:///nonexistent"))
        #expect(!handled)
    }

    @Test("Empty path returns false")
    func emptyPath() {
        let router = makeRouter()
        let handled = router.route(url: url("meshhessen:///"))
        #expect(!handled)
    }

    // MARK: - Programmatic Navigation

    @Test("A repeated parameter does not crash and the first value wins")
    func repeatedParameter() {
        let router = makeRouter()
        let handled = router.route(url: url("meshhessen:///messages?channelId=1&channelId=2"))
        #expect(handled)
        if case .channels(let channelId, _) = router.navigationState.messages {
            #expect(channelId == 1)
        } else {
            Issue.record("Expected .channels messages state")
        }
    }

    @Test("navigateToNodeOnMap sets correct state")
    func navigateToNodeOnMap() {
        let router = makeRouter()
        router.navigateToNodeOnMap(nodeNum: 888)
        #expect(router.navigationState.selectedTab == .map)
        if case .selectedNode(let num) = router.navigationState.map {
            #expect(num == 888)
        } else {
            Issue.record("Expected .selectedNode map state")
        }
    }
}
