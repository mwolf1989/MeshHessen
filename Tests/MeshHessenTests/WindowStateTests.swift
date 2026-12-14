import Foundation
import Testing

@testable import MeshHessen

@Suite("Window reopen state")
struct WindowStateTests {
    @Test("A window closed by quitting keeps its reopen flag")
    func closingWhileTerminatingKeepsFlag() {
        #expect(WindowReopenState.reopenFlagAfterClose(current: true, isTerminating: true))
    }

    @Test("A window closed by hand clears its reopen flag")
    func manualCloseClearsFlag() {
        #expect(!WindowReopenState.reopenFlagAfterClose(current: true, isTerminating: false))
        #expect(!WindowReopenState.reopenFlagAfterClose(current: false, isTerminating: false))
    }

    @Test("Quitting never sets a flag that was clear")
    func terminatingDoesNotSetFlag() {
        #expect(!WindowReopenState.reopenFlagAfterClose(current: false, isTerminating: true))
    }

    @Test("The launch-time reopen runs at most once per process")
    @MainActor
    func launchRestoreOnce() {
        _ = WindowReopenState.claimLaunchRestore()
        #expect(!WindowReopenState.claimLaunchRestore())
    }

    @Test("Reopen settings default to off and persist")
    @MainActor
    func reopenSettingsPersist() throws {
        let suite = "WindowStateTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = SettingsService(defaults: defaults)
        #expect(!settings.reopenMapWindow)
        #expect(!settings.reopenFunkEchoWindow)
        settings.reopenMapWindow = true
        settings.reopenFunkEchoWindow = true

        let reloaded = SettingsService(defaults: defaults)
        #expect(reloaded.reopenMapWindow)
        #expect(reloaded.reopenFunkEchoWindow)
    }

    @Test("The map starts attached to its tab")
    @MainActor
    func mapStartsAttached() {
        #expect(!AppState().mapDetached)
    }
}
