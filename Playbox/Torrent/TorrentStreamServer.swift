import Foundation
import Network

/// Serves one torrent file over HTTP on 127.0.0.1 with byte-range support.
///
/// Handing VLC the growing file directly lets it read unwritten (zero-filled)
/// regions past the download frontier, which corrupts container parsing and
/// stalls startup. Over HTTP, every read waits until libtorrent has verified
/// the requested pieces, and each read position moves the piece priorities.
final class TorrentStreamServer: @unchecked Sendable {
    struct Source: Sendable {
        let fileURL: URL
        let fileSize: Int64
        /// Verified contiguous bytes from an offset, or nil if unknown.
        let available: @Sendable (Int64) -> Int64?
        /// Moves torrent piece priorities to a byte offset.
        let focus: @Sendable (Int64) -> Void
    }

    private let source: Source
    private let queue = DispatchQueue(label: "playbox.torrent-stream-server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var stopped = false
    /// The one connection allowed to move torrent priorities.
    ///
    /// VLC opens several connections while it probes a file: one reads the
    /// header, another jumps to the end for the MP4 `moov` / MKV `Cues` index,
    /// and later ones follow seeks. Every waiting connection used to re-assert
    /// its own offset about once a second. libtorrent has a single playback
    /// position, so the reads kept clearing each other's piece deadlines and
    /// neither region finished. VLC then sat on "Opening video…".
    /// Now only the most recent non-edge read steers.
    private var primaryConnection: ObjectIdentifier?

    private static let chunkBytes: Int64 = 256 * 1024
    private static let refocusBytes: Int64 = 2 * 1024 * 1024
    /// The native bridge always keeps the first and last MiB of the file at top
    /// priority, so reads there never need to move the playback window.
    private static let edgeBytes: Int64 = 1024 * 1024

    init(source: Source) {
        self.source = source
    }

    deinit {
        stop()
    }

    /// Starts listening and returns the URL the player should open.
    func start() async throws -> URL {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        lock.withLock { self.listener = listener }

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = ClosedFlag()
            listener.stateUpdateHandler = { state in
                guard !resumed.isSet else { return }
                switch state {
                case .ready:
                    resumed.set()
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    resumed.set()
                    continuation.resume(throwing: error)
                case .cancelled:
                    resumed.set()
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        let ext = source.fileURL.pathExtension.isEmpty ? "mp4" : source.fileURL.pathExtension.lowercased()
        guard port != 0, let url = URL(string: "http://127.0.0.1:\(port)/stream.\(ext)") else {
            stop()
            throw URLError(.cannotConnectToHost)
        }
        return url
    }

    func stop() {
        let (listener, connections) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            stopped = true
            let current = (self.listener, Array(self.connections.values))
            self.listener = nil
            self.connections.removeAll()
            return current
        }
        listener?.cancel()
        connections.forEach { $0.cancel() }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let accepted = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            connections[id] = connection
            return true
        }
        guard accepted else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.serve(connection)
            connection.cancel()
            self?.removeConnection(id)
        }
    }

    private func removeConnection(_ id: ObjectIdentifier) {
        lock.withLock {
            _ = connections.removeValue(forKey: id)
            if primaryConnection == id { primaryConnection = nil }
        }
    }

    private func isEdge(_ offset: Int64) -> Bool {
        let size = source.fileSize
        return offset < Self.edgeBytes || offset >= size - Self.edgeBytes
    }

