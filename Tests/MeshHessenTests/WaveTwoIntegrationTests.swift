import Foundation
import Testing

@testable import MeshHessen

/// Seams between plans 037, 038 and 040 that only exist once all three are merged.
@Suite("Wave 2 integration")
@MainActor
struct WaveTwoIntegrationTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func node(_ id: UInt32, _ name: String) -> NodeInfo {
        NodeInfo(id: id, nodeId: String(format: "!%08x", id), shortName: "", longName: name)
    }

    @Test("Ignored nodes (038) are hidden by the shared list filter (040) unless shown; the own node never is")
    func ignoredFilterInListModel() {
        let ignored = node(1, "Ignored")
        ignored.isIgnored = true
        let ownIgnored = node(2, "Mine")
        ownIgnored.isIgnored = true
        ownIgnored.isOwnNode = true
        let plain = node(3, "Plain")
        let nodes = [ignored, ownIgnored, plain]

        var filter = NodeListFilter()
        #expect(!filter.isActive)
        let hidden = NodeListModel.apply(nodes, filter: filter, defaultOrder: .name, now: Self.now)
        #expect(Set(hidden.map(\.id)) == [2, 3])

        filter.showIgnored = true
        #expect(filter.isActive)
        let shown = NodeListModel.apply(nodes, filter: filter, defaultOrder: .name, now: Self.now)
        #expect(Set(shown.map(\.id)) == [1, 2, 3])
    }

    @Test("A renumbered node (037) keeps the link memory (040) but not the device's ignore/verify flags (038)")
    func renumberCarriesLinkMemory() {
        let state = AppState()
        let old: UInt32 = 0x1000_0001, new: UInt32 = 0x2000_0002
        let rf = Self.now.addingTimeInterval(-600)
        let heardUs = Self.now.addingTimeInterval(-300)
        let alice = node(old, "Alice")
        alice.lastRfAt = rf
        alice.lastRfHops = 0
        alice.lastMqttAt = Self.now.addingTimeInterval(-60)
        alice.heardUsDirectAt = heardUs
        alice.heardUsSnr = 6.25
        alice.isIgnored = true
        alice.isKeyManuallyVerified = true
        state.upsertNode(alice)

        state.remapNode(from: old, to: new, name: "Alice", isOwn: false)

        let moved = state.nodes[new]
        #expect(moved?.lastRfAt == rf)
        #expect(moved?.lastRfHops == 0)
        #expect(moved?.heardUsDirectAt == heardUs)
        #expect(moved?.heardUsSnr == 6.25)
        #expect(moved?.lastMqttAt != nil)
        #expect(moved?.isIgnored == false)
        #expect(moved?.isKeyManuallyVerified == false)
    }

    @Test("Merging into an existing row keeps the more recent link memory of either number")
    func renumberMergeKeepsNewestLinkMemory() {
        let state = AppState()
        let old: UInt32 = 0x1000_0003, new: UInt32 = 0x2000_0004
        let older = Self.now.addingTimeInterval(-3_600), newer = Self.now.addingTimeInterval(-60)
        let oldRow = node(old, "Bob")
        oldRow.lastRfAt = newer
        oldRow.lastRfHops = 1
        oldRow.heardUsDirectAt = older
        let newRow = node(new, "Bob")
        newRow.lastRfAt = older
        newRow.lastRfHops = 3
        newRow.heardUsDirectAt = newer
        newRow.heardUsSnr = 2
        state.upsertNode(oldRow)
        state.upsertNode(newRow)

        state.remapNode(from: old, to: new, name: "Bob", isOwn: false)

        let merged = state.nodes[new]
        #expect(merged?.lastRfAt == newer)
        #expect(merged?.lastRfHops == 1)
        #expect(merged?.heardUsDirectAt == newer)
        #expect(merged?.heardUsSnr == 2)
    }

    @Test("Deleting a node identity (038 remove) forgets its stored names (037)")
    func deleteNodeIdentity() {
        let harness = IdentityTestHarness()
        defer { harness.cleanup() }
        harness.database.upsertNodeIdentities([
            .init(nodeId: 0x42, shortName: "ABC", longName: "ABC Node", hwModel: "", role: ""),
            .init(nodeId: 0x43, shortName: "DEF", longName: "DEF Node", hwModel: "", role: ""),
        ])
        harness.database.deleteNodeIdentity(nodeId: 0x42)
        let stored = harness.database.nodeIdentities()
        #expect(stored[0x42] == nil)
        #expect(stored[0x43]?.longName == "DEF Node")
    }
}
