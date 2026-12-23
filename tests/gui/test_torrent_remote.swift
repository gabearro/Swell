import Foundation

// A generated Swift fixture only. No live reducer, torrent engine, downloads,
// real transfer data, pasteboard access, browser profile or external endpoints.
@main
struct RemoteTests {
    static let magnet = "magnet:?xt=urn:btih:" + String(repeating: "1234", count: 10)

    @MainActor
    private final class Fixture {
        var access: RemoteAccess?
        var announced = false
        var sent = [GUIAction]()
        let rows = [
            Torrent(id: 1, name: "Linux alpha", state: "downloading", progress: 0.75, downloadRate: 128,
                    totalSize: 1024, pieceCount: 4, downloadDir: "/private/example", queuePosition: 2,
                    queuePriority: "normal"),
            Torrent(id: 2, name: "Second", state: "paused", queuePosition: 0, queuePriority: "first"),
            Torrent(id: 9, name: "Linux beta", state: "downloading", queuePosition: 1, queuePriority: "normal")
        ]

        func handle(_ input: RemoteOperation) -> RemoteAnswer {
            switch input {
            case .list(let page):
                return .snapshot(RemoteSnapshot(rows: rows, downloadRate: 128, uploadRate: 16), page)
            case .command(let command):
                guard let action = command.action(in: rows) else {
                    return .reply(.error(422, "Action unavailable."))
                }
                sent.append(action)
                return .reply(.message(202, "Command sent."))
            }
        }

