import Darwin
import Foundation
import Network
import RelocDeviceBridge

public enum LoopbackFailureKind: Equatable, Sendable {
    case noVPN
    case loopbackNotConfigured
    case cellularNeedsAirplaneHandshake
    case other(String)
}

public struct LoopbackNetworkConditions: Equatable, Sendable {
    public let hasWifi: Bool
    public let hasCellular: Bool

    public var isPureCellular: Bool {
        hasCellular && !hasWifi
    }

    public var isOfflineAirplane: Bool {
        !hasWifi && !hasCellular
    }
}

/// Fast local network & `utun` loopback diagnostics so connection failures on 10.7.0.1
/// pinpoint missing VPN, missing `10.7.0.1` loopback route, or pure-cellular cold handshake.
public enum LoopbackDiagnostics {
    public static func currentNetworkConditions() -> LoopbackNetworkConditions {
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "dev.reloc.netcheck")
        let sem = DispatchSemaphore(value: 0)
        let box = NSLock()
        var wifi = false
        var cell = false
        monitor.pathUpdateHandler = { path in
            box.lock()
            wifi = path.usesInterfaceType(.wifi)
            cell = path.usesInterfaceType(.cellular)
            box.unlock()
            sem.signal()
        }
        monitor.start(queue: queue)
        _ = sem.wait(timeout: .now() + 0.45)
        monitor.cancel()
        box.lock()
        let res = LoopbackNetworkConditions(hasWifi: wifi, hasCellular: cell)
        box.unlock()
        return res
    }

    /// Checks whether any IPv4 `utun*` VPN virtual interface is currently up.
    public static func hasActiveUtunInterface() -> Bool {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return false }
        defer { freeifaddrs(head) }
        var cur: UnsafeMutablePointer<ifaddrs>? = head
        while let iface = cur {
            defer { cur = iface.pointee.ifa_next }
            let name = String(cString: iface.pointee.ifa_name)
            guard name.hasPrefix("utun"),
                  (iface.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  let addr = iface.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            return true
        }
        return false
    }

    /// Verifies that packets sent to `targetHost` (e.g. `10.7.0.1`) actually reflect back
    /// into this iOS device via the active TUN loopback interface.
    public static func verifyLoopbackReflection(targetHost: String = "10.7.0.1", timeout: TimeInterval = 0.9) -> Bool {
        guard let listener = try? NWListener(using: .tcp) else { return false }
        let queue = DispatchQueue(label: "dev.reloc.loopback-probe")
        let sem = DispatchSemaphore(value: 0)
        let nonce = Data(UUID().uuidString.utf8)
        var outgoing: NWConnection?
        var incoming: NWConnection?
        var verified = false

        listener.newConnectionHandler = { conn in
            guard incoming == nil else {
                conn.cancel()
                return
            }
            incoming = conn
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: nonce.count, maximumLength: nonce.count) { data, _, _, _ in
                if data == nonce {
                    verified = true
                }
                sem.signal()
            }
        }

        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard let port = listener.port else {
                    sem.signal()
                    return
                }
                let conn = NWConnection(host: NWEndpoint.Host(targetHost), port: port, using: .tcp)
                outgoing = conn
                conn.stateUpdateHandler = { cState in
                    switch cState {
                    case .ready:
                        conn.send(content: nonce, completion: .contentProcessed { err in
                            if err != nil { sem.signal() }
                        })
                    case .failed:
                        sem.signal()
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            case .failed:
                sem.signal()
            default:
                break
            }
        }

        listener.start(queue: queue)
        _ = sem.wait(timeout: .now() + timeout)
        return queue.sync {
            outgoing?.stateUpdateHandler = nil
            outgoing?.cancel()
            incoming?.cancel()
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
            return verified
        }
    }

    /// Probes whether `host:port` accepts a TCP handshake within `timeout` seconds.
    public static func probeTCPPort(host: String, port: UInt16, timeout: TimeInterval = 0.45) -> Bool {
        guard port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let queue = DispatchQueue(label: "dev.reloc.tcp-probe")
        let sem = DispatchSemaphore(value: 0)
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        var ok = false
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ok = true
                sem.signal()
            case .failed:
                sem.signal()
            default:
                break
            }
        }
        conn.start(queue: queue)
        _ = sem.wait(timeout: .now() + timeout)
        conn.stateUpdateHandler = nil
        conn.cancel()
        return queue.sync { ok }
    }

    public static func diagnoseConnectionFailure(rawError: String, targetHost: String) -> LoopbackFailureKind {
        let trimmedHost = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedHost == "10.7.0.1" || trimmedHost.hasPrefix("10.7.") else {
            return .other(rawError)
        }
        let lower = rawError.lowercased()
        let isTransportFailure = lower.contains("connection refused")
            || lower.contains("os error 61")
            || lower.contains("无法连接回环地址")
            || lower.contains("超时")
            || lower.contains("timed out")
            || lower.contains("unreachable")
            || lower.contains("reset by peer")
            || lower.contains("os error 54")
        guard isTransportFailure else {
            return .other(rawError)
        }

        if !hasActiveUtunInterface() {
            return .noVPN
        }
        let net = currentNetworkConditions()
        let reflected = verifyLoopbackReflection(targetHost: trimmedHost)
        if !reflected {
            if net.isPureCellular {
                // Some TUN stacks on pure cellular also fail reflection or remotepairingd binding until brief Airplane handshake.
                return .loopbackNotConfigured
            }
            return .loopbackNotConfigured
        }
        if net.isPureCellular {
            return .cellularNeedsAirplaneHandshake
        }
        return .other(rawError)
    }

    public static func localizedMessage(for kind: LoopbackFailureKind) -> String {
        switch kind {
        case .noVPN:
            return L10n.tr("diag.loopback.no_vpn")
        case .loopbackNotConfigured:
            return L10n.tr("diag.loopback.not_configured")
        case .cellularNeedsAirplaneHandshake:
            return L10n.tr("diag.loopback.cellular_airplane")
        case .other(let raw):
            return raw
        }
    }
}

