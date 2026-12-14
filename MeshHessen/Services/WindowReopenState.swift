import Foundation

/// Which auxiliary windows reopen at the next launch (port of the Windows `MapWindowOpen` /
/// `EchoWindowOpen` settings).
///
/// A window sets its persisted reopen flag when it appears. Closing it by hand clears the
/// flag; a window that closes because the app quits keeps it. The app delegate marks the
/// quit as early as `applicationShouldTerminate`, so the decision does not depend on whether
/// SwiftUI tears the window down before or after `willTerminate`.
@MainActor
enum WindowReopenState {
    /// True once the app has started quitting.
    private(set) static var isTerminating = false
    /// The launch-time reopen runs once per process, not once per main window (⌘N).
    private static var didRestoreAtLaunch = false

    static func markTerminating() {
        isTerminating = true
    }

    /// Value of a window's reopen flag after that window closed.
    nonisolated static func reopenFlagAfterClose(current: Bool, isTerminating: Bool) -> Bool {
        isTerminating ? current : false
    }

    /// True exactly once per process: the caller then reopens the remembered windows.
    static func claimLaunchRestore() -> Bool {
        guard !didRestoreAtLaunch else { return false }
        didRestoreAtLaunch = true
        return true
    }
}