        func start(_ server: RemoteListener) async throws -> RemoteAccess {
            announced = false
            access = nil
            server.start { [weak self] value in
                self?.access = value
                self?.announced = true
            }
            for _ in 0..<300 {
                if announced { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard let access else { fatalError("Loopback listener did not become ready") }
            return access
        }
    }

    private static func checkParser(_ access: RemoteAccess) {
        let header = "GET /api/v1/transfers HTTP/1.1\r\nHost: \(access.authority)\r\n"
        let auth = "Authorization: Bearer \(access.key)\r\n"
        func status(_ text: String) -> Int {
            switch RemoteHTTP.read(Data(text.utf8), access: access) {
            case .reply(let response): return response.status
            case .more: return 0
            case .route: return 200
            }
        }
        precondition(status(header + auth) == 0)
        precondition(status(header + auth + "\r\n") == 200)
        precondition(status(header + "\r\n") == 401)
        precondition(status(header + auth + "Origin: http://example.invalid\r\n\r\n") == 403)
        precondition(status(header + auth + "Sec-Fetch-Site: cross-site\r\n\r\n") == 403)
        precondition(status(header + auth + "Origin: null\r\n\r\n") == 403)
        precondition(status("GET / HTTP/1.1\r\nHost: example.invalid\r\n\r\n") == 403)
        precondition(status(header + auth + "Host: \(access.authority)\r\n\r\n") == 400)
        precondition(status(String(repeating: "x", count: RemoteHTTP.maxHeader)) == 431)
        let post = "POST /api/v1/commands HTTP/1.1\r\nHost: \(access.authority)\r\n" + auth
        precondition(status(post + "Content-Type: text/plain\r\n\r\n") == 415)
        precondition(status(post + "Content-Length: 50000\r\n\r\n") == 413)
        let body = #"{"action":"pause","id":1}"#
        let head = post + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
        precondition(status(head + body.dropLast()) == 0)
        precondition(status(head + body) == 200)
        precondition(status(head + body + "x") == 400)
        print("PASS: HTTP framing, session key, origin, host and request limits")
    }

    @MainActor static func main() async throws {
        precondition(!RemoteControl.shared.running && RemoteControl.shared.endpoint == nil)
        let fixture = Fixture()
        let listener = RemoteListener { fixture.handle($0) }
        let access = try await fixture.start(listener)
        defer { listener.stop() }
        precondition(access.url.host == "127.0.0.1" && access.url.query == nil && access.url.fragment == nil)
        precondition(Data(base64Encoded: access.key)?.count == 32)
        checkParser(access)

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        func request(_ path: String, status: Int = 200, json: String? = nil, withKey: Bool = true) async throws -> Data {
            var req = URLRequest(url: URL(string: path, relativeTo: access.url)!.absoluteURL)
            req.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
            if withKey { req.setValue("Bearer " + access.key, forHTTPHeaderField: "Authorization") }
            if let json {
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue("http://" + access.authority, forHTTPHeaderField: "Origin")
                req.httpBody = Data(json.utf8)
            }
            let (body, response) = try await session.data(for: req)
            let http = response as! HTTPURLResponse
            precondition(http.statusCode == status, "Unexpected HTTP \(http.statusCode), expected \(status)")
            precondition(http.value(forHTTPHeaderField: "Cache-Control") == "no-store")
            precondition(http.value(forHTTPHeaderField: "Referrer-Policy") == "same-origin")
            precondition(http.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == nil)
            precondition(http.value(forHTTPHeaderField: "Content-Security-Policy")?.contains("frame-ancestors 'none'") == true)
            let text = String(decoding: body, as: UTF8.self)
            precondition(!text.contains(access.key) && !text.contains("/private/example"))
            return body
        }
        for path in ["/", "/remote.css", "/remote.js"] {
            let asset = try await request(path, withKey: false)
            let text = String(decoding: asset, as: UTF8.self)
            precondition(!text.contains("Linux alpha") && !text.contains("https://") && asset.count > 500)
        }
        _ = try await request("/api/v1/transfers", status: 401, withKey: false)
        _ = try await request("/api/v1/transfers?limit=101", status: 400)
        _ = try await request("/api/v1/transfers?offset=-1", status: 400)
        let page = try await request("/api/v1/transfers")
        let all = try JSONDecoder().decode(RemoteSnapshot.Page.self, from: page)
        precondition(all.items.map(\.id) == [2, 9, 1] && all.total == 3 && all.downloadRate == 128)
        precondition(all.items[0].earlierBefore == nil && all.items[0].laterBefore == 1)
        precondition(all.items[1].earlierBefore == 2 && all.items[1].laterBefore == -1)
        precondition(all.items[2].earlierBefore == 9 && all.items[2].laterBefore == nil)
        precondition(all.items[0].canResume && !all.items[0].canPause)
        let selection = try await request("/api/v1/transfers?q=LINUX&state=downloading&offset=1&limit=1")
        let filtered = try JSONDecoder().decode(RemoteSnapshot.Page.self, from: selection)
        precondition(filtered.items.map(\.id) == [1] && filtered.matching == 2 && filtered.total == 3)
        precondition(filtered.items[0].earlierBefore == nil && filtered.items[0].laterBefore == nil)
        print("PASS: loopback assets, authenticated transfer listing, queue ordering, search and pagination")

        let path = "/api/v1/commands"
        for text in [#"{"action":"pause","id":1}"#, #"{"action":"resume","id":2}"#,
                     #"{"action":"priority","id":1,"priority":"first"}"#,
                     #"{"action":"before","id":1,"before":9}"#] {
            _ = try await request(path, status: 202, json: text)
        }
        precondition(fixture.sent == [.library([1], "pause"), .library([2], "resume"),
                                     .library([1], "priority", "first"), .library([1], "before", "9")])
        _ = try await request(path, status: 422, json: #"{"action":"pause","id":2}"#)
        _ = try await request(path, status: 422, json: #"{"action":"before","id":1,"before":1}"#)
        _ = try await request(path, status: 422, json: #"{"action":"add","magnet":"file:///example"}"#)
        _ = try await request(path, status: 400, json: #"{"action":"remove","id":1}"#)
        _ = try await request(path, status: 401, json: #"{"action":"resume","id":2}"#, withKey: false)
        precondition(fixture.sent.count == 4)
        _ = try await request(path, status: 202, json: #"{"action":"add","magnet":"\#(magnet)"}"#)
        guard case .importTransfers(let sources, let folder, let policy) = fixture.sent.last else {
            fatalError("Missing import")
        }
        let magnets = try JSONDecoder().decode([String].self, from: Data(sources.utf8))
        precondition(magnets == [magnet] && folder.isEmpty && policy == #"{"paused":true}"#)
        print("PASS: allowed commands, stale IDs, paused magnet import and saved-folder routing")

        if CommandLine.arguments.contains("--web") {
            try await RemoteWebTests.run(access)
            precondition(fixture.sent.last == .library([9], "pause"))
        }
        listener.stop()
        let next = try await fixture.start(listener)
        precondition(next.key != access.key)
        print("PASS: restarting the listener rotates the session key")
    }
}
