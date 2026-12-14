import Foundation
import Observation

/// What a key verification session needs from the radio. `MeshtasticProtocolService`
/// is the real one; tests record the calls.
@MainActor
protocol KeyVerificationDriver: AnyObject {
    func startKeyVerification(remote: UInt32) async -> Bool
    func provideSecurityNumber(nonce: UInt64, number: UInt32) async -> Bool
    func finishKeyVerification(nonce: UInt64, accept: Bool) async -> Bool
    func computeOutgoingVerificationCode(remote: UInt32, nonce: UInt64, number: UInt32) -> String?
}

/// Guides one manual key verification through the device's handshake, in either role
/// (port of Windows `KeyVerificationWindow`). We started it: wait for the other node, type
/// its security number, compare the code. Another node started it: show our security number,
/// then compare the code. The device ends a session after 60 seconds without progress, so
/// every phase carries that deadline; cancelling an open session tells the device.
@Observable
@MainActor
final class KeyVerificationSession: Identifiable {
    enum Phase: Equatable {
        case requesting, enterNumber, checking, showNumber, compare, done, failed
    }

    /// The device's own idle timeout (KEY_VERIFICATION_TIMEOUT_SECS).
    nonisolated static let defaultSessionTimeout: Duration = .seconds(60)
    /// Checking the number is local to the device; no "final" notice shortly after
    /// means it did not match.
    nonisolated static let defaultNumberCheckTimeout: Duration = .seconds(6)

    let id = UUID()
    /// The node to verify, or 0 when the session did not start in this client.
    let remoteId: UInt32
    private(set) var remoteName: String
    private(set) var phase: Phase = .requesting
    private(set) var nonce: UInt64 = 0
    private(set) var number: UInt32 = 0
    /// The verification code to compare; nil when the device did not deliver it and it
    /// could not be computed here.
    private(set) var code: String?
    private(set) var lead = ""
    private(set) var hint = ""
    private(set) var hintIsWarning = false
    /// True while a message to the device is on its way (buttons are disabled).
    private(set) var isSending = false
    /// Text of the security-number field.
    var numberText = ""

    /// Called after the user accepted. The id is 0 when another node started the
    /// verification: the device then names the node only by its long name.
    @ObservationIgnored var onVerified: ((UInt32, String) -> Void)?

    @ObservationIgnored private let driver: any KeyVerificationDriver
    @ObservationIgnored private let sessionTimeout: Duration
    @ObservationIgnored private let numberCheckTimeout: Duration
    @ObservationIgnored private var deadlineTask: Task<Void, Never>?
    @ObservationIgnored private var deadlineGeneration = 0

    init(
        driver: any KeyVerificationDriver,
        remoteId: UInt32,
        remoteName: String,
        sessionTimeout: Duration = KeyVerificationSession.defaultSessionTimeout,
        numberCheckTimeout: Duration = KeyVerificationSession.defaultNumberCheckTimeout
    ) {
        self.driver = driver
        self.remoteId = remoteId
        self.remoteName = remoteName
        self.sessionTimeout = sessionTimeout
        self.numberCheckTimeout = numberCheckTimeout
        render()
    }

    // MARK: - State for the view

    /// True once the session ended, successfully or not: a new handshake needs a new session.
    var isFinished: Bool { phase == .done || phase == .failed }

    /// The big monospaced value: our security number or the code to compare.
    var displayedValue: String? {
        switch phase {
        case .showNumber: return KeyVerificationCode.formatNumber(number)
        case .compare:    return code
        default:          return nil
        }
    }

    var showsNumberField: Bool { phase == .enterNumber || phase == .checking }
    var isNumberFieldEnabled: Bool { phase == .enterNumber && !isSending }
    var isBusy: Bool { phase == .requesting || phase == .checking }
    var showsPrimaryButton: Bool { phase == .enterNumber || phase == .compare }
    var showsRejectButton: Bool { phase == .compare }

    var primaryButtonTitle: String {
        phase == .compare ? String(localized: "Codes match") : String(localized: "Continue")
    }

    var closeButtonTitle: String {
        isFinished ? String(localized: "Close") : String(localized: "Cancel")
    }

    // MARK: - Actions

    /// Starts a verification with `remoteId` (sessions this client opens).
    func start() async {
        setPhase(.requesting)
        isSending = true
        let sent = await driver.startKeyVerification(remote: remoteId)
        isSending = false
        if !sent { fail(Self.sendFailedText) }
    }

    /// Feeds a handshake step from the device into the session.
    func handle(_ event: KeyVerificationEvent) {
        guard !isFinished else { return }
        // A step of another session (the device has a single slot, but a late notice can still arrive).
        if nonce != 0, event.nonce != 0, event.nonce != nonce { return }
        let name = event.remoteName.trimmingCharacters(in: .whitespacesAndNewlines)
        if remoteId == 0, !name.isEmpty, name != "Unknown" {
            remoteName = event.remoteName
        }

        switch event.step {
        case .unavailable:
            fail(String(localized: "There is no key verification in licensed (ham) mode."))
        case .numberRequest:
            nonce = event.nonce
            setPhase(.enterNumber)
        case .numberInform:
            nonce = event.nonce
            number = event.securityNumber
            setPhase(.showNumber)
        case .final:
            nonce = event.nonce
            var code = event.code
            if code == nil, event.isSender, remoteId != 0, number != 0 {
                code = driver.computeOutgoingVerificationCode(remote: remoteId, nonce: nonce, number: number)
            }
            self.code = code
            setPhase(.compare)
        }
    }

