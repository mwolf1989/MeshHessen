import Foundation
import Testing

@testable import MeshHessen

/// An unreachable host must end in an error or a retry, never in an endless wait.
/// Port 1 on the loopback interface refuses connections.
@Suite("Unreachable host", .timeLimit(.minutes(1)))
struct UnreachableHostTests {
    @Test("TCP connect throws and does not report a dropped connection")
    func tcpConnectThrows() async {
        let service = TcpConnectionService()
        var stateChanges: [Bool] = []
        service.onConnectionStateChanged = { stateChanges.append($0) }

        var didThrow = false
        do {
            try await service.connect(parameters: .tcp(hostname: "127.0.0.1", port: 1))
        } catch {
            didThrow = true
        }

        #expect(didThrow)
        #expect(!service.isConnected)
        #expect(stateChanges.isEmpty)
    }

    @Test("TCP connect rejects a port outside the valid range")
    func tcpInvalidPort() async {
        let service = TcpConnectionService()
        var isPermanent = false
        do {
            try await service.connect(parameters: .tcp(hostname: "127.0.0.1", port: 70_000))
        } catch {
            isPermanent = (error as? ConnectionError)?.isPermanent == true
        }
        #expect(isPermanent)
    }

    @Test("The MQTT proxy schedules a retry and can be stopped")
    func mqttProxyRetries() async throws {
        let service = MqttProxyService()
        let configuration = try MqttProxyService.Configuration(
            host: "127.0.0.1",
            port: 1,
            useTLS: false,
            clientID: "test"
        )
        let (states, continuation) = AsyncStream.makeStream(of: MqttProxyService.State.self)
        await service.setStateHandler { continuation.yield($0) }
        await service.start(configuration: configuration)

        var isWaitingToReconnect = false
        for await state in states {
            if case .waitingToReconnect = state {
                isWaitingToReconnect = true
                break
            }
        }
        #expect(isWaitingToReconnect)

        await service.stop()
        #expect(await service.state == .stopped)
    }
}
