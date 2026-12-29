import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import SwiftUI

private typealias SourceState = SwiftUI.State

private struct SourceProblem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct TorrentSource: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable {
        case feed = "RSS or Atom"
        case folder = "Watch folder"
    }

    var id = UUID()
    var kind = Kind.feed
    var name = ""
    var location = ""
    var destination = ""
    var include = ""
    var exclude = ""
    var tags = ""
    var paused = true
    var enabled = true
    var minutes = 15

    var title: String {
        if !name.isEmpty { return name }
        switch kind {
        case .feed: return URL(string: location)?.host ?? "Feed"
        case .folder: return (location as NSString).lastPathComponent
        }
    }

    var cleaned: Self {
        var result = self
        result.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.location = location.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .folder { result.location = (result.location as NSString).expandingTildeInPath }
        let folder = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        result.destination = (folder as NSString).expandingTildeInPath
        result.tags = Self.terms(tags).joined(separator: ",")
        return result
    }

    var problem: String? {
        guard location.utf8.count <= 8192, name.count <= 100,
              tags.utf8.count <= 512, include.count <= 256, exclude.count <= 256 else {
            return "Shorten the source address, name or filters."
        }
        switch kind {
        case .feed:
            guard TorrentFeed.https(location) != nil else { return "Enter an HTTPS feed URL." }
            guard [5, 15, 30, 60].contains(minutes) else { return "Choose a feed refresh interval." }
        case .folder:
            guard location.hasPrefix("/") else { return "Choose a folder to monitor." }
        }
        guard destination.isEmpty || destination.hasPrefix("/") else { return "Choose a download folder." }
        guard Self.terms(tags).count <= 128,
              Self.terms(tags).allSatisfy({ LibraryGroup.cleanLabel($0) != nil }) else {
            return "Enter up to 128 comma-separated tags of 64 characters each."
        }
        return nil
    }

    private static func terms(_ value: String) -> [String] {
        value.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private var endpoint: String {
        if kind == .folder {
            return URL(fileURLWithPath: location, isDirectory: true).standardizedFileURL.path
        }
        guard kind == .feed, var parts = URLComponents(string: location) else { return location }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        if parts.port == 443 { parts.port = nil }
        if parts.path.isEmpty { parts.path = "/" }
        return parts.string ?? location
    }

    func sameLocation(as other: Self) -> Bool {
        kind == other.kind && endpoint == other.endpoint
    }

    func sameFilters(as other: Self) -> Bool {
        func phrases(_ text: String) -> Set<String> {
            Set(Self.terms(text).map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) })
        }
        return phrases(include) == phrases(other.include) && phrases(exclude) == phrases(other.exclude)
    }

    func sameRule(as other: Self) -> Bool {
        sameLocation(as: other) && sameFilters(as: other)
    }

    func matches(_ title: String) -> Bool {
        func contains(_ phrase: String) -> Bool {
            title.range(of: phrase, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        let allowed = Self.terms(include)
        return (allowed.isEmpty || allowed.contains(where: contains)) &&
            !Self.terms(exclude).contains(where: contains)
    }

    var policy: String {
        struct Policy: Encodable { let paused: Bool; let tags: String }
        guard let data = try? JSONEncoder().encode(Policy(paused: paused, tags: tags)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Parse only the title and download links. Neither HTML descriptions nor
/// ordinary article links should cause a request to an unrelated web page.
final class TorrentFeed: NSObject, XMLParserDelegate {
    static let feedLimit = 2 * 1024 * 1024
    static let torrentLimit = 16 * 1024 * 1024

    struct Item: Sendable {
        let title: String
        let address: String
        let identity: String
        var size: Int64?
        var seeders: Int?
        var leechers: Int?
        var published: Date?
        var copies = 1
        var magnet: Bool { address.lowercased().hasPrefix("magnet:?") }
    }

    private let base: URL
    private let matches: ((String) -> Bool)?
    private var depth = 0
    private var entryDepth = 0
    private var title = ""
    private var guid = ""
    private var capture: String?
    private var text = ""
    private var magnet: (String, String)?
    private var enclosure: URL?
    private var size: Int64?
    private var seeders: Int?
    private var leechers: Int?
    private var published: Date?
    private lazy var rssDates = ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z"].map { pattern in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = pattern
        return formatter
    }
    private var items: [Item] = []
    private var seen: [String: Int] = [:]
    private var entries = 0
    private var problem: SourceProblem?

    private init(base: URL, matches: ((String) -> Bool)?) {
        self.base = base
        self.matches = matches
    }

    static func https(_ raw: String, base: URL? = nil) -> URL? {
        guard !raw.isEmpty, raw.utf8.count <= 8192, !raw.contains(where: \.isWhitespace),
              let url = URL(string: raw, relativeTo: base)?.absoluteURL,
              url.scheme?.lowercased() == "https", !(url.host ?? "").isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil,
              url.port.map({ 1...65535 ~= $0 }) ?? true else { return nil }
        return url
    }

    static func magnetKey(_ raw: String, maxBytes: Int = 8192) -> String? {
        guard raw.utf8.count <= maxBytes, raw.prefix(8).lowercased() == "magnet:?",
              let items = URLComponents(string: raw)?.queryItems else { return nil }
        for item in items where item.name.lowercased() == "xt" {
            guard let xt = item.value?.lowercased() else { continue }
            if xt.hasPrefix("urn:btih:") {
                let key = xt.dropFirst("urn:btih:".count)
                if key.utf8.count == 40 && key.allSatisfy(\.isHexDigit) { return xt }
                if key.count == 32 && key.utf8.allSatisfy({ 97...122 ~= $0 || 50...55 ~= $0 }) { return xt }
            }
            if xt.hasPrefix("urn:btmh:1220") {
                let key = xt.dropFirst("urn:btmh:1220".count)
                if key.utf8.count == 64 && key.allSatisfy(\.isHexDigit) { return xt }
            }
        }
        return nil
    }

    static func parse(_ data: Data, base: URL, matches: ((String) -> Bool)? = nil) throws -> [Item] {
        // Only accept UTF-8 feeds without a DTD. In addition to disabling
        // external resolution this avoids expanding internal entity trees.
        guard data.count <= feedLimit, !data.contains(0), let xml = String(data: data, encoding: .utf8),
              xml.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil,
              xml.range(of: "<!ENTITY", options: .caseInsensitive) == nil else {
            throw SourceProblem("Use a UTF-8 feed up to 2 MiB without a document type or entity declarations.")
        }
        let reader = TorrentFeed(base: base, matches: matches)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        let parsed = parser.parse()
        if let problem = reader.problem { throw problem }
        guard parsed && parser.parserError == nil else { throw SourceProblem("The feed contains invalid XML.") }
        return reader.items
    }

    private func consider(_ raw: String, type: String = "") {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let key = Self.magnetKey(value) {
            if magnet == nil { magnet = (value, key) }
        } else if enclosure == nil, let url = Self.https(value, base: base),
                  url.pathExtension.lowercased() == "torrent" ||
                  type.lowercased().split(separator: ";").first == "application/x-bittorrent" {
            enclosure = url
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        depth += 1
        let tag = elementName.lowercased()
        if depth == 1 && !["rss", "feed", "rdf"].contains(tag) {
            problem = SourceProblem("The address did not return an RSS or Atom feed.")
            parser.abortParsing()
            return
        }
        if depth > 48 || Task.isCancelled {
            problem = SourceProblem("Feed parsing was interrupted or the XML is too deeply nested.")
            parser.abortParsing()
            return
        }
        if entryDepth == 0 && (tag == "item" || tag == "entry") {
            entries += 1
            if entries > 1_000 {
                problem = SourceProblem("Choose a feed with at most 1,000 entries.")
                parser.abortParsing()
                return
            }
            entryDepth = depth
            title = ""
            guid = ""
            magnet = nil
            enclosure = nil
            size = nil
            seeders = nil
            leechers = nil
            published = nil
        }
        guard entryDepth > 0, depth == entryDepth + 1 else { return }
        if ["title", "guid", "id", "magneturi", "magnet", "link", "size", "seeders", "leechers",
            "pubdate", "published", "updated", "date"].contains(tag) {
            capture = tag
            text = ""
        }
        if tag == "enclosure", let url = attributes["url"] {
            consider(url, type: attributes["type"] ?? "")
            if let bytes = Int64(attributes["length"] ?? ""), bytes > 0 { size = bytes }
        } else if tag == "link", let href = attributes["href"],
                  ["enclosure", "alternate"].contains(attributes["rel"]?.lowercased() ?? "alternate") {
            consider(href, type: attributes["type"] ?? "")
        } else if tag == "attr", let name = attributes["name"]?.lowercased(), let value = attributes["value"] {
            if name == "magneturl" { consider(value) }
            else { setStatistic(name, value) }
        }
    }

    private func setStatistic(_ name: String, _ text: String) {
        guard let value = Int(text), value >= 0 else { return }
        switch name {
        case "size" where value > 0: size = Int64(value)
        case "seeders": seeders = value
        case "leechers": leechers = value
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard capture != nil, text.utf8.count <= 8192 else { return }
        text += string.prefix(8193)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        self.parser(parser, foundCharacters: String(decoding: CDATABlock.prefix(8193), as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        defer { depth -= 1 }
        guard entryDepth > 0 else { return }
        if depth == entryDepth + 1, let capture {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch capture {
            case "title": title = value
            case "guid", "id": guid = value
            case "size", "seeders", "leechers": setStatistic(capture, value)
            case "pubdate", "published", "updated", "date":
                if value.utf8.count <= 80, capture != "updated" || published == nil {
                    if let date = (try? Date(value, strategy: .iso8601)) ??
                        (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) ??
                        rssDates.lazy.compactMap({ $0.date(from: value) }).first {
                        published = date
                    }
                }
            default: consider(value)
            }
            self.capture = nil
        }
        guard entryDepth == depth else { return }
        entryDepth = 0
        var item: Item
        if let magnet {
            let displayName = title.isEmpty ? URLComponents(string: magnet.0)?.queryItems?
                .first(where: { $0.name.lowercased() == "dn" })?.value : nil
            item = Item(title: displayName ?? title, address: magnet.0, identity: magnet.1)
        } else if let url = enclosure {
            let urlString = url.absoluteString
            item = Item(title: title.isEmpty ? url.lastPathComponent : title, address: urlString,
                        identity: guid.isEmpty ? urlString : guid)
        } else { return }
        item.size = size
        item.seeders = seeders
        item.leechers = leechers
        item.published = published
        // A feed may list a magnet twice under different release titles.
        // An excluded title must never obscure a later matching title.
        guard matches?(item.title) != false else { return }
        if let index = seen[item.identity] {
            items[index].copies += 1
        } else {
            seen[item.identity] = items.count
            items.append(item)
        }
    }
}

/// URLSession calls a session's delegates on one serial operation queue.
/// The continuation is the sole channel out of that queue. Receiving data
/// chunks avoids an async iterator step for every byte of a large enclosure.
final class FeedRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private typealias Response = (Data, HTTPURLResponse)
    private let completion: AsyncThrowingStream<Response, Error>.Continuation
    private let limit: Int
    private let conditional: Bool
    private var response: HTTPURLResponse?
    private var buffer = Data()
    private var redirects = 0

    private init(limit: Int, conditional: Bool,
                 completion: AsyncThrowingStream<Response, Error>.Continuation) {
        self.limit = limit
        self.conditional = conditional
        self.completion = completion
    }

    static func fetch(_ url: URL, limit: Int, etag: String? = nil,
                      modified: String? = nil) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        guard TorrentFeed.https(url.absoluteString) != nil else { throw SourceProblem("HTTPS is required.") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 45
        var request = URLRequest(url: url)
        request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        request.setValue(modified, forHTTPHeaderField: "If-Modified-Since")
        let (responses, sink) = AsyncThrowingStream<Response, Error>.makeStream()
        let collector = FeedRequest(limit: limit, conditional: etag != nil || modified != nil, completion: sink)
        let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: request).resume()
        for try await data in responses { return data }
        throw CancellationError()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        redirects += 1
        guard redirects <= 5, let address = request.url?.absoluteString,
              TorrentFeed.https(address) != nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    private var tooLarge: SourceProblem {
        SourceProblem("The download exceeds the \(limit >> 20) MiB size limit.")
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completion.finish(throwing: SourceProblem("Invalid HTTPS response."))
            completionHandler(.cancel)
            return
        }
        if http.statusCode == 304 && conditional {
            completion.yield((Data(), http))
            completion.finish()
            completionHandler(.cancel)
        } else if http.statusCode != 200 {
            completion.finish(throwing: SourceProblem("Server returned HTTP \(http.statusCode)."))
            completionHandler(.cancel)
        } else if http.expectedContentLength > limit {
            completion.finish(throwing: tooLarge)
            completionHandler(.cancel)
        } else {
            self.response = http
            if http.expectedContentLength > 0 { buffer.reserveCapacity(Int(http.expectedContentLength)) }
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= limit - buffer.count else {
            completion.finish(throwing: tooLarge)
            dataTask.cancel()
            return
        }
        buffer.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            completion.finish(throwing: error)
        } else if let response {
            completion.yield((buffer, response))
            completion.finish()
        } else {
            completion.finish(throwing: SourceProblem("No HTTPS response."))
        }
    }
}

struct SourceHistory: Codable, Equatable, Sendable {
    var recent: [String] = []
    var cursor: String?
    var etag: String?
    var modified: String?

    mutating func record(_ accepted: Set<String>) {
        guard !accepted.isEmpty else { return }
        recent.removeAll { accepted.contains($0) }
        recent.append(contentsOf: accepted.sorted())
        if recent.count > 4096 { recent.removeFirst(recent.count - 4096) }
    }
}

/// A scan reads and prepares local files off the main actor. No transfer is
/// submitted until the user’s source configuration is checked again.
struct SourceScan: Sendable {
    struct Download: Sendable {
        let address: String
        let identity: String
        var content: String?
    }

    private static let batchLimit = 8
    private let known: Set<String>
    private(set) var cursor: String?
    private(set) var downloads: [Download] = []
    private(set) var previouslyImported = Set<String>()
    private(set) var watchStamps: [String: Date] = [:]
    private(set) var watchedFolder: URL?
    private(set) var settling = false
    private(set) var remaining = false
    private(set) var issue: String?
    private(set) var etag: String?
    private(set) var modified: String?

    init(history: SourceHistory) {
        known = Set(history.recent)
        cursor = history.cursor
        etag = history.etag
        modified = history.modified
    }

    static func key(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: SHA256.hash(data: data).flatMap {
            [digits[Int($0 >> 4)], digits[Int($0 & 15)]]
        }, as: UTF8.self)
    }

    static func fileStamp(_ url: URL) throws -> TorrentCreation.Stamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw SourceProblem("A watched file is unavailable.") }
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        return TorrentCreation.Stamp(info)
    }

    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    /// A payload can itself be a .torrent. Importing it as a new job would
    /// make the watcher follow a chain of transfers. Match the actual file,
    /// including hard links, without excluding unrelated files of that name.
    private static func transferFiles(in watched: URL, rows: [Torrent]) throws -> Set<FileIdentity> {
        guard !rows.isEmpty else { return [] }
        let components = Set(watched.pathComponents.map { $0.lowercased() })
        var excluded = Set<FileIdentity>()
        for row in rows where row.hasMetadata && !row.name.isEmpty && !row.downloadDir.isEmpty {
            let name = row.name.lowercased()
            guard (name.hasSuffix(".torrent") || components.contains(name)),
                  name != ".", name != "..", !name.contains("/") else { continue }
            try Task.checkCancellation()
            let parent = (row.downloadDir as NSString).expandingTildeInPath
            let payload = URL(fileURLWithPath: parent, isDirectory: true).appendingPathComponent(row.name)
            var value = stat()
            guard lstat(payload.path, &value) == 0 else { continue }
            if value.st_mode & S_IFMT == S_IFDIR {
                let path = payload.resolvingSymlinksInPath().path
                if watched.path == path || watched.path.hasPrefix(path + "/") {
                    throw SourceProblem("Choose a watch folder outside the files of an existing transfer.")
                }
            } else if value.st_mode & S_IFMT == S_IFREG {
                excluded.insert(FileIdentity(device: value.st_dev, inode: value.st_ino))
            }
        }
        return excluded
    }

    private static func read(_ url: URL, stamp: TorrentCreation.Stamp) throws -> Data {
        guard stamp.length > 0, stamp.length <= TorrentFeed.torrentLimit else {
            throw SourceProblem("A watched torrent is empty or larger than 16 MiB.")
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw SourceProblem("A watched torrent could not be opened.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var value = stat()
        guard fstat(fd, &value) == 0, TorrentCreation.Stamp(value) == stamp,
              let data = try handle.read(upToCount: Int(stamp.length)), data.count == stamp.length,
              fstat(fd, &value) == 0, TorrentCreation.Stamp(value) == stamp else {
            throw SourceProblem("A watched file is still changing. It will be checked again.")
        }
        return data
    }

    // Run before any source can reuse an older copy. Keep unknown files and
    // anything needed for recovery. Bound the work on a long-lived library.
    static func trimCache(_ cache: URL, protecting keys: String, now: Date,
                          recycle: (URL) throws -> Void = {
                              try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
                          }) {
        let files = FileManager.default
        let parent = cache.deletingLastPathComponent()
        var directory = stat()
        guard !keys.isEmpty, lstat(cache.path, &directory) == 0,
              directory.st_mode & S_IFMT == S_IFDIR,
              let siblings = try? files.contentsOfDirectory(atPath: parent.path),
              siblings.contains("session.json"),
              !siblings.contains(where: { $0.hasPrefix("session.json.unreadable-") }),
              let keep = try? JSONDecoder().decode(Set<String>.self, from: Data(keys.utf8)),
              let entries = files.enumerator(at: cache, includingPropertiesForKeys: [],
                                             options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants])
        else { return }
        let cutoff = Int(now.timeIntervalSince1970) - 30 * 86_400
        var bytes = 64 << 20
        var remaining = 128
        for case let file as URL in entries {
            if Task.isCancelled || remaining == 0 || bytes <= 0 { break }
            let name = file.lastPathComponent
            var value = stat()
            guard name.utf8.count == 72, name.hasSuffix(".torrent"), !keep.contains(name),
                  lstat(file.path, &value) == 0, value.st_nlink == 1, value.st_mode & S_IFMT == S_IFREG,
                  max(value.st_mtimespec.tv_sec, value.st_ctimespec.tv_sec) < cutoff,
                  value.st_size > 0, value.st_size <= min(bytes, TorrentFeed.torrentLimit)
            else { continue }
            remaining -= 1
            bytes -= Int(value.st_size)
            let stamp = TorrentCreation.Stamp(value)
            guard let data = try? read(file, stamp: stamp), key(data) + ".torrent" == name,
                  (try? fileStamp(file)) == stamp else { continue }
            guard !Task.isCancelled else { break }
            try? recycle(file)
        }
    }

    // Cache immutable copies for session restore. The source folder may be
    // emptied by another application immediately after an import.
    mutating func prepare(_ data: Data, identity: String, cache: URL) throws {
        guard data.count <= TorrentFeed.torrentLimit, data.first == UInt8(ascii: "d"),
              data.last == UInt8(ascii: "e"), data.range(of: Data("4:infod".utf8)) != nil else {
            throw SourceProblem("The download did not contain a .torrent file up to 16 MiB.")
        }
        let digest = Self.key(data)
        let content = "data:" + digest
        if known.contains(content) {
            previouslyImported.insert(identity)
            previouslyImported.insert(content)
            return
        }
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let target = cache.appendingPathComponent(digest + ".torrent")
        if !FileManager.default.fileExists(atPath: target.path) {
            try data.write(to: target, options: .atomic)
        } else {
            guard let stamp = try Self.fileStamp(target), try Self.read(target, stamp: stamp) == data else {
                throw SourceProblem("The cached torrent could not be verified.")
            }
        }
        downloads.append(Download(address: target.path, identity: identity, content: content))
    }

    // Rotate even when earlier entries fail. A group of permanently broken
    // links must not prevent a later, healthy transfer from being imported.
    private mutating func batch<Item>(_ candidates: [(String, Item)]) -> [(String, Item)] {
        let start = cursor.flatMap { key in candidates.firstIndex { $0.0 == key } }.map { $0 + 1 } ?? 0
        cursor = nil
        var selected: [(String, Item)] = []
        for offset in candidates.indices {
            let item = candidates[(start + offset) % candidates.count]
            if known.contains(item.0) {
                previouslyImported.insert(item.0)
            } else if selected.count < Self.batchLimit {
                selected.append(item)
            } else {
                remaining = true
                cursor = selected.last?.0
            }
        }
        return selected
    }

    mutating func watch(_ source: TorrentSource, previous: [String: Date], now: Date, cache: URL,
                        transfers: [Torrent] = []) throws {
        let folder = URL(fileURLWithPath: source.location, isDirectory: true).resolvingSymlinksInPath()
        guard folder != cache.resolvingSymlinksInPath() else {
            throw SourceProblem("Choose a folder other than the automatic import cache.")
        }
        watchedFolder = folder
        let excluded = try Self.transferFiles(in: folder, rows: transfers)
        var failure: Error?
        guard let entries = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [], options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants],
            errorHandler: { _, error in failure = error; return false }
        ) else { throw SourceProblem("The watch folder is unavailable.") }
        var stable: [(String, (URL, TorrentCreation.Stamp))] = []
        for case let file as URL in entries {
            try Task.checkCancellation()
            guard file.pathExtension.lowercased() == "torrent", source.matches(file.lastPathComponent) else { continue }
            do {
                guard let stamp = try Self.fileStamp(file) else { continue }
                let identity = "\(stamp.device)-\(stamp.inode)-\(stamp.length)-\(stamp.seconds)-\(stamp.nanoseconds)"
                let key = "file:\(identity)-\(stamp.changeSeconds)-\(stamp.changeNanoseconds)"
                if watchStamps[key] != nil { continue }
                let first = min(previous[key] ?? now, now)
                watchStamps[key] = first
                if watchStamps.count > 1_000 { break }
                if known.contains(key) || excluded.contains(FileIdentity(device: stamp.device, inode: stamp.inode)) {
                    previouslyImported.insert(key)
                    continue
                }
                guard now.timeIntervalSince(first) >= 2 else { settling = true; continue }
                stable.append((key, (file, stamp)))
            } catch { issue = "“\(file.lastPathComponent)” — \(error.localizedDescription)" }
        }
        if let failure { throw failure }
        guard watchStamps.count <= 1_000 else {
            throw SourceProblem("More than 1,000 files match. Narrow the filter or use a smaller folder.")
        }
        stable.sort { $0.0 < $1.0 }
        for (key, (file, stamp)) in batch(stable) {
            try Task.checkCancellation()
            do { try prepare(Self.read(file, stamp: stamp), identity: key, cache: cache) }
            catch { issue = "“\(file.lastPathComponent)” — \(error.localizedDescription)" }
        }
    }

    private mutating func feed(_ source: TorrentSource, cache: URL) async throws {
        guard let url = TorrentFeed.https(source.location) else { throw SourceProblem("Invalid feed URL.") }
        let (data, response) = try await FeedRequest.fetch(url, limit: TorrentFeed.feedLimit, etag: etag, modified: modified)
        if response.statusCode == 304 { return }
        let items = try TorrentFeed.parse(data, base: response.url ?? url, matches: source.matches)
        etag = response.value(forHTTPHeaderField: "ETag")
        modified = response.value(forHTTPHeaderField: "Last-Modified")
        let matches = items.map {
            ("feed:" + Self.key(Data($0.identity.utf8)), $0)
        }
        for (key, item) in batch(matches) {
            try Task.checkCancellation()
            if item.magnet {
                downloads.append(Download(address: item.address, identity: key))
            } else if let address = TorrentFeed.https(item.address) {
                do {
                    let (file, _) = try await FeedRequest.fetch(address, limit: TorrentFeed.torrentLimit)
                    try prepare(file, identity: key, cache: cache)
                } catch { issue = error.localizedDescription }
            }
        }
    }

    static func scan(_ source: TorrentSource, history: SourceHistory,
                     previous: [String: Date], cache: URL, transfers: [Torrent] = []) async throws -> Self {
        var scan = Self(history: history)
        switch source.kind {
        case .feed: try await scan.feed(source, cache: cache)
        case .folder: try scan.watch(source, previous: previous, now: Date(), cache: cache, transfers: transfers)
        }
        try Task.checkCancellation()
        return scan
    }
}

/// A feed validator or watch identity must never outlive a failed session save.
/// A later, coalesced snapshot also contains all earlier accepted imports.
struct SourceReceipt {
    static func checked(_ token: String, in tokens: String) -> Bool {
        !token.isEmpty && tokens.split(separator: ",").contains { $0 == token }
    }

    private struct Reply: Decodable {
        let revision: Int?
        let outcomes: [String]?
        let error: String?
    }

    private let revision: Int
    private let outcomes: [String]

    init(_ response: String, count: Int) throws {
        let reply = try? JSONDecoder().decode(Reply.self, from: Data(response.utf8))
        if let message = reply?.error { throw SourceProblem(message) }
        guard let revision = reply?.revision, revision >= 0,
              let outcomes = reply?.outcomes, outcomes.count == count,
              revision > 0 || !outcomes.contains(where: { $0 == "accepted" || $0 == "duplicate" })
        else { throw SourceProblem("The transfer service did not confirm the import.") }
        self.revision = revision
        self.outcomes = outcomes
    }

    func results(savedThrough saved: Int) -> [String]? {
        saved >= revision ? outcomes : nil
    }
}

@MainActor
final class TorrentSources: ObservableObject {
    static let shared = TorrentSources(defaults: .standard,
        cache: URL.applicationSupportDirectory.appendingPathComponent("CpsTorrent/Sources", isDirectory: true))

    struct Health: Codable, Equatable {
        var checked: Date?
        var total = 0
        var message = ""
        var problem: String?
    }

    private static let key = "CpsTorrent.automaticSources.v1"
    private static let concurrentChecks = 3
    private weak var store: GUIStore?
    private var availability: AnyCancellable?
    private var closing: AnyCancellable?
    private let defaults: UserDefaults?
    private let cache: URL
    private var cacheReady: Task<Void, Never>?
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var snapshots: [UUID: [String: Date]] = [:]
    private var watchedFolders: [UUID: URL] = [:]
    private var histories: [UUID: SourceHistory] = [:]
    @Published private(set) var sources: [TorrentSource] = []
    @Published private(set) var health: [UUID: Health] = [:]
    @Published private(set) var checking = Set<UUID>()
    @Published private(set) var available = false

    init(defaults: UserDefaults?, cache: URL) {
        self.defaults = defaults
        self.cache = cache
        guard let data = defaults?.data(forKey: Self.key),
              let entries = try? JSONDecoder().decode([TorrentSource].self, from: data) else { return }
        var seen = Set<UUID>()
        for entry in entries {
            var source = entry.cleaned
            guard seen.insert(source.id).inserted, source.problem == nil else { continue }
            // Older configurations may contain equivalent URLs or folders.
            // Preserve each editable entry and its history, but run just one.
            if source.enabled && sources.contains(where: { $0.enabled && $0.sameRule(as: source) }) {
                source.enabled = false
            }
            sources.append(source)
            let key = Self.key + "." + source.id.uuidString
            if let data = defaults?.data(forKey: key) {
                histories[source.id] = try? JSONDecoder().decode(SourceHistory.self, from: data)
            }
            if let data = defaults?.data(forKey: key + ".health") {
                health[source.id] = try? JSONDecoder().decode(Health.self, from: data)
            }
        }
    }

    func start(store: GUIStore) {
        guard SwellStoreLifetime.active(store), self.store !== store else { return }
        retireJobs()
        self.store = store
        closing = NotificationCenter.default.publisher(for: .swellStoreClosing).sink { [weak self, weak store] note in
            guard let store, note.object as? GUIStore === store else { return }
            self?.stop(store: store)
        }
        // Keep source menus independent of progress and rate updates.
        availability = store.$state.map(\.pollActive).removeDuplicates().sink { [weak self] in
            self?.available = $0
        }
        let directory = cache
        cacheReady = Task { [weak store] in
            // Both native appear handlers run before this task. If startup
            // was incomplete we have no reliable list and skip housekeeping.
            guard !Task.isCancelled, let store, SwellStoreLifetime.active(store) else { return }
            let keys = store.state.sourceCacheKeys
            guard !keys.isEmpty else { return }
            store.state.sourceCacheKeys = ""
            let job = Task.detached(priority: .utility) {
                SourceScan.trimCache(directory, protecting: keys, now: Date())
            }
            await withTaskCancellationHandler {
                await job.value
            } onCancel: { job.cancel() }
        }
        for source in sources { schedule(source) }
    }

    func stop(store: GUIStore) {
        guard self.store === store else { return }
        retireJobs()
    }

    private func retireJobs() {
        store = nil
        closing = nil
        availability = nil
        available = false
        cacheReady?.cancel()
        cacheReady = nil
        for job in jobs.values { job.cancel() }
        jobs.removeAll()
        checking.removeAll()
        snapshots.removeAll()
        watchedFolders.removeAll()
    }

    func problem(for source: TorrentSource) -> String? {
        if let message = source.problem { return message }
        let unchanged = sources.first(where: { $0.id == source.id })?.sameRule(as: source) == true
        if let duplicate = sources.first(where: {
            $0.id != source.id && (!unchanged || (source.enabled && $0.enabled)) && $0.sameRule(as: source)
        }) {
            return "“\(duplicate.title)” already checks this source with these filters."
        }
        return nil
    }

    func save(_ entry: TorrentSource) {
        let source = entry.cleaned
        guard problem(for: source) == nil else { return }
        if let index = sources.firstIndex(where: { $0.id == source.id }) {
            let previous = sources[index]
            if !previous.sameLocation(as: source) {
                clearHistory(source.id)
            } else if previous.include != source.include || previous.exclude != source.exclude {
                // Check the whole feed when the filters change, keeping deduplication.
                histories[source.id]?.cursor = nil
                histories[source.id]?.etag = nil
                histories[source.id]?.modified = nil
                persistHistory(source.id)
            }
            sources[index] = source
        } else {
            sources.append(source)
        }
        defaults?.set(try? JSONEncoder().encode(sources), forKey: Self.key)
        schedule(source)
    }

    func remove(_ id: UUID) {
        stop(id)
        sources.removeAll { $0.id == id }
        clearHistory(id)
        defaults?.set(try? JSONEncoder().encode(sources), forKey: Self.key)
    }

    func canCheckNow(_ source: TorrentSource) -> Bool {
        source.enabled && available && !checking.contains(source.id) && checking.count < Self.concurrentChecks
    }

    func checkNow(_ id: UUID) {
        guard let source = sources.first(where: { $0.id == id }), canCheckNow(source) else { return }
        schedule(source)
    }

    private func clearHistory(_ id: UUID) {
        snapshots[id] = nil
        histories[id] = nil
        health[id] = nil
        let key = Self.key + "." + id.uuidString
        defaults?.removeObject(forKey: key)
        defaults?.removeObject(forKey: key + ".health")
    }

    private func persistHistory(_ id: UUID) {
        let key = Self.key + "." + id.uuidString
        if let history = histories[id] { defaults?.set(try? JSONEncoder().encode(history), forKey: key) }
    }

    private func stop(_ id: UUID) {
        jobs.removeValue(forKey: id)?.cancel()
        checking.remove(id)
        watchedFolders[id] = nil
    }

    // Resolve links and case on the worker, then compare the results here.
    // Resolving every other source during each scan would make a slow mount
    // delay independent watchers. The first matching configured rule wins.
    func claimWatch(_ result: SourceScan, for source: TorrentSource) throws {
        guard let folder = result.watchedFolder else { return }
        watchedFolders[source.id] = folder
        if let prior = sources.prefix(while: { $0.id != source.id }).first(where: {
            watchedFolders[$0.id] == folder && $0.sameFilters(as: source)
        }) {
            throw SourceProblem("“\(prior.title)” already watches this folder with these filters.")
        }
    }

    private func schedule(_ source: TorrentSource) {
        stop(source.id)
        guard source.enabled, let store, SwellStoreLifetime.active(store) else { return }
        jobs[source.id] = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.check(source) else { return }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    private func submit(_ files: [SourceScan.Download], from source: TorrentSource,
                        store: GUIStore) async throws -> [String] {
        guard !files.isEmpty else { return [] }
        try Task.checkCancellation()
        guard self.store === store, SwellStoreLifetime.active(store) else { throw CancellationError() }
        guard store.state.pollActive else {
            throw SourceProblem("The transfer service is unavailable. Imports will be retried.")
        }
        // An empty folder resolves to the saved default in the bridge.
        // The Swift field may contain a partially edited Settings draft.
        var addresses = try JSONEncoder().encode(files.map(\.address))
        if files.contains(where: { !$0.address.lowercased().hasPrefix("magnet:") }) {
            // Validate local copies in the engine before adding anything or
            // remembering a feed GUID. With separate tokens, concurrent scans
            // may finish in any order. Stopping a source cancels admission.
            let token = UUID().uuidString
            store.send(.validateImports(sources: String(decoding: addresses, as: UTF8.self), token: token))
            store.state.importSources = ""
            store.state.importPolicy = ""
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while !SourceReceipt.checked(token, in: store.state.checkedImports) {
                guard store.state.pollActive, ContinuousClock.now < deadline else {
                    throw SourceProblem("The file check timed out. Imports will be retried.")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            try Task.checkCancellation()
            addresses = try JSONEncoder().encode(["token": token])
        }
        guard self.store === store, SwellStoreLifetime.active(store) else { throw CancellationError() }
        store.state.importResult = ""
        store.send(.importTransfers(sources: String(decoding: addresses, as: UTF8.self),
                                    folder: source.destination, policy: source.policy))
        store.state.importSources = ""
        store.state.importFolder = ""
        store.state.importPolicy = ""
        let receipt = try SourceReceipt(store.state.importResult, count: files.count)
        // Never block the main actor on storage. A failed or interrupted save
        // leaves this batch eligible for a retry, including in the next session.
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while store.state.pollActive && ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let outcomes = receipt.results(savedThrough: store.state.importSavedRevision) {
                return outcomes
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw SourceProblem("The library has not saved these imports. They will be retried.")
    }

    private func check(_ source: TorrentSource) async -> Int? {
        guard let store else { return nil }
        await cacheReady?.value
        guard !Task.isCancelled, self.store === store, SwellStoreLifetime.active(store) else { return nil }
        guard store.state.pollActive else { return 2 }
        guard checking.count < Self.concurrentChecks else { return 1 }
        let id = source.id
        checking.insert(id)
        var summary = health[id] ?? Health()
        let interval = source.kind == .feed ? source.minutes * 60 : 15
        var delay = interval
        do {
            let history = histories[id] ?? SourceHistory()
            let prior = snapshots[id] ?? [:]
            let cache = self.cache
            let transfers = source.kind == .folder ? store.state.torrents : []
            let task = Task.detached(priority: .utility) {
                try await SourceScan.scan(source, history: history, previous: prior, cache: cache, transfers: transfers)
            }
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            try claimWatch(result, for: source)
            snapshots[id] = result.watchStamps
            var known = result.previouslyImported
            var accepted = 0
            var problem = result.issue
            let outcomes = try await submit(result.downloads, from: source, store: store)
            try Task.checkCancellation()
            for (file, response) in zip(result.downloads, outcomes) {
                switch response {
                case "accepted": accepted += 1
                case "duplicate": break
                default:
                    problem = response.isEmpty ? "The transfer service did not confirm the import." : response
                    continue
                }
                known.insert(file.identity)
                if let content = file.content { known.insert(content) }
            }
            var next = history
            next.record(known)
            next.cursor = result.cursor
            if problem == nil && !result.remaining {
                next.etag = result.etag
                next.modified = result.modified
            } else {
                // A failed entry or an unfinished batch must not be hidden by a 304.
                next.etag = nil
                next.modified = nil
            }
            if next != history {
                histories[id] = next
                persistHistory(id)
            }
            summary.total += accepted
            summary.problem = problem
            if result.settling {
                summary.message = "Waiting for files to finish copying"
                delay = 3
            } else if result.remaining {
                summary.message = "More matches queued"
                delay = problem == nil ? 15 : min(60, interval)
            } else {
                summary.message = accepted == 0 ? "Up to date" : "\(accepted) submitted"
            }
        } catch {
            guard !Task.isCancelled else { return nil }
            summary.problem = error.localizedDescription
            summary.message = ""
        }
        checking.remove(id)
        summary.checked = Date()
        health[id] = summary
        let key = Self.key + "." + id.uuidString + ".health"
        defaults?.set(try? JSONEncoder().encode(summary), forKey: key)
        return delay
    }
}

struct TorrentSourcesButton: View {
    let store: GUIStore
    @SourceState private var show = false

    var body: some View {
        Button {
            TorrentSources.shared.start(store: store)
            show = true
        } label: {
            Label("Feeds and Watch Folders…", systemImage: "tray.and.arrow.down")
        }
        .help("Manage automatic torrent imports")
        .sheet(isPresented: $show) {
            SourceManager(service: TorrentSources.shared, defaultFolder: store.state.downloadDir)
                .neutralInitialFocus()
        }
    }
}

private struct SourceManager: View {
    @ObservedObject var service: TorrentSources
    let defaultFolder: String
    @Environment(\.dismiss) private var dismiss
    @SourceState private var draft: TorrentSource?
    @SourceState private var pendingRemoval: TorrentSource?
    @StateObject private var panels = TorrentPanels()

    var body: some View {
        Group {
            if let draft {
                SourceEditor(source: draft, service: service, defaultFolder: defaultFolder,
                             existing: service.sources.contains { $0.id == draft.id }) { result in
                    if let result { service.save(result) }
                    self.draft = nil
                }
                .id(draft.id)
            } else {
                sources
            }
        }
        .padding(20)
        .frame(width: 640, height: draft == nil ? 432 : 496, alignment: .topLeading)
        .background(TorrentPanelAnchor(panels: panels).frame(width: 0, height: 0))
        .environmentObject(panels)
        .alert("Remove this source?", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval) { source in
                Button("Remove", role: .destructive) { service.remove(source.id) }
                Button("Cancel", role: .cancel) {}
            } message: { source in
                Text("“\(source.title)” will stop importing. Existing transfers and files will stay in place.")
            }
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Feeds and Watch Folders").font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Enabled sources import matching torrents. New transfers start paused by default.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if service.sources.isEmpty {
                ContentUnavailableView("No Automatic Imports", systemImage: "tray.and.arrow.down",
                    description: Text("Add an HTTPS feed or choose a folder containing .torrent files."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(service.sources) { source in row(source) }
                    .listStyle(.bordered)
                    .accessibilityLabel("Automatic import sources")
            }
            Divider()
            HStack {
                Button("Add Source…", systemImage: "plus") { draft = TorrentSource() }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .onExitCommand { dismiss() }
    }

    private func row(_ source: TorrentSource) -> some View {
        let health = service.health[source.id]
        let busy = service.checking.contains(source.id)
        var proposed = source
        proposed.enabled = true
        let conflict = source.enabled ? nil : service.problem(for: proposed)
        return HStack(spacing: 12) {
            Image(systemName: source.kind == .feed ? "dot.radiowaves.left.and.right" : "folder")
                .font(.title2).foregroundStyle(source.enabled ? Color.accentColor : Color.secondary)
                .frame(width: 26).accessibilityLabel(source.kind.rawValue)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(verbatim: source.title).font(.body.weight(.medium))
                        .lineLimit(1).truncationMode(.middle).help(source.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(source.paused ? "Starts paused" : "Starts automatically")
                        .foregroundStyle(.secondary).font(.callout).fixedSize()
                }
                if let conflict {
                    TorrentDiscoveryIssue(message: conflict)
                } else if !source.enabled {
                    Text("Disabled").foregroundStyle(.secondary)
                } else if !service.available {
                    Text("Waiting for the transfer service").foregroundStyle(.secondary)
                } else if busy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Checking…")
                    }
                } else if let problem = health?.problem {
                    TorrentDiscoveryIssue(message: problem)
                } else {
                    Text(health?.message ?? "Waiting for first check")
                }
                if let health, let checked = health.checked {
                    Text("Checked \(checked.formatted(date: .abbreviated, time: .shortened)) · \(health.total.formatted()) submitted in total")
                        .foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .font(.callout)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            Toggle("Enable \(source.title)", isOn: Binding(get: { source.enabled }, set: { enabled in
                var edited = source
                edited.enabled = enabled
                service.save(edited)
            }))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(conflict != nil)
            .help(conflict ?? (source.enabled ? "Disable " : "Enable ") + source.title)
            Button("Edit…") { draft = source }
                .buttonStyle(.bordered)
                .accessibilityLabel("Edit \(source.title)")
            Menu {
                Button("Check Now", systemImage: "arrow.clockwise") { service.checkNow(source.id) }
                    .disabled(!service.canCheckNow(source))
                Divider()
                Button("Remove…", systemImage: "trash", role: .destructive) { pendingRemoval = source }
            } label: {
                Label("Actions for \(source.title)", systemImage: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).labelStyle(.iconOnly)
            .fixedSize()
            .help("Actions for \(source.title)")
        }
        .padding(.vertical, 8)
    }
}

private struct SourceEditor: View {
    @SourceState private var draft: TorrentSource
    @ObservedObject var service: TorrentSources
    let defaultFolder: String
    let existing: Bool
    let done: (TorrentSource?) -> Void
    @EnvironmentObject private var panels: TorrentPanels

    init(source: TorrentSource, service: TorrentSources, defaultFolder: String, existing: Bool,
         done: @escaping (TorrentSource?) -> Void) {
        _draft = SourceState(initialValue: source)
        self.service = service
        self.defaultFolder = defaultFolder
        self.existing = existing
        self.done = done
    }

    @SourceState private var alternateLocation = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        let problem = service.problem(for: draft.cleaned)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(existing ? "Edit Source" : "Add Source")
                    .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Toggle("Enabled", isOn: $draft.enabled).toggleStyle(.switch)
            }
            ScrollView {
                Form {
                    sourceFields
                    Divider()
                    TextField("Include", text: $draft.include, prompt: Text("Any phrase, or leave empty for all"))
                    TextField("Exclude", text: $draft.exclude, prompt: Text("Skip titles containing any phrase"))
                    guidance("Separate phrases with commas. Exclusions take precedence. Matching ignores case and accents.")
                    Divider()
                    TextField("Tags", text: $draft.tags, prompt: Text("Optional, comma-separated"))
                    folderField("Download to", prompt: "Default · \(defaultFolder)", path: $draft.destination)
                    Toggle("Start new transfers paused", isOn: $draft.paused).toggleStyle(.checkbox)
                }
                .formStyle(.columns)
                .textFieldStyle(.roundedBorder)
                .padding(4)
            }
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            HStack(spacing: 10) {
                if let problem, !draft.location.isEmpty {
                    TorrentDiscoveryIssue(message: problem)
                }
                Spacer(minLength: 4)
                Button("Cancel") { done(nil) }.keyboardShortcut(.cancelAction)
                Button(existing ? "Save" : "Add Source") { done(draft) }
                    .keyboardShortcut(.defaultAction).disabled(problem != nil)
            }
        }
        .onAppear { nameFocused = true }
    }

    @ViewBuilder private var sourceFields: some View {
        Picker("Type", selection: $draft.kind) {
            ForEach(TorrentSource.Kind.allCases, id: \.self) { kind in
                Text(kind.rawValue).tag(kind)
            }
        }
        .pickerStyle(.segmented).fixedSize()
        .onChange(of: draft.kind) { _, _ in
            // Switching back restores the unsaved address for that type.
            let previous = draft.location
            draft.location = alternateLocation
            alternateLocation = previous
        }
        TextField("Name", text: $draft.name, prompt: Text("Optional")).focused($nameFocused)
        if draft.kind == .feed {
            TextField("Feed URL", text: $draft.location, prompt: Text("https://example.org/feed.xml"))
                .autocorrectionDisabled()
            Picker("Check every", selection: $draft.minutes) {
                ForEach([5, 15, 30, 60], id: \.self) { minutes in
                    Text("\(minutes) minutes").tag(minutes)
                }
            }.fixedSize()
            guidance("Enabling this feed fetches matching torrent files and imports magnet links from current and future entries.")
        } else {
            folderField("Watch folder", prompt: "Folder containing .torrent files", path: $draft.location)
            guidance("Checks the top level every 15 seconds. Transfer payloads are excluded. Imported files stay in place.")
        }
    }

    private func guidance(_ text: String) -> some View {
        // Keep long descriptions from expanding the form's value column.
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 460, alignment: .leading)
    }

    private func folderField(_ label: String, prompt: String, path: Binding<String>) -> some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                TextField(label, text: path, prompt: Text(prompt))
                    .labelsHidden().autocorrectionDisabled()
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = false
                    panel.canCreateDirectories = true
                    panel.prompt = "Choose"
                    panels.present(panel) { url in path.wrappedValue = url.path }
                }
                .fixedSize()
                .accessibilityLabel(label == "Watch folder" ? "Choose watch folder" : "Choose download folder")
            }
        }
    }
}