    /// Moves priorities to `offset` when this connection is allowed to steer.
    /// `claim` makes this connection the steering one (a new read position);
    /// periodic re-asserts only apply while it still holds that role.
    private func focus(_ offset: Int64, connection id: ObjectIdentifier, claim: Bool) {
        guard !isEdge(offset) else { return }
        let allowed = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            if claim { primaryConnection = id }
            return primaryConnection == id
        }
        if allowed { source.focus(offset) }
    }

    private func serve(_ connection: NWConnection) async {
        guard let header = await receiveHeader(connection),
              let request = Request(header: header) else {
            await send(connection, Self.response(status: "400 Bad Request", headers: [:]))
            return
        }

        let size = source.fileSize
        guard request.method == "GET" || request.method == "HEAD" else {
            await send(connection, Self.response(status: "405 Method Not Allowed", headers: [:]))
            return
        }

        var start: Int64 = 0
        var end: Int64 = size - 1
        var status = "200 OK"
        var headers = [
            "Content-Type": Self.contentType(for: source.fileURL),
            "Accept-Ranges": "bytes",
            "Connection": "close"
        ]

        if let range = request.range {
            guard let resolved = range.resolve(size: size) else {
                headers["Content-Range"] = "bytes */\(size)"
                await send(connection, Self.response(status: "416 Range Not Satisfiable", headers: headers))
                return
            }
            (start, end) = resolved
            status = "206 Partial Content"
            headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
        }
        headers["Content-Length"] = String(max(0, end - start + 1))

        guard await send(connection, Self.response(status: status, headers: headers)),
              request.method == "GET", size > 0 else { return }

        let closed = ClosedFlag()
        // A pending receive completes when the player drops this connection,
        // for example after a seek, so blocked reads stop waiting.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
            if isComplete || error != nil { closed.set() }
        }

        guard let file = try? FileHandle(forReadingFrom: source.fileURL) else { return }
        defer { try? file.close() }

        let id = ObjectIdentifier(connection)
        var position = start
        var focusedAt = position
        var waits = 0
        focus(position, connection: id, claim: true)

        while position <= end {
            if closed.isSet || isStopped || Task.isCancelled { return }

            let available = source.available(position) ?? 0
            guard available > 0 else {
                // Re-assert only while this is still the steering read, so an
                // older blocked connection cannot pull priorities back.
                if waits % 20 == 19 {
                    focus(position, connection: id, claim: false)
                }
                waits += 1
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            waits = 0

            let length = min(available, Self.chunkBytes, end - position + 1)
            let data: Data
            do {
                try file.seek(toOffset: UInt64(position))
                data = try file.read(upToCount: Int(length)) ?? Data()
            } catch {
                return
            }
            guard !data.isEmpty else {
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            guard await send(connection, data) else { return }
            position += Int64(data.count)

            if position - focusedAt >= Self.refocusBytes {
                // Sequential playback reads keep (or take over) steering as
                // they move past the header into the body of the file.
                focus(position, connection: id, claim: true)
                focusedAt = position
            }
        }
    }

    private func receiveHeader(_ connection: NWConnection) async -> String? {
        var buffer = Data()
        let terminator = Data("\r\n\r\n".utf8)
        while buffer.count < 32 * 1024 {
            let chunk: Data? = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8 * 1024) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete || error != nil {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
            guard let chunk else { return nil }
            buffer.append(chunk)
            if let range = buffer.range(of: terminator) {
                return String(data: buffer[..<range.lowerBound], encoding: .utf8)
            }
        }
        return nil
    }

    @discardableResult
    private func send(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private static func response(status: String, headers: [String: String]) -> Data {
        var text = "HTTP/1.1 \(status)\r\n"
        var headers = headers
        if headers["Content-Length"] == nil { headers["Content-Length"] = "0" }
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            text += "\(key): \(value)\r\n"
        }
        text += "\r\n"
        return Data(text.utf8)
    }

    private static func contentType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v": "video/mp4"
        case "mov": "video/quicktime"
        case "mkv": "video/x-matroska"
        case "webm": "video/webm"
        case "avi": "video/x-msvideo"
        default: "application/octet-stream"
        }
    }

    private final class ClosedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private struct Request {
        let method: String
        let range: ByteRange?

        init?(header: String) {
            let lines = header.components(separatedBy: "\r\n")
            let parts = lines.first?.split(separator: " ") ?? []
            guard parts.count >= 2 else { return nil }
            method = String(parts[0]).uppercased()
            var range: ByteRange?
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                guard name == "range" else { continue }
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                range = ByteRange(header: value)
            }
            self.range = range
        }
    }

    private struct ByteRange {
        let start: Int64?
        let end: Int64?

        init?(header: String) {
            guard header.lowercased().hasPrefix("bytes=") else { return nil }
            // Only the first range of a multi-range request is served.
            let spec = header.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard bounds.count == 2 else { return nil }
            let lower = bounds[0].trimmingCharacters(in: .whitespaces)
            let upper = bounds[1].trimmingCharacters(in: .whitespaces)
            start = lower.isEmpty ? nil : Int64(lower)
            end = upper.isEmpty ? nil : Int64(upper)
            if start == nil && end == nil { return nil }
        }

        func resolve(size: Int64) -> (Int64, Int64)? {
            guard size > 0 else { return nil }
            if let start {
                guard start < size else { return nil }
                let last = min(end ?? (size - 1), size - 1)
                guard last >= start else { return nil }
                return (start, last)
            }
            // Suffix range: the last N bytes.
            guard let suffix = end, suffix > 0 else { return nil }
            return (max(0, size - suffix), size - 1)
        }
    }
}
