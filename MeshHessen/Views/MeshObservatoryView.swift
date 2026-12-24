import SwiftUI

/// Mesh Observatory: the observed mesh as a graph, the nodes it depends on, and what would happen
/// if some of them failed. It evaluates recordings and sends nothing by itself.
struct MeshObservatoryView: View {
    private enum Panel: Hashable { case findings, nodes }

    @Environment(\.appState) private var appState
    @Environment(AppCoordinator.self) private var coordinator
    @State private var settings = SettingsService.shared
    @State private var kioskState = KioskState.shared
    @State private var offlineManager = OfflineMapManager()

    @State private var days = 7
    @State private var hopLimit = MeshGraphAnalysis.defaultHopLimit
    @State private var snapshot: MeshObservatorySnapshot?
    @State private var isEvaluating = false
    @State private var refreshToken = 0
    @State private var fitRequest = 0
    @State private var panel: Panel = .findings
    @State private var searchText = ""
    @State private var selection: Set<UInt32> = []
    /// Nodes taken out of service in the simulation, and what that does.
    @State private var failed: Set<UInt32> = []
    @State private var failure: MeshFailureResult?
    @State private var tracerouteTarget: NodeInfo?
    @State private var nodeInfoTarget: NodeInfo?

    private static let refreshInterval: Duration = .seconds(120)

    var body: some View {
        Group {
            if kioskState.isFeatureLocked(.dashboard) {
                ContentUnavailableView(
                    "The observatory is locked",
                    systemImage: "lock.fill",
                    description: Text("Unlock kiosk mode to view the Mesh Observatory.")
                )
            } else {
                content
            }
        }
        .frame(minWidth: 860, minHeight: 540)
        .sheet(item: $tracerouteTarget, onDismiss: { refreshToken += 1 }) { node in
            TracerouteSheet(targetNodeId: node.id, targetName: node.name)
        }
        .sheet(item: $nodeInfoTarget) { NodeInfoSheet(node: $0) }
    }

