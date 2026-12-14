import CryptoKit
import Foundation
import SwiftProtobuf
import Testing

@testable import MeshHessen

/// Plan 038: the firmware's key verification arithmetic, the notice → step mapping and the
/// session's phase machine (ported from Windows `Fw284FollowupTests` / `KeyVerificationWindowTests`).
@Suite("Key verification")
@MainActor
struct KeyVerificationTests {
    private static let me: UInt32 = 0x11
    private static let nodeA: UInt32 = 0xA1

    private static func key(_ seed: UInt8) -> Data {
        Data((0..<32).map { seed &+ UInt8($0) })
    }

    // MARK: - Code arithmetic

    @Test("hash1 / hash2 follow the firmware's little-endian byte order")
    func hashesFollowFirmwareByteOrder() throws {
        let number: UInt32 = 123_456
        let nonce: UInt64 = 0x1122_3344_5566_7788
        let keyA = Self.key(1), keyB = Self.key(100)

        // securityNumber, nonce, initiator, responder as little-endian memory images, then both keys.
        var image = Data([0x40, 0xE2, 0x01, 0x00])                           // 123456
        image.append(contentsOf: [0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11])
        image.append(contentsOf: [0x11, 0x00, 0x00, 0x00])                    // initiator 0x11
        image.append(contentsOf: [0xA1, 0x00, 0x00, 0x00])                    // responder 0xA1
        image.append(keyA)
        image.append(keyB)
        let expected1 = Data(SHA256.hash(data: image))

        let hash1 = KeyVerificationCode.hash1(
            securityNumber: number, nonce: nonce, initiatorNum: Self.me, responderNum: Self.nodeA,
            initiatorKey: keyA, responderKey: keyB
        )
        #expect(hash1 == expected1)
        var image2 = Data([0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11])
        image2.append(expected1)
        #expect(KeyVerificationCode.hash2(nonce: nonce, hash1: hash1) == Data(SHA256.hash(data: image2)))

        // Either side derives the same code; swapped keys or a wrong number give another one.
        let code = try #require(KeyVerificationCode.forInitiator(
            securityNumber: number, nonce: nonce, ownNum: Self.me, remoteNum: Self.nodeA, ownKey: keyA, remoteKey: keyB
        ))
        #expect(KeyVerificationCode.fromHash1(hash1) == code)
        #expect(KeyVerificationCode.isCode(code))
        #expect(code != KeyVerificationCode.forInitiator(
            securityNumber: number, nonce: nonce, ownNum: Self.me, remoteNum: Self.nodeA, ownKey: keyB, remoteKey: keyA
        ))
        #expect(code != KeyVerificationCode.forInitiator(
            securityNumber: number + 1, nonce: nonce, ownNum: Self.me, remoteNum: Self.nodeA, ownKey: keyA, remoteKey: keyB
        ))
        #expect(KeyVerificationCode.forInitiator(
            securityNumber: number, nonce: nonce, ownNum: Self.me, remoteNum: Self.nodeA, ownKey: keyA, remoteKey: nil
        ) == nil)
        #expect(KeyVerificationCode.forInitiator(
            securityNumber: number, nonce: nonce, ownNum: Self.me, remoteNum: Self.nodeA,
            ownKey: Data(count: 31), remoteKey: keyB
        ) == nil)
    }

    @Test("The code uses six bits of bytes 0–3 and 5–8")
    func codeSkipsByteFour() {
        var hash1 = Data(count: 32)
        hash1.replaceSubrange(0..<9, with: [0x00, 0x04, 0xFC, 0xFF, 0xAA, 0x08, 0x10, 0x80, 0x7C])
        #expect(KeyVerificationCode.fromHash1(hash1) == "01oo 24PO")   // byte 4 (0xAA) is skipped
        #expect(KeyVerificationCode.fromHash1(Data(count: 8)) == nil)

        #expect(KeyVerificationCode.isCode("01oo 24PO"))
        #expect(!KeyVerificationCode.isCode("01oo24PO"))
        #expect(!KeyVerificationCode.isCode("01oo 24Pz"))                // 'z' is beyond 48 + 63
        #expect(!KeyVerificationCode.isCode(""))
        #expect(!KeyVerificationCode.isCode(nil))
    }

    @Test("The responder's code is read from the notice text")
    func codeFromNoticeText() {
        #expect(KeyVerificationCode.fromNoticeText(
            "Final confirmation for incoming manual key verification Verification: \n01oo 24PO"
        ) == "01oo 24PO")
        #expect(KeyVerificationCode.fromNoticeText(
            "Final confirmation for incoming manual key verification Verification: \r\n01oo 24PO"
        ) == "01oo 24PO")
        #expect(KeyVerificationCode.fromNoticeText("Final confirmation for outgoing manual key verification ") == nil)
        #expect(KeyVerificationCode.fromNoticeText("Verification: \n01o") == nil)
        #expect(KeyVerificationCode.fromNoticeText(nil) == nil)
    }

    @Test("The security number is shown and parsed in two groups")
    func securityNumberFormatAndParse() {
        #expect(KeyVerificationCode.formatNumber(1234) == "001 234")
        #expect(KeyVerificationCode.formatNumber(999_999) == "999 999")
        #expect(KeyVerificationCode.parseNumber("123 456") == 123_456)
        #expect(KeyVerificationCode.parseNumber("123\u{00A0}456") == 123_456)
        #expect(KeyVerificationCode.parseNumber("001234") == 1234)
        #expect(KeyVerificationCode.parseNumber("123-456") == 123_456)
        for bad in ["", " ", "0", "000 000", "1234567", "12a456", "12.5", "１２３"] {
            #expect(KeyVerificationCode.parseNumber(bad) == nil, "\(bad)")
        }
        #expect(KeyVerificationCode.parseNumber(nil) == nil)
    }

    // MARK: - Notice mapping

    @Test("Handshake notices map to their steps")
    func noticesMapToSteps() throws {
        var informNote = Meshtastic_ClientNotification()
        informNote.type = .keyVerificationNumberInform
        var informPayload = Meshtastic_KeyVerificationNumberInform()
        informPayload.nonce = 7
        informPayload.remoteLongname = "Anna"
        informPayload.securityNumber = 42_001
        informNote.keyVerificationNumberInform = informPayload
        let inform = try #require(MeshtasticProtocolService.keyVerificationEvent(from: informNote))
        #expect(inform.step == .numberInform)
        #expect(inform.nonce == 7)
        #expect(inform.remoteName == "Anna")
        #expect(inform.securityNumber == 42_001)

        var requestNote = Meshtastic_ClientNotification()
        var requestPayload = Meshtastic_KeyVerificationNumberRequest()
        requestPayload.nonce = 8
        requestPayload.remoteLongname = "Ben"
        requestNote.keyVerificationNumberRequest = requestPayload
        let request = try #require(MeshtasticProtocolService.keyVerificationEvent(from: requestNote))
        #expect(request.step == .numberRequest)
        #expect(request.nonce == 8)
        #expect(request.remoteName == "Ben")
        #expect(request.isSender)

        var incomingNote = Meshtastic_ClientNotification()
        incomingNote.message = "Final confirmation for incoming manual key verification Verification: \n01oo 24PO"
        var incomingFinal = Meshtastic_KeyVerificationFinal()
        incomingFinal.nonce = 9
        incomingFinal.remoteLongname = "Anna"
        incomingFinal.isSender = false
        incomingNote.keyVerificationFinal = incomingFinal
        let incoming = try #require(MeshtasticProtocolService.keyVerificationEvent(from: incomingNote))
        #expect(incoming.step == .final)
        #expect(!incoming.isSender)
        #expect(incoming.code == "01oo 24PO")

        // The initiating side's text comes from a buffer the firmware never refreshed: not trusted.
        var outgoingNote = Meshtastic_ClientNotification()
        outgoingNote.message = "Final confirmation for outgoing manual key verification Verification: \nAAAA BBBB"
        var outgoingFinal = Meshtastic_KeyVerificationFinal()
        outgoingFinal.nonce = 9
        outgoingFinal.remoteLongname = "Ben"
        outgoingFinal.isSender = true
        outgoingNote.keyVerificationFinal = outgoingFinal
        let outgoing = try #require(MeshtasticProtocolService.keyVerificationEvent(from: outgoingNote))
        #expect(outgoing.isSender)
        #expect(outgoing.code == nil)

        // The dedicated field wins once a firmware fills it.
        var fieldNote = Meshtastic_ClientNotification()
        var fieldFinal = Meshtastic_KeyVerificationFinal()
        fieldFinal.nonce = 9
        fieldFinal.isSender = true
        fieldFinal.verificationCharacters = "CCCC DDDD"
        fieldNote.keyVerificationFinal = fieldFinal
        #expect(MeshtasticProtocolService.keyVerificationEvent(from: fieldNote)?.code == "CCCC DDDD")

        var licensedNote = Meshtastic_ClientNotification()
        licensedNote.type = .keyVerificationLicensedUnavailable
        let licensed = try #require(MeshtasticProtocolService.keyVerificationEvent(from: licensedNote))
        #expect(licensed.step == .unavailable)

        var dutyNote = Meshtastic_ClientNotification()
        dutyNote.type = .dutyCycleLimitExceeded
        dutyNote.message = "Duty cycle"
        #expect(MeshtasticProtocolService.keyVerificationEvent(from: dutyNote) == nil)

        // The dialog owns the handshake steps; "unavailable" and other notices stay device notices.
        #expect(MeshtasticProtocolService.isDeviceNoticeHandledByKeyVerification(informNote))
        #expect(MeshtasticProtocolService.isDeviceNoticeHandledByKeyVerification(outgoingNote))
        #expect(!MeshtasticProtocolService.isDeviceNoticeHandledByKeyVerification(licensedNote))
        #expect(!MeshtasticProtocolService.isDeviceNoticeHandledByKeyVerification(dutyNote))
    }

    @Test("Key verification admin messages carry the right fields")
    func keyVerificationAdminBuilder() {
        let passkey = Data([9, 8, 7])
        let start = MeshtasticProtocolService.keyVerificationAdmin(
            .initiateVerification, remoteNodenum: Self.nodeA, sessionPasskey: passkey
        )
        #expect(start.keyVerification.messageType == .initiateVerification)
        #expect(start.keyVerification.remoteNodenum == Self.nodeA)
        #expect(!start.keyVerification.hasSecurityNumber)
        #expect(start.sessionPasskey == passkey)

        let provide = MeshtasticProtocolService.keyVerificationAdmin(
            .provideSecurityNumber, nonce: 77, securityNumber: 12, sessionPasskey: passkey
        )
        #expect(provide.keyVerification.messageType == .provideSecurityNumber)
        #expect(provide.keyVerification.nonce == 77)
        #expect(provide.keyVerification.securityNumber == 12)

        let reject = MeshtasticProtocolService.keyVerificationAdmin(.doNotVerify, nonce: 55, sessionPasskey: passkey)
        #expect(reject.keyVerification.messageType == .doNotVerify)
        #expect(reject.keyVerification.nonce == 55)
    }

    // MARK: - Session

    @MainActor
    private final class RecordingDriver: KeyVerificationDriver {
        enum Call: Equatable {
            case start(UInt32)
            case provide(nonce: UInt64, number: UInt32)
            case finish(nonce: UInt64, accept: Bool)
        }

        var calls: [Call] = []
        var computedCode: String?
        var succeeds = true

        func startKeyVerification(remote: UInt32) async -> Bool {
            calls.append(.start(remote))
            return succeeds
        }

        func provideSecurityNumber(nonce: UInt64, number: UInt32) async -> Bool {
            calls.append(.provide(nonce: nonce, number: number))
            return succeeds
        }

        func finishKeyVerification(nonce: UInt64, accept: Bool) async -> Bool {
            calls.append(.finish(nonce: nonce, accept: accept))
            return succeeds
        }

        func computeOutgoingVerificationCode(remote: UInt32, nonce: UInt64, number: UInt32) -> String? {
            computedCode
        }
    }

    private func event(
        _ step: KeyVerificationStep,
        nonce: UInt64,
        name: String,
        number: UInt32 = 0,
        isSender: Bool = false,
        code: String? = nil
    ) -> KeyVerificationEvent {
        KeyVerificationEvent(step: step, nonce: nonce, remoteName: name, securityNumber: number, isSender: isSender, code: code)
    }

    @Test("Started here: number, then code comparison, then accept")
    func startedHere() async {
        let driver = RecordingDriver()
        let session = KeyVerificationSession(driver: driver, remoteId: Self.nodeA, remoteName: "Anna")
        var verified: (UInt32, String)?
        session.onVerified = { verified = ($0, $1) }

        await session.start()
        #expect(driver.calls == [.start(Self.nodeA)])
        #expect(session.phase == .requesting)
        #expect(session.lead.contains("Anna"))
        #expect(!session.showsPrimaryButton && !session.showsRejectButton)   // only "cancel" while waiting
        #expect(session.closeButtonTitle == String(localized: "Cancel"))

        // The other node answered: the number field appears.
        session.handle(event(.numberRequest, nonce: 77, name: "Anna", isSender: true))
        #expect(session.phase == .enterNumber)
        #expect(session.showsNumberField && session.isNumberFieldEnabled)

        // The number goes to the device as typed; leading zeros need not be entered (000 012).
        session.numberText = "12"
        await session.submit()
        #expect(driver.calls.last == .provide(nonce: 77, number: 12))
        #expect(session.phase == .checking)

        // A step of another session is ignored.
        session.handle(event(.final, nonce: 9999, name: "Mallory", isSender: true, code: "XXXX YYYY"))
        #expect(session.phase == .checking)
        #expect(session.displayedValue == nil)

        // The device accepted the number and delivers the code.
        session.handle(event(.final, nonce: 77, name: "Anna", isSender: true, code: "CCCC DDDD"))
        #expect(session.phase == .compare)
        #expect(session.displayedValue == "CCCC DDDD")
        #expect(session.showsPrimaryButton && session.showsRejectButton)      // match, differ, cancel

        await session.submit()
        #expect(driver.calls.last == .finish(nonce: 77, accept: true))
        #expect(session.isFinished)
        #expect(verified?.0 == Self.nodeA)
        #expect(verified?.1 == "Anna")

        // A finished session has nothing to cancel on the device.
        let callCount = driver.calls.count
        #expect(session.cancelIfOpen() == nil)
        #expect(driver.calls.count == callCount)
    }

    @Test("An empty or invalid number is not sent")
    func emptyNumberIsNotSent() async {
        let driver = RecordingDriver()
        let session = KeyVerificationSession(driver: driver, remoteId: Self.nodeA, remoteName: "Anna")
        session.handle(event(.numberRequest, nonce: 77, name: "Anna", isSender: true))
        session.numberText = ""
        await session.submit()
        #expect(driver.calls.isEmpty)
        #expect(!session.isFinished)
        #expect(session.hintIsWarning)

        session.numberText = "000 000"
        await session.submit()
        #expect(driver.calls.isEmpty)
        #expect(session.phase == .enterNumber)
        await session.cancelIfOpen()?.value
    }

    @Test("Started by the other node: show our number, then reject")
    func startedByOtherNodeThenRejected() async {
        let driver = RecordingDriver()
        let session = KeyVerificationSession(driver: driver, remoteId: 0, remoteName: "?")
        var verified = false
        session.onVerified = { _, _ in verified = true }

        session.handle(event(.numberInform, nonce: 55, name: "Ben", number: 42_001))
        #expect(session.phase == .showNumber)
        #expect(session.displayedValue == "042 001")
        #expect(session.lead.contains("Ben"))                               // the device's name for the node
        #expect(!session.showsPrimaryButton && !session.showsRejectButton)

        session.handle(event(.final, nonce: 55, name: "Ben", code: "01oo 24PO"))
        #expect(session.displayedValue == "01oo 24PO")

        await session.reject()                                              // "codes differ"
        #expect(driver.calls == [.finish(nonce: 55, accept: false)])
        #expect(session.isFinished)
        #expect(!verified)
    }

    @Test("Closing an open session cancels it on the device with its nonce")
    func closeCancelsWithNonce() async {
        let driver = RecordingDriver()
        let session = KeyVerificationSession(driver: driver, remoteId: 0, remoteName: "?")
        session.handle(event(.numberInform, nonce: 55, name: "Ben", number: 42_001))

        let cancel = session.cancelIfOpen()
        #expect(session.isFinished)                                         // synchronously
        await cancel?.value
        #expect(driver.calls == [.finish(nonce: 55, accept: false)])
    }

    @Test("A missing code still offers accept and reject; the licensed refusal ends the session")
    func missingCodeAndRefusal() async {
        let driver = RecordingDriver()
        // We started it, but no key for the other node is known: no code can be computed.
        let noCode = KeyVerificationSession(driver: driver, remoteId: Self.nodeA, remoteName: "Anna")
        noCode.handle(event(.numberRequest, nonce: 77, name: "Anna", isSender: true))
        noCode.numberText = "123456"
        await noCode.submit()
        noCode.handle(event(.final, nonce: 77, name: "Anna", isSender: true))
        #expect(noCode.phase == .compare)
        #expect(noCode.displayedValue == nil)
        #expect(noCode.showsPrimaryButton && noCode.showsRejectButton)
        #expect(!noCode.isFinished)
        await noCode.cancelIfOpen()?.value

        // With both keys known the initiator's code is computed here.
        driver.computedCode = "ABCD EFGH"
        let computed = KeyVerificationSession(driver: driver, remoteId: Self.nodeA, remoteName: "Anna")
        computed.handle(event(.numberRequest, nonce: 78, name: "Anna", isSender: true))
        computed.numberText = "123 456"
        await computed.submit()
        computed.handle(event(.final, nonce: 78, name: "Anna", isSender: true))
        #expect(computed.displayedValue == "ABCD EFGH")
        await computed.cancelIfOpen()?.value

        let licensed = KeyVerificationSession(driver: driver, remoteId: Self.nodeA, remoteName: "Anna")
        licensed.handle(event(.unavailable, nonce: 0, name: ""))
        #expect(licensed.isFinished)
        #expect(!licensed.showsPrimaryButton && !licensed.showsRejectButton)
        #expect(licensed.closeButtonTitle == String(localized: "Close"))
    }

    @Test("Deadlines: checking goes back to the number, requesting fails")
    func deadlines() async {
        let driver = RecordingDriver()
        let session = KeyVerificationSession(driver: driver, remoteId: Self.nodeA, remoteName: "Anna")
        await session.start()
        session.handle(event(.numberRequest, nonce: 77, name: "Anna", isSender: true))
        session.numberText = "999 999"
        await session.submit()
        #expect(session.phase == .checking)

        session.deadlineElapsed()
        #expect(session.phase == .enterNumber)
        #expect(session.hintIsWarning)
        #expect(!session.isFinished)

        session.deadlineElapsed()
        #expect(session.phase == .failed)

        let waiting = KeyVerificationSession(driver: driver, remoteId: Self.nodeA, remoteName: "Anna")
        await waiting.start()
        waiting.deadlineElapsed()
        #expect(waiting.phase == .failed)
        #expect(waiting.lead.contains("Anna"))
    }

    @Test("The timer fires the deadline and a phase change re-arms it")
    func timerFiresDeadline() async throws {
        let driver = RecordingDriver()
        let session = KeyVerificationSession(
            driver: driver,
            remoteId: Self.nodeA,
            remoteName: "Anna",
            sessionTimeout: .seconds(1),
            numberCheckTimeout: .seconds(1)
        )
        await session.start()
        try await Task.sleep(for: .milliseconds(50))
        // Moving on before the deadline replaces the old timer with a fresh one.
        session.handle(event(.numberRequest, nonce: 77, name: "Anna", isSender: true))
        #expect(session.phase == .enterNumber)
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.phase == .enterNumber)

        let cap = ContinuousClock.now + .seconds(10)
        while session.phase != .failed, ContinuousClock.now < cap {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(session.phase == .failed)
    }

    @Test("Handshake steps are kept out of the device-notice banner; \"unavailable\" is not")
    func interceptorKeepsHandshakeOutOfBanner() {
        let notices = DeviceNoticeCenter()
        notices.interceptor = { MeshtasticProtocolService.isDeviceNoticeHandledByKeyVerification($0) }

        var inform = Meshtastic_ClientNotification()
        inform.type = .keyVerificationNumberInform
        inform.message = "Incoming Key Verification.\nSecurity Number\n042 001"
        var payload = Meshtastic_KeyVerificationNumberInform()
        payload.nonce = 7
        payload.remoteLongname = "Anna"
        payload.securityNumber = 42_001
        inform.keyVerificationNumberInform = payload
        notices.receive(inform)
        #expect(notices.current == nil)

        var licensed = Meshtastic_ClientNotification()
        licensed.type = .keyVerificationLicensedUnavailable
        licensed.message = "Key verification is unavailable in licensed (ham) mode"
        notices.receive(licensed)
        #expect(notices.current != nil)
        notices.dismiss()
    }
}
