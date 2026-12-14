import Foundation
import Network

/// One-shot search for Meshtastic nodes on the local network (DNS-SD `_meshtastic._tcp`, as the
/// phone apps do). The firmware announces its API port with the TXT entries `shortname`, `id` and
/// `pio_env`. Host and port are resolved through DNS-SD only — the API port is never opened, since
/// a connection would start an API session on every node found and could displace a client that is
/// already connected there.
@MainActor
@Observable
final class MeshtasticServiceBrowser {
    static let serviceType = "_meshtastic._tcp"

    private(set) var isSearching = false
    /// Nodes found by the last search, sorted by name.
    private(set) var discovered: [TcpEndpoint] = []

    /// "SHORT (!id)" from what a node announces about itself; either part may be missing
    /// (Windows `MdnsService.DisplayName`).
    nonisolated static func displayName(txt: [String: String]) -> String {
        let shortName = txt["shortname"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let id = txt["id"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !shortName.isEmpty && !id.isEmpty { return "\(shortName) (\(id))" }
        if !shortName.isEmpty { return shortName }
        return id
    }

    /// Browses for `duration`, then resolves every service found. Returns the nodes found.
    @discardableResult
    func search(duration: Duration = .seconds(3)) async -> [TcpEndpoint] {
        guard !isSearching else { return discovered }
        isSearching = true
        defer { isSearching = false }

        let services = await browse(for: duration)
        let resolved = await withTaskGroup(of: TcpEndpoint?.self) { group -> [TcpEndpoint] in
            for service in services {
                group.addTask { @MainActor in
                    let resolver = BonjourResolver(name: service.name, type: service.type, domain: service.domain)
                    guard let target = await resolver.resolve(timeout: 3) else {
                        AppLogger.shared.log("[mDNS] Could not resolve \(service.name)", debug: true)
                        return nil
                    }
                    let name = Self.displayName(txt: service.txt)
                    return TcpEndpoint(host: target.host, port: target.port, name: name.isEmpty ? service.name : name)
                }
            }
            var endpoints: [TcpEndpoint] = []
            for await endpoint in group {
                if let endpoint { endpoints.append(endpoint) }
            }
            return endpoints
        }
        var found: [TcpEndpoint] = []
        for endpoint in resolved where !found.contains(where: { $0.sameAddress(endpoint) }) {
            found.append(endpoint)
        }
        found.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        discovered = found
        AppLogger.shared.log("[mDNS] Search finished: \(found.count) Meshtastic node(s)")
        return found
    }

    // MARK: - Private

    private struct BrowsedService: Sendable {
        var name: String
        var type: String
        var domain: String
        var txt: [String: String]
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var results: Set<NWBrowser.Result> = []

        func set(_ value: Set<NWBrowser.Result>) { lock.withLock { results = value } }
        func get() -> Set<NWBrowser.Result> { lock.withLock { results } }
    }

    private func browse(for duration: Duration) async -> [BrowsedService] {
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil),
            using: .tcp
        )
        let box = ResultBox()
        browser.browseResultsChangedHandler = { results, _ in
            box.set(results)
        }
        browser.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                AppLogger.shared.log("[mDNS] Browser failed: \(error)")
            }
        }
        browser.start(queue: .main)
        try? await Task.sleep(for: duration)
        browser.cancel()

        return box.get().compactMap { result in
            guard case .service(let name, let type, let domain, _) = result.endpoint else { return nil }
            var txt: [String: String] = [:]
            if case .bonjour(let record) = result.metadata {
                txt = record.dictionary
            }
            return BrowsedService(name: name, type: type, domain: domain, txt: txt)
        }
    }
}

/// Resolves one DNS-SD service to the node's `.local` host name (stable across DHCP leases) and
/// port, falling back to its first IPv4 address. Runs on the main run loop.
@MainActor
private final class BonjourResolver: NSObject, NetServiceDelegate {
    struct Target {
        var host: String
        var port: Int
    }

    private let service: NetService
    private var continuation: CheckedContinuation<Target?, Never>?

    init(name: String, type: String, domain: String) {
        service = NetService(domain: domain, type: type, name: name)
        super.init()
    }

    func resolve(timeout: TimeInterval) async -> Target? {
        // Our own deadline: a resolve that reports no usable host or port must not hang the search.
        let deadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout + 1))
            self?.finish(nil)
        }
        defer { deadline.cancel() }
        return await withCheckedContinuation { cont in
            continuation = cont
            service.delegate = self
            service.resolve(withTimeout: timeout)
        }
    }

    private func finish(_ target: Target?) {
        guard let cont = continuation else { return }
        continuation = nil
        service.stop()
        service.delegate = nil
        cont.resume(returning: target)
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated {
            let port = sender.port
            guard port > 0 else { return }
            let hostName = sender.hostName.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 } ?? ""
            let host = hostName.isEmpty ? (sender.addresses ?? []).lazy.compactMap(Self.ipv4String).first : hostName
            guard let host, !host.isEmpty else { return }
            finish(Target(host: host, port: port))
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated {
            AppLogger.shared.log("[mDNS] Resolve failed for \(sender.name): \(errorDict)", debug: true)
            finish(nil)
        }
    }

    nonisolated func netServiceDidStop(_ sender: NetService) {
        MainActor.assumeIsolated {
            finish(nil)
        }
    }

    private nonisolated static func ipv4String(_ data: Data) -> String? {
        data.withUnsafeBytes { raw -> String? in
            guard raw.count >= MemoryLayout<sockaddr_in>.size else { return nil }
            var address = raw.loadUnaligned(as: sockaddr_in.self)
            guard address.sin_family == sa_family_t(AF_INET) else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &address.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: buffer)
        }
    }
}
