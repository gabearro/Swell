import Foundation
import Network
import UniformTypeIdentifiers

/// One local resource per Play. This listener has no access to the remote
/// control API, arbitrary files, torrent names, or unverified disk ranges.
struct VideoResource {
    let url: URL
    let size: Int
    private let authority, type: String

    init(port: UInt16, media: VerifiedMedia) {
        authority = "127.0.0.1:\(port)"
        // The player gets a fresh opaque path, even for the same movie.
        url = URL(string: "http://\(authority)/\(UUID().uuidString).\(media.url.pathExtension)")!
        size = media.size
        let mime = UTType(media.contentType)?.preferredMIMEType ?? ""
        type = mime.hasPrefix("video/") && mime.utf8.allSatisfy({ 33...126 ~= $0 })
            ? mime : "application/octet-stream"
    }

    private func range(_ value: String) -> Range<Int>? {
        guard value.prefix(6).lowercased() == "bytes=" else { return nil }
        let ends = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        func number(_ digits: Substring) -> Int? {
            guard !digits.isEmpty, digits.utf8.allSatisfy({ 48...57 ~= $0 }) else { return nil }
            return Int(digits)
        }
        guard ends.count == 2 else { return nil }
        if ends[0].isEmpty {
            guard let count = number(ends[1]), count > 0 else { return nil }
            return (size - min(size, count))..<size
        }
        guard let start = number(ends[0]), start < size else { return nil }
        if ends[1].isEmpty { return start..<size }
        guard let last = number(ends[1]), last >= start else { return nil }
        return start..<(min(last, size - 1) + 1)
    }

    func response(to head: Data) -> (header: Data, body: Range<Int>?) {
        let base = "Connection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n" +
            "X-Content-Type-Options: nosniff\r\nCross-Origin-Resource-Policy: same-origin\r\n"
        func reply(_ status: String, _ extra: String = "", _ length: Int = 0) -> Data {
            Data("HTTP/1.1 \(status)\r\n\(base)\(extra)Content-Length: \(length)\r\n\r\n".utf8)
        }
        guard let (parts, fields) = RemoteHTTP.parseHead(head, allowHTTP10: true),
              parts[0] == "GET" || parts[0] == "HEAD", parts[1] == url.path,
              fields["host"] == authority,
              fields["origin"].map({ $0 == "http://" + authority }) ?? true,
              fields["referer"].map({ $0.hasPrefix("http://" + authority + "/") }) ?? true,
              fields["sec-fetch-site"].map({ ["none", "same-origin"].contains($0) }) ?? true,
              fields["transfer-encoding"] == nil, fields["upgrade"] == nil, fields["expect"] == nil,
              fields["content-length", default: "0"] == "0" else {
            return (reply("404 Not Found"), nil)
        }
        var headers = "Content-Type: \(type)\r\nAccept-Ranges: bytes\r\n"
        if let requested = fields["range"], parts[0] == "GET" {
            guard let bytes = range(requested) else {
                return (reply("416 Range Not Satisfiable", "Content-Range: bytes */\(size)\r\n"), nil)
            }
            headers += "Content-Range: bytes \(bytes.lowerBound)-\(bytes.upperBound - 1)/\(size)\r\n"
            return (reply("206 Partial Content", headers, bytes.count), bytes)
        }
        return (reply("200 OK", headers, size), parts[0] == "HEAD" ? nil : 0..<size)
    }
}

/// Bounded, pull-driven range delivery. Only the player's completed socket
/// write can schedule another verified chunk. Concurrent seeks get separate
/// sinks and share the same round-robin reader as the native player.
@MainActor
final class VerifiedVideoStream {
    private let listener: NWListener
    private weak var reader: TorrentPlayback?
    private var resource: VideoResource?
    private var clients = [ObjectIdentifier: Client]()
    private var stopped = false
    private var accepted = 0
    private var second: UInt64 = 0
    private(set) var delivered = false
    var hasMediaRequest: Bool { clients.values.contains { $0.requestsMedia } }
    private var started: (() -> Void)?

    init(reader: TorrentPlayback) throws {
        self.reader = reader
        listener = try NWListener(using: RemoteHTTP.loopbackTCP())
    }

