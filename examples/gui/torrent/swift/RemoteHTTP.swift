import Foundation
import Network
import Security

// One ephemeral, in-memory capability per enabled session. Never interpolate
// this value into a URL, a response, diagnostic output or persisted settings.
struct RemoteAccess: Sendable {
    let port: UInt16
    let key: String
    var authority: String { "127.0.0.1:\(port)" }
    var url: URL { URL(string: "http://" + authority + "/")! }

    static func make(port: UInt16) -> Self? {
        var buffer = [UInt8](repeating: 0, count: 32)
        guard port != 0, SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer) == errSecSuccess else {
            return nil
        }
        return Self(port: port, key: Data(buffer).base64EncodedString())
    }
}

// Small HTTP/1.1 subset. One origin-form request per connection. No uploads,
// proxy requests, transfer encodings, pipelining, upgrades or cookies.
enum RemoteHTTP {
    static let maxHeader = 16_384
    static let maxBody = 12_288
    static let separator = Data([13, 10, 13, 10])

    static func loopbackTCP() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.requiredInterfaceType = .loopback
        return parameters
    }

    struct Reply: Sendable {
        let status: Int
        let type: String
        let body: Data

        static func json<T: Encodable>(_ status: Int, _ value: T) -> Self {
            let body = try? JSONEncoder().encode(value)
            return Self(status: body == nil ? 500 : status, type: "application/json",
                        body: body ?? Data(#"{"error":"Could not encode the response."}"#.utf8))
        }

        static func message(_ status: Int, _ message: String) -> Self { json(status, ["message": message]) }
        static func error(_ status: Int, _ message: String) -> Self { json(status, ["error": message]) }

        func serialized() -> Data {
            let reason = switch status {
            case 200: "OK"
            case 201: "Created"
            case 202: "Accepted"
            case 400: "Bad Request"
            case 401: "Unauthorized"
            case 403: "Forbidden"
            case 404: "Not Found"
            case 413: "Content Too Large"
            case 415: "Unsupported Media Type"
            case 422: "Unprocessable Content"
            case 431: "Request Header Fields Too Large"
            case 503: "Service Unavailable"
            default: "Internal Server Error"
            }
            var headers = [
                "HTTP/1.1 \(status) \(reason)",
                "Connection: close",
                "Content-Type: \(type); charset=utf-8",
                "Content-Length: \(body.count)",
                "Cache-Control: no-store",
                "X-Content-Type-Options: nosniff",
                // With no-referrer, Fetch can serialize a same-origin POST's
                // Origin as null. Keep the real origin for our own endpoint.
                "Referrer-Policy: same-origin",
                "X-Frame-Options: DENY",
                "Cross-Origin-Resource-Policy: same-origin",
                "Cross-Origin-Opener-Policy: same-origin",
                "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
            ]
            if status == 401 { headers.append(#"WWW-Authenticate: Bearer realm="CPS Torrent""#) }
            var data = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            data.append(body)
            return data
        }
    }

    enum Result {
        case more
        case reply(Reply)
        case route(RemoteOperation)
    }

    // Both local listeners use the same bounded header grammar. Their
    // authorities, routes, authentication and lifetimes are independent.
    static func parseHead(_ bytes: Data, allowHTTP10: Bool = false) -> (parts: [String], fields: [String: String])? {
        guard bytes.count <= maxHeader, let header = String(data: bytes, encoding: .ascii) else { return nil }
        let lines = header.components(separatedBy: "\r\n")
        guard lines.count <= 64, let first = lines.first,
              !first.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { return nil }
        let parts = first.components(separatedBy: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1" || (allowHTTP10 && parts[2] == "HTTP/1.0"),
              parts[1].hasPrefix("/"), !parts[1].hasPrefix("//"),
              parts[1].utf8.count <= 2048, !parts[1].contains("#") else { return nil }

        var fields = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].lowercased()
            let raw = line[line.index(after: colon)...]
            guard !name.isEmpty, fields[name] == nil,
                  name.utf8.allSatisfy({ 97...122 ~= $0 || 48...57 ~= $0 || $0 == 45 }),
                  raw.utf8.allSatisfy({ 32...126 ~= $0 || $0 == 9 }) else { return nil }
            fields[name] = raw.trimmingCharacters(in: .whitespaces)
        }
        return (parts, fields)
    }

    static func read(_ bytes: Data, access: RemoteAccess) -> Result {
        let bad = Result.reply(.error(400, "Invalid request."))
        let large = Result.reply(.error(431, "Headers are too large."))
        let forbidden = Result.reply(.error(403, "Use the address shown in Settings."))
        guard let boundary = bytes.range(of: separator) else {
            return bytes.count < maxHeader ? .more : large
        }
        guard boundary.upperBound <= maxHeader else { return large }
        guard let (parts, fields) = parseHead(bytes[..<boundary.lowerBound]) else { return bad }
        let origin = "http://" + access.authority
        guard fields["host"] == access.authority,
              fields["origin"].map({ $0 == origin }) ?? true,
              fields["referer"].map({ $0.hasPrefix(origin + "/") }) ?? true else { return forbidden }
        let page = parts[0] == "GET" && parts[1] == "/"
        if let site = fields["sec-fetch-site"], site != "same-origin", !(page && site == "none") {
            return forbidden
        }
        let length = fields["content-length"] ?? "0"
        guard fields["transfer-encoding"] == nil, fields["content-encoding"] == nil,
              fields["expect"] == nil, fields["upgrade"] == nil,
              length.utf8.allSatisfy({ 48...57 ~= $0 }), let count = Int(length) else { return bad }
        guard count <= maxBody else { return .reply(.error(413, "Request is too large.")) }
        let body = bytes[boundary.upperBound...]
        guard body.count <= count, parts[0] == "POST" || count == 0 else { return bad }
        if parts[0] == "GET" {
            let asset: (String, String)?
            switch parts[1] {
            case "/": asset = ("text/html", RemoteWeb.html)
            case "/remote.css": asset = ("text/css", RemoteWeb.css)
            case "/remote.js": asset = ("text/javascript", RemoteWeb.javascript)
            default: asset = nil
            }
            if let (type, text) = asset {
                return .reply(Reply(status: 200, type: type, body: Data(text.utf8)))
            }
        }
        guard parts[1].hasPrefix("/api/v1/") else { return .reply(.error(404, "Not found.")) }
        guard fields["authorization"] == "Bearer " + access.key else {
            return .reply(.error(401, "Copy the current key from Settings on your Mac."))
        }
        if parts[0] == "GET", let url = URLComponents(string: parts[1]), url.path == "/api/v1/transfers" {
            var parameters = [String: String]()
            for field in url.queryItems ?? [] {
                guard let value = field.value, parameters.updateValue(value, forKey: field.name) == nil else {
                    return bad
                }
            }
            guard let page = RemotePage(parameters) else { return bad }
            return .route(.list(page))
        }
        if parts[0] == "POST", parts[1] == "/api/v1/commands" {
            guard fields["content-type"]?.lowercased().split(separator: ";").first == "application/json" else {
                return .reply(.error(415, "Send JSON."))
            }
            guard count > 0 else { return bad }
            if body.count < count { return .more }
            guard let command = try? JSONDecoder().decode(RemoteCommand.self, from: body) else { return bad }
            return .route(.command(command))
        }
        return .reply(.error(404, "Not found."))
    }
}

// All listener and socket state is confined to this serial queue. Only the
// validated operation and a value snapshot or short reply cross to the GUI.
final class RemoteListener: @unchecked Sendable {
    typealias Handler = @MainActor @Sendable (RemoteOperation) -> RemoteAnswer
    typealias StateHandler = @MainActor @Sendable (RemoteAccess?) -> Void

    private final class Client {
        let socket: NWConnection
        var input = Data()
        var work: Task<Void, Never>?

        init(_ socket: NWConnection) { self.socket = socket }
    }

    private let queue = DispatchQueue(label: "org.cps.torrent.remote", qos: .utility)
    private let handler: Handler
    private var listener: NWListener?
    private var clients = [UUID: Client]()
    private var access: RemoteAccess?
    private var lastSecond: UInt64 = 0
    private var accepted = 0

    init(handler: @escaping Handler) { self.handler = handler }

    func start(_ changed: @escaping StateHandler) {
        queue.async { [self] in
            guard listener == nil else { return }
            do {
                let service = try NWListener(using: RemoteHTTP.loopbackTCP())
                listener = service
                service.newConnectionHandler = { [weak self] connection in
                    guard let self else { connection.cancel(); return }
                    self.accept(connection)
                }
                service.stateUpdateHandler = { [weak self, weak service] state in
                    guard let self, let service, self.listener === service else { return }
                    switch state {
                    case .ready:
                        guard self.access == nil else { return }
                        guard let port = service.port?.rawValue, let access = RemoteAccess.make(port: port) else {
                            self.failed(changed)
                            return
                        }
                        self.access = access
                        Task { @MainActor in changed(access) }
                    case .failed, .waiting: self.failed(changed)
                    default: break
                    }
                }
                service.start(queue: queue)
            } catch {
                failed(changed)
            }
        }
    }

    private func failed(_ changed: @escaping StateHandler) {
        close()
        Task { @MainActor in changed(nil) }
    }

    func stop() { queue.async { [self] in close() } }

    private func close() {
        access = nil
        listener?.cancel()
        listener = nil
        for id in Array(clients.keys) { finish(id) }
    }

    private func finish(_ id: UUID) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.work?.cancel()
        client.socket.cancel()
    }

    private func accept(_ connection: NWConnection) {
        let second = DispatchTime.now().uptimeNanoseconds / 1_000_000_000
        if second != lastSecond { accepted = 0; lastSecond = second }
        guard access != nil, clients.count < 12, accepted < 32,
              case let .hostPort(.ipv4(address), _) = connection.endpoint,
              address.rawValue == IPv4Address.loopback.rawValue else {
            connection.cancel()
            return
        }
        accepted += 1
        let id = UUID()
        clients[id] = Client(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish(id)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in self?.finish(id) }
        receive(id)
    }

    private func receive(_ id: UUID) {
        guard let client = clients[id] else { return }
        client.socket.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            guard let self, let access = self.access, let client = self.clients[id] else { return }
            guard let data, error == nil else { self.finish(id); return }
            client.input.append(data)
            switch RemoteHTTP.read(client.input, access: access) {
            case .more:
                if done { self.finish(id) } else { self.receive(id) }
            case .reply(let reply):
                self.send(reply, to: id)
            case .route(let operation):
                client.input = Data()
                client.work = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    let answer = self.handler(operation)
                    self.queue.async {
                        guard self.clients[id] != nil else { return }
                        switch answer {
                        case .snapshot(let snapshot, let page):
                            self.send(.json(200, snapshot.page(page)), to: id)
                        case .reply(let reply):
                            self.send(reply, to: id)
                        }
                    }
                }
            }
        }
    }

    private func send(_ reply: RemoteHTTP.Reply, to id: UUID) {
        clients[id]?.socket.send(content: reply.serialized(), completion: .contentProcessed { [weak self] _ in
            self?.finish(id)
        })
    }
}