    private var content: some View {
        VStack(spacing: 0) {
            controlBar
            Divider()
            if let snapshot {
                ObservatoryFigures(snapshot: snapshot)
                Divider()
                HSplitView {
                    map(snapshot)
                        .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                    sidebar(snapshot)
                        .frame(minWidth: 320, idealWidth: 380, maxWidth: 520, maxHeight: .infinity)
                }
            } else {
                ProgressView("Evaluating…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: evaluationKey) {
            while !Task.isCancelled {
                await evaluate()
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
        .task { await offlineManager.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .telemetryDatabaseDidClear)) { _ in
            refreshToken += 1
        }
    }

    // MARK: - Control bar

    private var controlBar: some View {
        HStack(spacing: 12) {
            Picker("Period", selection: $days) {
                Text("Last 24 h").tag(1)
                Text("Last 7 days").tag(7)
                Text("Last 30 days").tag(30)
                Text("Last 90 days").tag(90)
            }
            .fixedSize()
            Picker("Hop limit", selection: $hopLimit) {
                ForEach(MeshGraphAnalysis.hopLimitChoices, id: \.self) { Text($0.formatted()).tag($0) }
            }
            .fixedSize()
            .help("The load of the nodes and the failure simulation are computed with this hop limit. 3 is the default of the firmware. The client does not know the hop limit of the other nodes.")
            Spacer()
            if isEvaluating { ProgressView().controlSize(.small) }
            Button("Show all", systemImage: "arrow.up.left.and.arrow.down.right") { fitRequest += 1 }
            Button("Refresh", systemImage: "arrow.clockwise") { refreshToken += 1 }
        }
        .padding(10)
    }

    // MARK: - Evaluation

    private struct EvaluationKey: Equatable {
        let request: MeshObservatorySnapshot.Request
        let ownNodeId: UInt32
        let refreshToken: Int
    }

    private var evaluationKey: EvaluationKey {
        let configured = Int(coordinator.protocol_.receivedConfigs[.lora]?.lora.hopLimit ?? 0)
        return EvaluationKey(
            request: .init(
                days: days,
                ownHopLimit: configured > 0 ? configured : MeshGraphAnalysis.defaultHopLimit,
                hopLimit: hopLimit
            ),
            ownNodeId: appState.myNodeInfo?.nodeId ?? 0,
            refreshToken: refreshToken
        )
    }

    /// What the app knows about the nodes now. Our own position may be the one set in the client.
    private var knownNodes: [MeshGraphNodeInput] {
        var known: [MeshGraphNodeInput] = []
        if let own = appState.myNodeInfo?.nodeId, let position = appState.effectiveOwnCoordinate() {
            known.append(.init(id: own, latitude: position.latitude, longitude: position.longitude))
        }
        return known + appState.nodes.values.map { node in
            MeshGraphNodeInput(
                id: node.id,
                name: NodeInfo.isPlaceholderName(node.name, for: node.id) ? "" : node.name,
                role: node.role,
                latitude: node.latitude,
                longitude: node.longitude
            )
        }
    }

    private func evaluate() async {
        let key = evaluationKey
        let known = knownNodes
        isEvaluating = true
        let work = Task.detached(priority: .userInitiated) {
            MeshObservatorySnapshot.evaluate(
                key.request, ownNodeId: key.ownNodeId, known: known, database: .shared
            )
        }
        let result = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        // A newer evaluation has taken over and shows its own progress.
        guard !Task.isCancelled else { return }
        isEvaluating = false
        guard let result else { return }
        snapshot = result
        selection.formIntersection(result.graph.nodes.keys)
        failed.formIntersection(result.graph.nodes.keys)
        updateFailure()
    }

    private func updateFailure() {
        guard let snapshot, !failed.isEmpty else {
            failure = nil
            return
        }
        failure = MeshGraphAnalysis.simulateFailure(
            of: failed, in: snapshot.graph, hopLimit: snapshot.request.hopLimit
        )
    }

    // MARK: - Map

    private func map(_ snapshot: MeshObservatorySnapshot) -> some View {
        let configuration = MapRuntimeConfiguration(settings: settings)
        return ObservatoryMapView(
            nodes: mapNodes(snapshot),
            lines: mapLines(snapshot),
            configuration: configuration,
            packageDirectories: offlineManager.packageDirectories,
            liveCacheDirectory: offlineManager.liveCacheDirectory,
            fitRequest: fitRequest,
            onSelect: select
        )
        .overlay(alignment: .bottomLeading) {
            ObservatoryLegend(marks: failure == nil ? ObservatoryNodeMark.topology : ObservatoryNodeMark.failure)
                .padding(10)
        }
        .overlay(alignment: .bottomTrailing) {
            Text(verbatim: configuration.descriptor.attribution)
                .font(.caption2)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                .padding(10)
        }
    }

    private func mapNodes(_ snapshot: MeshObservatorySnapshot) -> [ObservatoryMapNode] {
        let lost = Set(failure?.lost ?? [])
        let outOfReach = Set(failure?.outOfReach ?? [])
        return snapshot.graph.ids.compactMap { id in
            guard let node = snapshot.graph.nodes[id],
                  let latitude = node.latitude, let longitude = node.longitude else { return nil }
            let mark: ObservatoryNodeMark
            if failed.contains(id) {
                mark = .failed
            } else if lost.contains(id) {
                mark = .cutOff
            } else if outOfReach.contains(id) {
                mark = .outOfReach
            } else {
                mark = Self.mark(of: node, in: snapshot, isSimulating: failure != nil)
            }
            return ObservatoryMapNode(
                id: id, name: node.displayName, latitude: latitude, longitude: longitude,
                mark: mark, linkCount: snapshot.graph.partnerCount(of: id), isSelected: selection.contains(id)
            )
        }
    }

    /// During a simulation the colours of the structure step back, so that only its result stands out.
    private static func mark(
        of node: MeshGraphNode, in snapshot: MeshObservatorySnapshot, isSimulating: Bool
    ) -> ObservatoryNodeMark {
        if node.isOwn { return .own }
        if !isSimulating {
            if let critical = snapshot.critical[node.id] { return critical.isConfirmed ? .critical : .openCritical }
            if snapshot.loads[node.id]?.isLoadBearing == true { return .loadBearing }
        }
        if node.heardOverRf { return .radio }
        return node.heardViaMqtt ? .mqtt : .notHeard
    }

    private func mapLines(_ snapshot: MeshObservatorySnapshot) -> [ObservatoryMapLine] {
        let limit = snapshot.health.snrLimitDb
        return snapshot.graph.edges.compactMap { edge in
            guard let first = snapshot.graph.nodes[edge.a], let second = snapshot.graph.nodes[edge.b],
                  let fromLatitude = first.latitude, let fromLongitude = first.longitude,
                  let toLatitude = second.latitude, let toLongitude = second.longitude else { return nil }
            let reserve = edge.weakestSnr.map {
                MeshNodeReserve(medianSnr: $0, reserveDb: $0 - limit, samples: 1).state
            }
            let isFocused = selection.isEmpty || selection.contains(edge.a) || selection.contains(edge.b)
            let isDown = failed.contains(edge.a) || failed.contains(edge.b)
            return ObservatoryMapLine(
                fromLatitude: fromLatitude, fromLongitude: fromLongitude,
                toLatitude: toLatitude, toLongitude: toLongitude,
                style: .init(reserve: reserve ?? .noData, isDimmed: !isFocused || isDown)
            )
        }
    }

    private func select(_ id: UInt32, extending: Bool) {
        if !extending {
            selection = selection == [id] ? [] : [id]
        } else if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    // MARK: - Sidebar

    private func sidebar(_ snapshot: MeshObservatorySnapshot) -> some View {
        VSplitView {
            VStack(spacing: 0) {
                Picker("View", selection: $panel) {
                    Text("Needs attention").tag(Panel.findings)
                    Text("Nodes").tag(Panel.nodes)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(10)
                switch panel {
                case .findings: findingsList(snapshot)
                case .nodes: nodeList(snapshot)
                }
            }
            .frame(minHeight: 200, maxHeight: .infinity)
            selectionPanel(snapshot)
                .frame(minHeight: 160, idealHeight: 260, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func findingsList(_ snapshot: MeshObservatorySnapshot) -> some View {
        if snapshot.graph.edges.isEmpty, snapshot.findings.isEmpty {
            ContentUnavailableView(
                "No radio links in the period yet",
                systemImage: "point.3.connected.trianglepath.dotted",
                description: Text("They come from your own direct reception, traceroutes and NeighborInfo.")
            )
        } else if snapshot.findings.isEmpty {
            ContentUnavailableView("Nothing conspicuous in the observed data", systemImage: "checkmark.circle")
        } else {
            let nameOf = nameLookup(snapshot)
            List(Array(snapshot.findings.enumerated()), id: \.offset) { entry in
                ObservatoryFindingRow(
                    finding: entry.element,
                    nameOf: nameOf,
                    onShow: { selection = Set(entry.element.nodes) },
                    onTraceroute: openTraceroute
                )
            }
        }
    }

    private func nodeList(_ snapshot: MeshObservatorySnapshot) -> some View {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let nodes = snapshot.rankedNodes.filter {
            query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query)
        }
        return VStack(spacing: 0) {
            TextField("Search nodes", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .padding([.horizontal, .bottom], 10)
            List(nodes, selection: $selection) { node in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: node.displayName)
                    Text(verbatim: ObservatoryText.rank(of: node, in: snapshot))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Selection

    private func selectionPanel(_ snapshot: MeshObservatorySnapshot) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let failure {
                    failureResult(failure, snapshot: snapshot)
                    Divider()
                }
                if selection.isEmpty {
                    Text("Click a node on the map or in the list. You then see its known links and can play through its failure. ⌘-click selects several nodes.")
                        .foregroundStyle(.secondary)
                } else if selection.count == 1, let id = selection.first, let node = snapshot.graph.nodes[id] {
                    nodeDetails(node, snapshot: snapshot)
                } else {
                    Text("Selected nodes: \(ObservatoryText.whole(selection.count))").font(.headline)
                }
                if !selection.isEmpty {
                    HStack {
                        Button("Simulate failure", systemImage: "bolt.slash") {
                            failed = selection
                            updateFailure()
                        }
                        Button("Clear selection") { selection = [] }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    private func failureResult(_ result: MeshFailureResult, snapshot: MeshObservatorySnapshot) -> some View {
        let nameOf = nameLookup(snapshot)
        var names = failed.map(nameOf).sorted().prefix(4).joined(separator: ", ")
        if failed.count > 4 { names += ", …" }
        let lines = ObservatoryText.failureLines(result, failed: failed, snapshot: snapshot, nameOf: nameOf)
        return VStack(alignment: .leading, spacing: 6) {
            Text("Simulated failure: \(names)").font(.headline)
            ForEach(Array(lines.enumerated()), id: \.offset) { Text(verbatim: $0.element) }
            Text("Computed with the observed links, with relaying by every node except Client Mute.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("End simulation") {
                failed = []
                updateFailure()
            }
        }
    }

    private func nodeDetails(_ node: MeshGraphNode, snapshot: MeshObservatorySnapshot) -> some View {
        let nameOf = nameLookup(snapshot)
        let edges = snapshot.graph.edges(of: node.id).sorted {
            ($0.weakestSnr ?? -.infinity) > ($1.weakestSnr ?? -.infinity)
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: node.displayName).font(.headline)
            Text(verbatim: ObservatoryText.rank(of: node, in: snapshot)).foregroundStyle(.secondary)
            ForEach(ObservatoryText.facts(about: node, in: snapshot), id: \.self) { Text(verbatim: $0) }
            if let info = appState.node(forId: node.id) {
                HStack {
                    Button("Node Info") { nodeInfoTarget = info }
                    if !node.isOwn { Button("Traceroute…") { tracerouteTarget = info } }
                }
            }
            if !edges.isEmpty { Text("Known links").font(.subheadline.bold()) }
            ForEach(edges, id: \.lineId) { edge in
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: nameOf(edge.other(than: node.id)))
                    Text(verbatim: ObservatoryText.link(
                        edge, seenFrom: node.id, snrLimitDb: snapshot.health.snrLimitDb, now: snapshot.evaluatedAt
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Helpers

    private func nameLookup(_ snapshot: MeshObservatorySnapshot) -> ObservatoryText.NodeName {
        { snapshot.graph.nodes[$0]?.displayName ?? String(format: "!%08x", $0) }
    }

    /// Only a node the app lists can be asked; others were merely seen in a path.
    private func openTraceroute(_ id: UInt32) {
        tracerouteTarget = appState.node(forId: id)
            ?? NodeInfo(id: id, nodeId: String(format: "!%08x", id), shortName: "", longName: "")
    }
}

private extension MeshGraphEdge {
    var lineId: UInt64 { UInt64(a) << 32 | UInt64(b) }
}

// MARK: - Figures

/// The figures above the map.
private struct ObservatoryFigures: View {
    let snapshot: MeshObservatorySnapshot

    var body: some View {
        let summary = snapshot.summary
        HStack(alignment: .top, spacing: 24) {
            figure(
                "Mesh Health",
                snapshot.health.scoreState == .noData ? "–" : ObservatoryText.percent(snapshot.health.score / 100),
                Text("data coverage \(ObservatoryText.percent(snapshot.health.coverage))")
            )
            figure(
                "Nodes heard",
                ObservatoryText.whole(summary.nodesHeard),
                Text("over the radio: \(ObservatoryText.whole(summary.nodesHeardOverRf)), only over MQTT: \(ObservatoryText.whole(summary.nodesOnlyViaMqtt))")
            )
            figure(
                "Topology coverage",
                summary.nodesHeard == 0 ? "–" : ObservatoryText.percent(summary.topologyCoverage),
                Text("nodes heard with a known link: \(ObservatoryText.whole(summary.heardNodesWithLink))")
            )
            figure(
                "Radio links",
                ObservatoryText.whole(summary.edges),
                Text("confirmed in both directions: \(ObservatoryText.whole(summary.bidirectionalEdges))")
            )
            let confirmed = summary.critical.filter(\.isConfirmed).count
            figure(
                "Critical nodes",
                ObservatoryText.whole(confirmed),
                Text("confirmed, open: \(ObservatoryText.whole(summary.critical.count - confirmed))")
            )
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .help("The mesh as it was observed. What is missing here was not seen. That does not mean it is not there.")
    }

    private func figure(_ title: LocalizedStringKey, _ value: String, _ detail: Text) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(.title3.bold().monospacedDigit())
            detail.font(.caption2).foregroundStyle(.secondary).lineLimit(2)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ObservatoryLegend: View {
    let marks: [ObservatoryNodeMark]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(marks, id: \.self) { mark in
                HStack(spacing: 6) {
                    Circle().fill(Color(nsColor: mark.color)).frame(width: 9, height: 9)
                    Text(verbatim: mark.title)
                }
            }
            Text("Lines: color by SNR reserve")
        }
        .font(.caption)
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct ObservatoryFindingRow: View {
    let finding: ObservatoryFinding
    let nameOf: ObservatoryText.NodeName
    let onShow: () -> Void
    let onTraceroute: (UInt32) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: ObservatoryText.title(of: finding, nameOf: nameOf)).font(.body.weight(.medium))
                Text(verbatim: ObservatoryText.detail(of: finding, nameOf: nameOf))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let attempt = finding.attempt {
                    Text(verbatim: ObservatoryText.text(for: attempt)).font(.callout).foregroundStyle(.secondary)
                }
                if !finding.nodes.isEmpty {
                    HStack {
                        Button("Show", action: onShow)
                        if case .openCritical(_, let target) = finding.kind, finding.attempt == nil {
                            Button("Traceroute…") { onTraceroute(target) }
                        }
                    }
                    .controlSize(.small)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }

    private var symbol: String {
        switch finding.severity {
        case .alert: return "exclamationmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle"
        }
    }

    private var color: Color {
        switch finding.severity {
        case .alert: return .red
        case .warning: return .orange
        case .info: return .secondary
        }
    }
}
