import Foundation
import Testing

@testable import MeshHessen

/// Serial devices print debug text on the same port as the framed Stream API.
/// The decoder drops that text before the 0x94 0xC3 header; afterwards the
/// buffer's indices no longer start at 0, which used to crash the length read.
@Suite("Serial framing")
@MainActor
struct SerialFramingTests {
    private func queueStatusFrame() throws -> Data {
        var fromRadio = Meshtastic_FromRadio()
        fromRadio.queueStatus = Meshtastic_QueueStatus()
        let payload = try fromRadio.serializedData()
        var frame = Data([0x94, 0xC3, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        frame.append(payload)
        return frame
    }

    @Test("A frame preceded by device log text in the same chunk is decoded")
    func frameAfterLogText() throws {
        let harness = IdentityTestHarness(myNodeNum: nil)
        defer { try? FileManager.default.removeItem(at: harness.directory) }

        var chunk = Data("DEBUG | 12:29:53 30 [NodeInfo] Send our nodeinfo to mesh (wantReplies=1)\n".utf8)
        chunk.append(try queueStatusFrame())
        harness.service.onDataReceived(chunk)

        #expect(harness.service.linkWatchdogState.lastFrameAt != nil)
    }

    @Test("A frame split across chunks after log text is decoded once complete")
    func splitFrameAfterLogText() throws {
        let harness = IdentityTestHarness(myNodeNum: nil)
        defer { try? FileManager.default.removeItem(at: harness.directory) }

        let frame = try queueStatusFrame()
        var first = Data("INFO  | 12:29:52 30 [Renderer] Updating display\n".utf8)
        first.append(frame.prefix(3))
        harness.service.onDataReceived(first)
        #expect(harness.service.linkWatchdogState.lastFrameAt == nil)

        harness.service.onDataReceived(Data(frame.dropFirst(3)))
        #expect(harness.service.linkWatchdogState.lastFrameAt != nil)
    }
}
