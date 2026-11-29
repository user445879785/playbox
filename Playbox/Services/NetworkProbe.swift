import Foundation
import Network

/// Outcome of one network measurement.
enum ProbeResult: Equatable, Sendable {
    case success(milliseconds: Double)
    case failure(String)

    var milliseconds: Double? {
        if case .success(let value) = self { return value }
        return nil
    }

    var label: String {
        switch self {
        case .success(let value): String(format: "%.0f ms", value)
        case .failure(let message): message
        }
    }
}

/// Latency and reachability tests for Settings → Network and diagnostics.
enum NetworkProbe {
    // MARK: DNS

    /// Median of warm DNS-over-HTTPS lookups. The first query also opens the
    /// TLS connection, so it is not counted.
    static func dohLatency(_ resolver: DNSResolver) async -> ProbeResult {
        guard let endpoint = resolver.dohURL else { return await systemDNSLatency() }
        let session = PlayboxNetwork.measurementSession(timeout: 6)
        defer { session.invalidateAndCancel() }
        let names = ["github.com", "raw.githubusercontent.com", "torrentio.strem.fun", "v3-cinemeta.strem.io"]
        var samples: [Double] = []
        for (index, name) in names.enumerated() {
            guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
                return .failure("Bad URL")
            }
            components.queryItems = [URLQueryItem(name: "dns", value: dnsQuery(name: name))]
            guard let url = components.url else { return .failure("Bad URL") }
            var request = URLRequest(url: url)
            request.setValue("application/dns-message", forHTTPHeaderField: "Accept")
            let started = DispatchTime.now()
            do {
                let (data, response) = try await session.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200, data.count >= 12 else {
                    return .failure("Bad reply")
                }
            } catch {
                return .failure(shortError(error))
            }
            if index > 0 { samples.append(elapsedMilliseconds(since: started)) }
        }
        return .success(milliseconds: median(samples))
    }

    /// Time for an uncached lookup through the system resolver (the router or
    /// carrier DNS, unless encrypted DNS is on). A random name guarantees no
    /// cache can answer it.
    static func systemDNSLatency() async -> ProbeResult {
        let name = "pbx-\(UInt32.random(in: 0...UInt32.max)).github.com"
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let started = DispatchTime.now()
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_STREAM
                var result: UnsafeMutablePointer<addrinfo>?
                let status = getaddrinfo(name, "443", &hints, &result)
                let elapsed = elapsedMilliseconds(since: started)
                if let result { freeaddrinfo(result) }
                // NXDOMAIN is the expected answer for a random name; it still
                // measures a full round trip to the resolver.
                if status == 0 || status == EAI_NONAME {
                    continuation.resume(returning: .success(milliseconds: elapsed))
                } else {
                    let message = String(cString: gai_strerror(status))
                    continuation.resume(returning: .failure(message))
                }
            }
        }
    }

    /// RFC 8484 wire-format query for an A record, base64url without padding.
    private static func dnsQuery(name: String) -> String {
        var bytes: [UInt8] = [0, 0, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
        for label in name.split(separator: ".") {
            let utf8 = Array(label.utf8.prefix(63))
            bytes.append(UInt8(utf8.count))
            bytes.append(contentsOf: utf8)
        }
        bytes.append(contentsOf: [0, 0, 1, 0, 1])
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: Connections

    enum IPVersion: Sendable { case any, v4, v6 }

    /// Time to an established TCP (and optionally TLS) connection.
    ///
    /// Comparing IPv4 with IPv6 exposes routers with broken IPv6. A TCP
    /// connection that works while TLS times out points at an MTU problem:
    /// the large certificate packets get dropped.
    static func connectLatency(
        host: String,
        port: UInt16,
        tls: Bool,
        version: IPVersion = .any,
        timeout: TimeInterval = 8
    ) async -> ProbeResult {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return .failure("Bad port") }
        let parameters = tls ? NWParameters(tls: NWProtocolTLS.Options()) : NWParameters.tcp
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            switch version {
            case .any: break
            case .v4: ip.version = .v4
            case .v6: ip.version = .v6
            }
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        return await run(connection, timeout: timeout) { connection, finish in
            let started = DispatchTime.now()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(milliseconds: elapsedMilliseconds(since: started)))
                case .failed(let error):
                    finish(.failure(shortError(error)))
                case .waiting(let error):
                    finish(.failure(shortError(error)))
                default:
                    break
                }
            }
        }
    }

    /// BEP 15 UDP tracker "connect" round trip.
    static func udpTrackerLatency(host: String, port: UInt16, timeout: TimeInterval = 5) async -> ProbeResult {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return .failure("Bad port") }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        let transaction = UInt32.random(in: 0...UInt32.max)
        var packet = Data()
        packet.append(contentsOf: bigEndianBytes(UInt64(0x41727101980)))
        packet.append(contentsOf: bigEndianBytes(UInt32(0)))
        packet.append(contentsOf: bigEndianBytes(transaction))
        let request = packet

        return await run(connection, timeout: timeout) { connection, finish in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let started = DispatchTime.now()
                    connection.send(content: request, completion: .contentProcessed { error in
                        if let error { finish(.failure(shortError(error))) }
                    })
                    connection.receiveMessage { data, _, _, error in
                        if let error { finish(.failure(shortError(error))); return }
                        guard let data, data.count >= 16 else { finish(.failure("Bad reply")); return }
                        let bytes = [UInt8](data)
                        let action = bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                        let echoed = bytes[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                        if action == 0, echoed == transaction {
                            finish(.success(milliseconds: elapsedMilliseconds(since: started)))
                        } else {
                            finish(.failure("Bad reply"))
                        }
                    }
                case .failed(let error):
                    finish(.failure(shortError(error)))
                default:
                    break
                }
            }
        }
    }

    /// Reachability of a tracker announce URL. HTTP(S) trackers are tested with
    /// a TCP/TLS connect rather than a request, since App Transport Security
    /// blocks cleartext HTTP from URLSession (libtorrent is not affected).
    static func trackerLatency(_ tracker: String) async -> ProbeResult {
        guard let url = URL(string: tracker), let host = url.host, let scheme = url.scheme?.lowercased() else {
            return .failure("Bad URL")
        }
        switch scheme {
        case "udp":
            return await udpTrackerLatency(host: host, port: UInt16(url.port ?? 80))
        case "https":
            return await connectLatency(host: host, port: UInt16(url.port ?? 443), tls: true, timeout: 6)
        case "http":
            return await connectLatency(host: host, port: UInt16(url.port ?? 80), tls: false, timeout: 6)
        default:
            return .failure("Unsupported")
        }
    }

    // MARK: HTTP

    /// Time for a fresh HTTPS request, for example an add-on manifest.
    static func httpLatency(_ url: URL, timeout: TimeInterval = 10) async -> ProbeResult {
        let session = PlayboxNetwork.measurementSession(timeout: timeout)
        defer { session.invalidateAndCancel() }
        let started = DispatchTime.now()
        do {
            let (_, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else { return .failure("Bad reply") }
            guard 200..<400 ~= http.statusCode else { return .failure("HTTP \(http.statusCode)") }
            return .success(milliseconds: elapsedMilliseconds(since: started))
        } catch {
            return .failure(shortError(error))
        }
    }

    /// Download throughput in megabits per second.
    static func downloadMbps(bytes: Int = 10_000_000) async -> Result<Double, Error> {
        guard let url = URL(string: "https://speed.cloudflare.com/__down?bytes=\(bytes)") else {
            return .failure(URLError(.badURL))
        }
        let session = PlayboxNetwork.measurementSession(timeout: 15)
        defer { session.invalidateAndCancel() }
        let started = DispatchTime.now()
        do {
            let (data, _) = try await session.data(from: url)
            let seconds = max(elapsedMilliseconds(since: started) / 1000, 0.001)
            return .success(Double(data.count) * 8 / seconds / 1_000_000)
        } catch {
            return .failure(error)
        }
    }

    // MARK: Helpers

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
    }

    private static func run(
        _ connection: NWConnection,
        timeout: TimeInterval,
        configure: (NWConnection, @escaping @Sendable (ProbeResult) -> Void) -> Void
    ) async -> ProbeResult {
        let queue = DispatchQueue(label: "playbox.network-probe")
        return await withCheckedContinuation { continuation in
            let once = Once()
            let finish: @Sendable (ProbeResult) -> Void = { result in
                guard once.claim() else { return }
                connection.stateUpdateHandler = nil
                connection.cancel()
                continuation.resume(returning: result)
            }
            configure(connection, finish)
            queue.asyncAfter(deadline: .now() + timeout) { finish(.failure("Timed out")) }
            connection.start(queue: queue)
        }
    }

    static func shortError(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "Timed out"
            case .cannotFindHost, .dnsLookupFailed: return "DNS failed"
            case .notConnectedToInternet: return "Offline"
            case .cannotConnectToHost: return "Refused"
            case .secureConnectionFailed, .serverCertificateUntrusted: return "TLS failed"
            default: return "Error \(urlError.code.rawValue)"
            }
        }
        if let nwError = error as? NWError {
            switch nwError {
            case .posix(let code):
                switch code {
                case .ETIMEDOUT: return "Timed out"
                case .ECONNREFUSED: return "Refused"
                case .ENETUNREACH, .EHOSTUNREACH: return "Unreachable"
                default: return "\(code)"
                }
            case .dns: return "DNS failed"
            case .tls: return "TLS failed"
            default: return "Failed"
            }
        }
        return "Failed"
    }

    static func elapsedMilliseconds(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    private static func bigEndianBytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian, Array.init)
    }
}