    /// The primary button: send the typed number, or accept the code comparison.
    func submit() async {
        guard !isSending else { return }
        switch phase {
        case .enterNumber:
            guard let parsed = KeyVerificationCode.parseNumber(numberText) else {
                showWarning(String(localized: "Please enter the six-digit number."))
                return
            }
            number = parsed
            setPhase(.checking)
            isSending = true
            let sent = await driver.provideSecurityNumber(nonce: nonce, number: parsed)
            isSending = false
            if !sent { fail(Self.sendFailedText) }
        case .compare:
            await finish(accept: true)
        default:
            break
        }
    }

    /// "Codes differ".
    func reject() async {
        await finish(accept: false)
    }

    /// Closing the window: an open session is cancelled on the device, otherwise it stays
    /// busy for a minute. The message goes out from an unstructured task so a cancelled view
    /// task cannot swallow it. Returns that task (tests await it), nil when nothing was open.
    @discardableResult
    func cancelIfOpen() -> Task<Void, Never>? {
        guard !isFinished else { return nil }
        stopDeadline()
        let nonce = self.nonce
        phase = .failed
        render()
        let driver = self.driver
        return Task { @MainActor in
            _ = await driver.finishKeyVerification(nonce: nonce, accept: false)
        }
    }

    /// The phase's deadline ran out (called by the timer; tests call it directly).
    func deadlineElapsed() {
        stopDeadline()
        switch phase {
        case .checking:
            // The firmware drops a wrong number without a word and keeps the session open.
            setPhase(.enterNumber)
            showWarning(String(localized: "The number does not match the other node's answer. Please enter it again."))
        case .requesting:
            fail(String(
                localized: "No answer from \(remoteName). The node is out of reach, busy with another verification, or its firmware does not know key verification."
            ))
        case .enterNumber, .showNumber, .compare:
            fail(String(localized: "The verification expired. The device ends it after 60 seconds without progress."))
        case .done, .failed:
            break
        }
    }

    // MARK: - Private

    private static var sendFailedText: String {
        String(localized: "Sending to the device failed.")
    }

    private func finish(accept: Bool) async {
        guard phase == .compare, !isSending else { return }
        stopDeadline()
        isSending = true
        let sent = await driver.finishKeyVerification(nonce: nonce, accept: accept)
        isSending = false
        guard phase == .compare else { return }
        guard sent else {
            fail(Self.sendFailedText)
            return
        }
        if accept {
            phase = .done
            render()
            lead = String(localized: "The key of \(remoteName) is now marked as verified.")
            onVerified?(remoteId, remoteName)
        } else {
            phase = .failed
            render()
            lead = String(localized: "Verification rejected. The key stays unverified.")
        }
    }

    private func fail(_ text: String) {
        stopDeadline()
        phase = .failed
        render()
        lead = text
    }

    private func showWarning(_ text: String) {
        hint = text
        hintIsWarning = true
    }

    private func setPhase(_ newPhase: Phase) {
        phase = newPhase
        render()
        startDeadline(newPhase == .checking ? numberCheckTimeout : sessionTimeout)
    }

    private func startDeadline(_ interval: Duration) {
        stopDeadline()
        let generation = deadlineGeneration
        deadlineTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
            guard let self, self.deadlineGeneration == generation else { return }
            self.deadlineElapsed()
        }
    }

    private func stopDeadline() {
        deadlineGeneration &+= 1
        deadlineTask?.cancel()
        deadlineTask = nil
    }

    /// Lead and hint text of the current phase (Windows `Render()`).
    private func render() {
        hint = ""
        hintIsWarning = false
        switch phase {
        case .requesting:
            lead = String(localized: "Request sent to \(remoteName). Waiting for the answer …")
            hint = String(localized: "The node has to be reachable. It accepts one request per minute at most.")
        case .enterNumber:
            lead = String(
                localized: "\(remoteName) now shows a six-digit security number. Have it told to you over a second channel, for example in person or on the phone, and enter it here."
            )
            hint = String(localized: "The device ends the verification after 60 seconds without input.")
        case .checking:
            lead = String(localized: "Checking the number …")
        case .showNumber:
            lead = String(localized: "\(remoteName) wants to verify keys. Tell that person this security number:")
            hint = String(
                localized: "Pass the number on over a second channel, for example in person or on the phone. Do not send it over the mesh. If you do not know the person, cancel."
            )
        case .compare:
            lead = code != nil
                ? String(localized: "Compare this verification code with the one \(remoteName) sees:")
                : String(
                    localized: "The verification code cannot be computed here because the key of \(remoteName) was not known yet. Read it from your device's display and compare it with the other side's."
                )
            hint = String(
                localized: "Confirm only if both codes are the same character by character. Upper and lower case matter."
            )
        case .done, .failed:
            break
        }
    }
}

extension MeshtasticProtocolService: KeyVerificationDriver {}