/// Discovers the device's live Remote Pairing TCP port (`_remotepairing._tcp.`)
/// using `Network.framework` (`NWBrowser` with `lo0` local loopback priority + `includePeerToPeer = true`)
/// so resolution succeeds without requiring a Wi-Fi router (including Airplane Mode & peer-to-peer),
/// combined with fast cached-port TCP probing for instant `< 10 ms` reconnects on 5G cellular.
public final class RemotePairingDiscovery {
    public static func matches(record: Data, identifier: String, authTag: String) -> Bool {
        record.withUnsafeBytes { bytes in
            identifier.withCString { id in
                authTag.withCString { tag in
                    rl_device_pairing_matches(
                        bytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        bytes.count,
                        id,
                        tag
                    )
                }
            }
        }
    }

    public static func hasAltIRK(record: Data) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: record, format: nil) as? [String: Any],
              let irk = plist["alt_irk"] as? Data else {
            return false
        }
        return irk.count == 16
    }

    /// Resolves the device's `_remotepairing._tcp` port:
    /// 1) If `cachedPort` is provided and `!forceRefresh`, probes `targetHost:cachedPort` in `< 450 ms`
    ///    so 5G cellular & repeated launches connect instantaneously without waiting on Bonjour.
    /// 2) Runs `NWBrowser` (`includePeerToPeer = true`, `lo0` loopback prioritized) + `NWConnection` endpoint resolution.
    /// 3) Falls back to `cachedPort` if `probeTCPPort` succeeds when mDNS is unavailable on pure 5G.
    public static func discoverPort(
        record: Data,
        targetHost: String = "10.7.0.1",
        cachedPort: UInt16? = nil,
        forceRefresh: Bool = false,
        timeout: TimeInterval = 3.6
    ) async -> UInt16? {
        if !forceRefresh, let cached = cachedPort, cached > 0, cached != 49152 {
            let reachable = await Task.detached(priority: .userInitiated) {
                LoopbackDiagnostics.probeTCPPort(host: targetHost, port: cached, timeout: 0.45)
            }.value
            if reachable {
                return cached
            }
        }

        let isLocalLoopbackTarget = (targetHost == "10.7.0.1" || targetHost.hasPrefix("10.7.") || targetHost == "127.0.0.1")
        let checkIRK = hasAltIRK(record: record)

        let discovered = await Task.detached(priority: .userInitiated) { () -> UInt16? in
            let worker = NWLocalPortResolver(
                record: record,
                requireIRKMatch: checkIRK,
                allowLoopbackFallback: isLocalLoopbackTarget
            )
            return worker.resolve(timeout: timeout)
        }.value

        if let discovered, discovered > 0 {
            return discovered
        }

        // If mDNS was suppressed on pure 5G cellular, verify whether the persisted port is still alive.
        if let cached = cachedPort, cached > 0 {
            let alive = await Task.detached(priority: .userInitiated) {
                LoopbackDiagnostics.probeTCPPort(host: targetHost, port: cached, timeout: 0.5)
            }.value
            if alive {
                return cached
            }
        }
        return nil
    }
}

