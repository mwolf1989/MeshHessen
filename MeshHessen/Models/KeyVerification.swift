import Foundation

/// Where the device's manual key verification stands, as it reports it to the client.
enum KeyVerificationStep: Equatable, Sendable {
    /// Another node started a verification with us: show our security number, to be
    /// passed on outside the mesh.
    case numberInform
    /// The other node answered our request: the user has to type its security number.
    case numberRequest
    /// Both sides agree on the number: compare the verification code and accept or reject.
    case final
    /// The device refuses the verification (licensed / ham mode has no PKI).
    case unavailable
}

/// One step of the handshake (`FromRadio.clientNotification` with a key-verification payload).
/// `code` is the 8-character verification code when the device delivered it, else nil.
struct KeyVerificationEvent: Equatable, Sendable {
    var step: KeyVerificationStep
    var nonce: UInt64
    var remoteName: String
    var securityNumber: UInt32
    var isSender: Bool
    var code: String?
}
