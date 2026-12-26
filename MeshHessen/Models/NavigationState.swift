import Foundation

// MARK: - Navigation State (Router)

/// URL-based deep-link navigation state — modelled after official Meshtastic app.
/// Schema: `meshhessen:///messages?channelId=X`
///         `meshhessen:///nodes?nodenum=X`
///         `meshhessen:///map?nodenum=X`
///         `meshhessen:///settings/lora`
struct NavigationState: Hashable {

    // MARK: - Tab

    enum Tab: String, Hashable {
        case messages
        case nodes
        case channels
        case map
        case settings
        case debug
        case info
    }

    var selectedTab: Tab = .messages

    // MARK: - Sub-states

    var messages: MessagesNavigationState?
    var nodeListSelectedNodeNum: UInt32?
    var map: MapNavigationState?
    var settings: SettingsNavigationState?
}

// MARK: - Messages Navigation

enum MessagesNavigationState: Hashable {
    case channels(channelId: Int? = nil, messageId: UInt32? = nil)
    case directMessages(userNum: UInt32? = nil, messageId: UInt32? = nil)
}

// MARK: - Map Navigation

enum MapNavigationState: Hashable {
    case selectedNode(UInt32)
    case waypoint(UInt32)
}

// MARK: - Settings Navigation

enum SettingsNavigationState: String, Hashable, CaseIterable, Identifiable {
    case about
    case appSettings
    case lora
    case channels
    case user
    case bluetooth
    case device
    case display
    case network
    case position
    case power
    case mqtt
    case serial
    case security
    case telemetry
    case debugLogs
    case appFiles

    var id: String { rawValue }
}