    func start(media: VerifiedMedia, ready: @escaping @MainActor (URL) -> Void,
               playing: @escaping @MainActor () -> Void, failed: @escaping @MainActor () -> Void) {
        guard !stopped, started == nil, resource == nil else { return }
        started = playing
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                switch state {
                case .ready:
                    guard self.resource == nil else { return }
                    guard let port = self.listener.port?.rawValue else { failed(); return }
                    let value = VideoResource(port: port, media: media)
                    self.resource = value
                    ready(value.url)
                case .waiting, .failed: failed()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { connection.cancel(); return }
                self.accept(connection)
            }
        }
        listener.start(queue: .main)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        started = nil
        listener.cancel()
        resource = nil
        for client in Array(clients.values) { client.close() }
    }

    private func accept(_ connection: NWConnection) {
        let tick = DispatchTime.now().uptimeNanoseconds / 1_000_000_000
        if tick != second { second = tick; accepted = 0 }
        guard !stopped, let resource, clients.count < 8, accepted < 48,
              case let .hostPort(.ipv4(address), _) = connection.endpoint,
              address.rawValue == IPv4Address.loopback.rawValue else {
            connection.cancel()
            return
        }
        accepted += 1
        let client = Client(connection, owner: self)
        clients[ObjectIdentifier(client)] = client
        client.start(resource)
    }

    private final class Client: PreviewSink {
        weak var owner: VerifiedVideoStream?
        let connection: NWConnection
        private(set) var isCancelled = false
        private var input = Data()
        private var remaining: Range<Int>?
        private(set) var requestsMedia = false
        private var chunk = Data()
        private var timeout: Task<Void, Never>?

        init(_ connection: NWConnection, owner: VerifiedVideoStream) {
            self.connection = connection
            self.owner = owner
        }

        func start(_ resource: VideoResource) {
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled: MainActor.assumeIsolated { self?.close() }
                default: break
                }
            }
            connection.start(queue: .main)
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                self?.close()
            }
            receive(resource)
        }

        private func receive(_ resource: VideoResource) {
            let limit = RemoteHTTP.maxHeader - input.count
            guard limit > 0 else { close(); return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: limit) { [weak self] data, _, done, error in
                MainActor.assumeIsolated {
                    guard let self, !self.isCancelled else { return }
                    guard error == nil, let data, !data.isEmpty else { self.close(); return }
                    self.input.append(data)
                    guard let end = self.input.range(of: RemoteHTTP.separator) else {
                        if done { self.close() } else { self.receive(resource) }
                        return
                    }
                    guard end.upperBound == self.input.endIndex else { self.close(); return }
                    self.timeout?.cancel()
                    let reply = resource.response(to: self.input[..<end.lowerBound])
                    self.input = Data()
                    self.remaining = reply.body
                    // HEAD and a sniff such as bytes=0-1 only establish that
                    // the URL works. Wait for a substantive data request.
                    self.requestsMedia = (reply.body?.count ?? 0) >= min(64, resource.size)
                    if reply.body != nil && !done {
                        // Watch for an abandoned seek while the reader is
                        // waiting on the swarm. No pipelining or request body.
                        self.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) {
                            [weak self] _, _, _, _ in
                            MainActor.assumeIsolated { self?.close() }
                        }
                    }
                    self.write(reply.header, payload: false)
                }
            }
        }

        private func write(_ bytes: Data, payload: Bool) {
            connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
                MainActor.assumeIsolated {
                    guard let self, !self.isCancelled else { return }
                    guard error == nil, let owner = self.owner, let reader = owner.reader else {
                        self.close()
                        return
                    }
                    if payload && self.requestsMedia && !owner.delivered {
                        owner.delivered = true
                        let callback = owner.started
                        owner.started = nil
                        callback?()
                    }
                    guard let range = self.remaining, !range.isEmpty else { self.close(); return }
                    let next = range.lowerBound + min(65_536, range.count)
                    self.remaining = next..<range.upperBound
                    reader.enqueue(self, range: range.lowerBound..<next)
                }
            })
        }

        func deliver(_ bytes: Data) {
            if chunk.isEmpty { chunk = bytes } else { chunk.append(bytes) }
        }

        func finish(_ error: Error?) {
            guard error == nil, !chunk.isEmpty, !isCancelled else { close(); return }
            write(chunk, payload: true)
            chunk = Data()
        }

        func close() {
            guard !isCancelled else { return }
            isCancelled = true
            timeout?.cancel()
            connection.cancel()
            owner?.clients.removeValue(forKey: ObjectIdentifier(self))
            owner?.reader?.cancel(self)
        }
    }
}