private final class NWLocalPortResolver: @unchecked Sendable {
    private let record: Data
    private let requireIRKMatch: Bool
    private let allowLoopbackFallback: Bool
    private let queue = DispatchQueue(label: "dev.reloc.nw-port-discovery")
    private let done = DispatchSemaphore(value: 0)

    private var browser: NWBrowser?
    private var probeConnection: NWConnection?
    private var selectedRank: Int = 0
    private var resolvedPort: UInt16?
    private var finished = false

    init(record: Data, requireIRKMatch: Bool, allowLoopbackFallback: Bool) {
        self.record = record
        self.requireIRKMatch = requireIRKMatch
        self.allowLoopbackFallback = allowLoopbackFallback
    }

    func resolve(timeout: TimeInterval) -> UInt16? {
        queue.async {
            self.start()
        }
        _ = done.wait(timeout: .now() + timeout)
        return queue.sync {
            self.cleanup()
            return self.resolvedPort
        }
    }

    private func candidateRank(for result: NWBrowser.Result) -> Int {
        guard case .service(let serviceName, _, _, _) = result.endpoint else { return 0 }
        let isLoopback = result.interfaces.contains { $0.name.hasPrefix("lo") }

        var irkMatched = false
        if requireIRKMatch, case .bonjour(let txt) = result.metadata {
            let id = txt["identifier"] ?? serviceName
            if let authTag = txt["authTag"],
               RemotePairingDiscovery.matches(record: record, identifier: id, authTag: authTag) {
                irkMatched = true
            }
        }

        if isLoopback && irkMatched {
            return 4 // Best: local lo0 + cryptographic alt_irk match
        }
        if irkMatched {
            return 3 // Cryptographic alt_irk match over peer-to-peer / Wi-Fi
        }
        if allowLoopbackFallback && isLoopback {
            return 2 // Local lo0 _remotepairing._tcp service on this iPhone
        }
        if allowLoopbackFallback && !requireIRKMatch {
            return 1
        }
        return 0
    }

    private func start() {
        guard !finished else { return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true

        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: "_remotepairing._tcp", domain: "local."),
            using: params
        )
        self.browser = browser

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, !self.finished else { return }
            var best: (result: NWBrowser.Result, rank: Int)?
            for res in results {
                let rank = self.candidateRank(for: res)
                if rank > (best?.rank ?? 0) {
                    best = (res, rank)
                }
            }
            guard let chosen = best, chosen.rank > self.selectedRank else { return }
            self.selectedRank = chosen.rank
            self.probeConnection?.stateUpdateHandler = nil
            self.probeConnection?.pathUpdateHandler = nil
            self.probeConnection?.cancel()

            let conn = NWConnection(to: chosen.result.endpoint, using: params)
            self.probeConnection = conn

            conn.pathUpdateHandler = { [weak self, weak conn] path in
                guard let self, let conn, self.probeConnection === conn, !self.finished else { return }
                if path.status == .satisfied {
                    self.extractPortIfAvailable(from: conn)
                }
            }
            conn.stateUpdateHandler = { [weak self, weak conn] state in
                guard let self, let conn, self.probeConnection === conn, !self.finished else { return }
                switch state {
                case .ready, .waiting, .preparing:
                    self.extractPortIfAvailable(from: conn)
                case .failed:
                    if chosen.rank >= 3 {
                        self.finish(nil)
                    }
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
        }

        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.finish(nil)
            }
        }

        browser.start(queue: queue)
    }

    private func extractPortIfAvailable(from connection: NWConnection) {
        guard case .hostPort(_, let port) = connection.currentPath?.remoteEndpoint,
              port.rawValue != 0 else {
            return
        }
        finish(port.rawValue)
    }

    private func finish(_ port: UInt16?) {
        guard !finished else { return }
        finished = true
        if let port, port != 0 {
            resolvedPort = port
        }
        cleanup()
        done.signal()
    }

    private func cleanup() {
        probeConnection?.stateUpdateHandler = nil
        probeConnection?.pathUpdateHandler = nil
        probeConnection?.cancel()
        probeConnection = nil
        browser?.browseResultsChangedHandler = nil
        browser?.stateUpdateHandler = nil
        browser?.cancel()
        browser = nil
    }
}
