import Foundation

private final class SourceFixturePreferences: UserDefaults {
    var records: [String: Data] = [:]
    override func data(forKey key: String) -> Data? { records[key] }
    override func removeObject(forKey key: String) { records[key] = nil }
    override func set(_ value: Any?, forKey key: String) { records[key] = value as? Data }
}

extension TorrentLibraryTests {
    @MainActor static func testTorrentSources() throws {
        try testSearch()
        try testDhtResult()
        precondition(SourceReceipt.checked("A1", in: "A11,A1,B2"))
        precondition(!SourceReceipt.checked("A", in: "A11,A1,B2"))
        precondition(!SourceReceipt.checked("", in: ""))
        let receipt = try SourceReceipt(#"{"outcomes":["accepted","duplicate"],"revision":42}"#, count: 2)
        precondition(receipt.results(savedThrough: 41) == nil)
        precondition(receipt.results(savedThrough: 42) == ["accepted", "duplicate"])
        precondition(receipt.results(savedThrough: 99) == ["accepted", "duplicate"])
        for invalid in ["", "{}", #"{"error":"save failed"}"#, #"{"outcomes":["duplicate"],"revision":0}"#,
                        #"{"outcomes":["accepted"],"revision":0}"#, #"{"outcomes":[],"revision":42}"#] {
            precondition((try? SourceReceipt(invalid, count: 1)) == nil)
        }
        struct Addition: Encodable {
            let previousCount = 1
            let removeFirst = 0
            let items = [Torrent(id: 3, name: "One"), Torrent(id: 5, name: "Two")]
        }
        var state = GUIState()
        state.torrents = [Torrent(id: 2, name: "Existing")]
        let payload = try JSONEncoder().encode(Addition())
        precondition(guiBridgeApplyPatchField(state: &state, fieldId: 1, valueType: 6, payload: payload))
        precondition(!guiBridgeApplyPatchField(state: &state, fieldId: 1, valueType: 6, payload: payload))
        precondition(state.torrents.map(\.id) == [2,3,5])
        try testFeedParsing()
        try testWatchFolder()
        try testImportCache()
        try testTransferExclusions()
        print("PASS: bounded RSS and Atom parsing, source rules, watch stability and import cache")
    }

    private static func testDhtResult() throws {
        let hash = String(repeating: "AB", count: 20)
        let v2 = String(repeating: "cd", count: 32)
        let title = "Spring + Summer &tr=https://bad.invalid/# ? 旅"
        var row: [String: Any] = ["name": title, "size": 1 << 35, "files": 4,
                                  "infoHash": hash, "indexed": 1_798_000_000]
        let packet = try JSONSerialization.data(withJSONObject: [row])
        let rows = try JSONSerialization.jsonObject(with: packet) as! [[String: Any]]
        let hit = DhtSearchHit(rows[0])!
        let parts = URLComponents(url: hit.magnet, resolvingAgainstBaseURL: false)!.queryItems!
        precondition(hit.size == 1 << 35 && hit.files == 4 && hit.name == title)
        precondition(parts == [URLQueryItem(name: "xt", value: "urn:btih:" + hash.lowercased()),
                               URLQueryItem(name: "dn", value: title)])
        row["v2Hash"] = v2
        let hybrid = DhtSearchHit(row)!.magnet.absoluteString
        precondition(hybrid.contains("btih:") && hybrid.contains("btmh:1220" + v2))
        row["infoHash"] = String(v2.prefix(40))
        precondition(!DhtSearchHit(row)!.magnet.absoluteString.contains("btih:"))
        row["infoHash"] = String(hash.prefix(37)) + "&x="
        precondition(DhtSearchHit(row) == nil)
        let progress: [String: Any] = ["enabled": true, "running": true, "nodes": 42,
            "nodes4": 34, "nodes6": 8, "recentContacts": 186, "sampleReplies": 3,
            "sampleFailures": 7, "sampled": 32, "pending": 18, "resolving": 2]
        let data = try JSONSerialization.data(withJSONObject: progress)
        let status = DhtIndexStatus(try JSONSerialization.jsonObject(with: data) as! [String: Any])
        precondition(status.title == "Indexing")
        precondition(status.detail.contains("42 routes") && status.detail.contains("186 contacts in 15 min"))
        precondition(status.nodes4 == 34 && status.nodes6 == 8)
        precondition(status.sampling == "3 of 10" && status.queued == 16 && status.resolving == 2)
        let waiting = DhtIndexStatus(["running": true, "sampleReplies": 0, "sampleFailures": 0])
        precondition(waiting.title == "Connecting to DHT" && waiting.sampling == "Awaiting samples")
        let oldBridge = DhtIndexStatus(["running": true, "nodes": 1, "sampled": 1])
        precondition(oldBridge.detail.contains("1 hash sampled") && oldBridge.sampling == nil)
        let paused = DhtIndexStatus(["enabled": false, "count": 3])
        precondition(paused.title == "Index paused")
        precondition(DhtIndexChange.start.isApplied(to: status) && !DhtIndexChange.pause.isApplied(to: status))
        precondition(!DhtIndexChange.start.isApplied(to: paused) && DhtIndexChange.pause.isApplied(to: paused))
        precondition(!DhtIndexChange.clear.isApplied(to: paused) && DhtIndexChange.clear.isApplied(to: DhtIndexStatus()))
        precondition(DhtIndexChange.clear.rawValue == "index-clear" && DhtIndexChange.clear.retryTitle.hasSuffix("…"))
        print("PASS: DHT routes, contacts, sampling replies and metadata queue have independent counters")
        print("PASS: verified DHT titles, file sizes and exact magnet topics")
    }

    private static func testSearch() throws {
        let rows = [
            Torrent(id: 1, name: "Live map A", infoHash: "ab12", tags: "Inbox"),
            Torrent(id: 2, name: "B live map"),
            Torrent(id: 3, name: "Old live map B"),
            Torrent(id: 4, name: "Live map B extra"),
            Torrent(id: 5, name: "Live map B"),
            Torrent(id: 6, name: "Live map B 2")
        ]
        let ranked = TorrentSearch.inLibrary(rows, query: "live  map B")
        precondition(ranked.compactMap(\.libraryID) == [5, 4, 6, 3, 2, 1])
        precondition(TorrentSearch.inLibrary(rows, query: "inbox").first?.libraryID == 1)
        precondition(TorrentSearch.inLibrary(rows, query: "  ").isEmpty)
        var broad = Array(repeating: Torrent(id: 7, name: "contains AB12"), count: 1001)
        broad.append(rows[0])
        let exact = TorrentSearch.inLibrary(broad, query: "AB12")
        precondition(exact.first?.libraryID == 1 && exact.count == 1000)
        let endpoint = try TorrentSearch.providerURL("https://example.invalid/search?q={query}&format=rss",
                                                    query: "Linux & tools/été +#")
        precondition(endpoint.absoluteString == "https://example.invalid/search?q=Linux%20%26%20tools%2F%C3%A9t%C3%A9%20%2B%23&format=rss")
        for invalid in ["http://example.invalid/rss", "https://{query}.invalid/",
                        "https://example.invalid/q={query}", "https://example.invalid/?q={query}&next={query}"] {
            precondition((try? TorrentSearch.providerURL(invalid, query: "test")) == nil)
        }
        let magnet = "magnet:?xt=urn:btih:" + String(repeating: "1", count: 40)
        let rss = """
          <rss version="2.0" xmlns:torznab="https://example.invalid/torznab"><channel>
            <item><title>Linux ARM64</title><torznab:attr name="seeders" value="55"/>
             <torznab:attr name="magneturl" value="\(magnet)"/><size>23456</size></item>
            <item><title>BSD</title><enclosure url="file.torrent" length="1234"/></item>
          </channel></rss>
          """
        let parsed = try TorrentSearch.results(Data(rss.utf8), base: endpoint, localTerm: nil)
        precondition(parsed.count == 2 && parsed.first?.item?.seeders == 55 && parsed.first?.item?.magnet == true)
        precondition(parsed.first?.item?.size == 23456 && parsed.last?.item?.seeders == nil)
        let filtered = try TorrentSearch.results(Data(rss.utf8), base: endpoint, localTerm: "arm linux")
        precondition(filtered.count == 1 && filtered.first?.title == "Linux ARM64")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Linux ARM64.torrent")
        try Data().write(to: file)
        try Data().write(to: root.appendingPathComponent("Linux ARM64.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Linux alias.torrent"),
                                                  withDestinationURL: file)
        let folder = try TorrentSearch.inFolder(root, query: "linux")
        precondition(folder.count == 1 && folder.first?.file?.lastPathComponent == file.lastPathComponent)
        print("PASS: explicit torrent search, provider encoding, metadata, filtering and local files")
    }

    private static func testImportCache() throws {
        let files = FileManager.default
        let parent = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = parent.appendingPathComponent("Sources", isDirectory: true)
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: parent) }
        try Data().write(to: parent.appendingPathComponent("session.json"))
        var scan = SourceScan(history: SourceHistory())
        for i in 0..<4 {
            try scan.prepare(Data("d4:infod4:name1:\(i)ee".utf8), identity: "\(i)", cache: cache)
        }
        let copies = scan.downloads.map { URL(fileURLWithPath: $0.address) }
        let keep = String(decoding: try JSONEncoder().encode([copies[0].lastPathComponent]), as: UTF8.self)
        try Data("changed".utf8).write(to: copies[2])
        try files.linkItem(at: copies[3], to: parent.appendingPathComponent("external.torrent"))
        try files.createSymbolicLink(at: cache.appendingPathComponent(String(repeating: "a", count: 64) + ".torrent"),
                                     withDestinationURL: copies[1])
        let future = Date().addingTimeInterval(31 * 86_400)
        var recycled: [String] = []
        func trim(_ keys: String, _ date: Date) {
            SourceScan.trimCache(cache, protecting: keys, now: date) { recycled.append($0.resolvingSymlinksInPath().path) }
        }
        trim(keep, Date())
        trim("", future)
        trim("invalid", future)
        precondition(recycled.isEmpty)
        trim(keep, future)
        precondition(recycled == [copies[1].resolvingSymlinksInPath().path])
        try Data().write(to: parent.appendingPathComponent("session.json.unreadable-1"))
        trim("[]", future)
        precondition(recycled.count == 1)
    }

    private static func testFeedParsing() throws {
        let base = URL(string: "https://example.invalid/feeds/list.xml")!
        let magnet = "magnet:?xt=urn:btih:" + String(repeating: "a", count: 40)
        let rss = """
            <rss version="2.0"><channel>
              <item><title><![CDATA[Linux & Tools]]></title>
                <enclosure url="https://cdn.invalid/file.torrent"/>
                <link>\(magnet)&amp;dn=Linux</link></item>
              <item><link>\(magnet)&amp;dn=Other</link></item>
              <item><title>Installer</title><guid>stable</guid>
                <enclosure url="/download?id=42" type="application/x-bittorrent"/></item>
              <item><link>http://example.invalid/insecure.torrent</link></item>
              <item><link>file:///tmp/local.torrent</link></item>
              <item><link>https://example.invalid/article.html</link></item>
              <item><link>magnet:?xt=urn:btih:bad</link></item>
            </channel></rss>
            """
        let entries = try TorrentFeed.parse(Data(rss.utf8), base: base)
        precondition(entries.count == 2 && entries[0].magnet)
        precondition(entries[0].address == magnet + "&dn=Linux" && entries[0].title == "Linux & Tools")
        precondition(entries[1].address == "https://example.invalid/download?id=42")
        precondition(entries[1].identity == "stable")
        let filtered = try TorrentFeed.parse(Data(rss.utf8), base: base, matches: { $0 == "Other" })
        precondition(filtered.count == 1 && filtered[0].address == magnet + "&dn=Other")
        let atom = """
            <feed xmlns="http://www.w3.org/2005/Atom">
              <entry><title>Café ARM64</title><link rel="enclosure" href="../A.TORRENT?token=123"/></entry>
              <entry><link rel="enclosure" href="https://example.invalid/not-a-torrent.mp3"/></entry>
              <entry><link rel="enclosure" href="magnet:?xt=urn:btmh:1220\(String(repeating: "a", count: 64))"/></entry>
            </feed>
            """
        let atomEntries = try TorrentFeed.parse(Data(atom.utf8), base: base)
        precondition(atomEntries.count == 2 && atomEntries[1].magnet)
        precondition(atomEntries[0].address == "https://example.invalid/A.TORRENT?token=123")
        for bad in ["<html/>", "<rss><item>", "<!DOCTYPE rss><rss/>", "<rss>\0</rss>",
                    "<rss>" + String(repeating: "<child>", count: 49)] {
            precondition((try? TorrentFeed.parse(Data(bad.utf8), base: base)) == nil)
        }
        let huge = Data(repeating: 97, count: TorrentFeed.feedLimit + 1)
        precondition((try? TorrentFeed.parse(huge, base: base)) == nil)
        for bad in ["file:///tmp/feed.xml", "http://example.invalid", "https://name:pass@example.invalid",
                    "https://example.invalid:99999", "https://"] {
            precondition(TorrentFeed.https(bad) == nil)
        }
        var config = TorrentSource(location: base.absoluteString, include: "cafe, Linux",
                                   exclude: "beta, debug", tags: "Linux, ARM64")
        precondition(config.paused && config.cleaned.problem == nil)
        precondition(config.matches(atomEntries[0].title))
        precondition(config.matches("Linux ARM") && !config.matches("Linux DEBUG"))
        precondition(!config.matches("Desktop"))
        var equivalent = TorrentSource(location: "https://EXAMPLE.invalid:443/feeds/list.xml",
                                       include: "linux, café", exclude: "DEBUG, Beta")
        precondition(equivalent.sameRule(as: config))
        equivalent.include = "desktop"
        precondition(!equivalent.sameRule(as: config))
        let policy = try JSONSerialization.jsonObject(with: Data(config.cleaned.policy.utf8)) as? [String: Any]
        precondition((policy?["paused"] as? Bool) == true && policy?["tags"] as? String == "Linux,ARM64")
        let restored = try JSONDecoder().decode(TorrentSource.self, from: JSONEncoder().encode(config))
        precondition(restored == config)
        config.tags = String(repeating: "t", count: 65)
        precondition(config.cleaned.problem != nil)
        config.tags = ""
        config.destination = "../invalid"
        precondition(config.cleaned.problem != nil)
    }

    @MainActor private static func testWatchFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("sources-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("incoming", isDirectory: true)
        let nested = folder.appendingPathComponent("nested")
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let source = TorrentSource(kind: .folder, location: folder.path, exclude: "preview")
        let path = folder.appendingPathComponent("payload.TORRENT")
        let torrent = Data("d4:infod6:lengthi1e4:name1:x12:piece lengthi16384e6:pieces20:01234567890123456789ee".utf8)
        try torrent.prefix(16).write(to: path)
        try torrent.write(to: nested.appendingPathComponent("ignored.torrent"))
        try torrent.write(to: folder.appendingPathComponent("ignored.txt"))
        try torrent.write(to: folder.appendingPathComponent(".hidden.torrent"))
        try torrent.write(to: folder.appendingPathComponent("preview.torrent"))
        try fm.createSymbolicLink(at: folder.appendingPathComponent("link.torrent"), withDestinationURL: path)
        let now = Date()
        var history = SourceHistory()
        func poll(_ prior: SourceScan? = nil, after seconds: Double = 0) throws -> SourceScan {
            var result = SourceScan(history: history)
            try result.watch(source, previous: prior?.watchStamps ?? [:],
                             now: now.addingTimeInterval(seconds), cache: cache)
            return result
        }
        let first = try poll()
        precondition(first.watchStamps.count == 1 && first.settling && first.downloads.isEmpty)
        try torrent.write(to: path, options: .atomic)
        let changed = try poll(first, after: 3)
        precondition(changed.settling && changed.downloads.isEmpty)
        let stable = try poll(changed, after: 6)
        precondition(stable.downloads.count == 1 && stable.issue == nil)
        let file = stable.downloads[0]
        precondition(file.address != path.path && file.address.hasSuffix(".torrent"))
        let cached = try Data(contentsOf: URL(fileURLWithPath: file.address))
        precondition(cached == torrent)
        // Failed imports remain eligible until the engine accepts them.
        let retry = try poll(stable, after: 9)
        precondition(retry.downloads.count == 1)
        history.record([file.identity, file.content!])
        let repeated = try poll(stable, after: 12)
        precondition(repeated.downloads.isEmpty)
        // A restart loses the transient stability timestamps but retains the
        // accepted IDs. A steady file must never become another new import.
        history = try JSONDecoder().decode(SourceHistory.self, from: JSONEncoder().encode(history))
        let relaunched = try poll(after: 15)
        precondition(relaunched.downloads.isEmpty && !relaunched.settling)
        let settled = try poll(relaunched, after: 18)
        precondition(settled.downloads.isEmpty)
        try fm.removeItem(at: path)
        let restored = try JSONDecoder().decode(SourceHistory.self, from: JSONEncoder().encode(history))
        var scan = SourceScan(history: restored)
        try scan.prepare(torrent, identity: "renamed", cache: cache)
        precondition(scan.downloads.isEmpty && scan.previouslyImported.contains("renamed"))
        precondition(fm.fileExists(atPath: file.address))
        precondition((try? scan.prepare(Data("<html>".utf8), identity: "bad", cache: cache)) == nil)
        history.record(Set((0..<4_500).map(String.init)))
        precondition(history.recent.count == 4096)

        // Simulate eight failed imports. Retrying them must not permanently
        // starve other files that arrived in the same scan.
        history = SourceHistory()
        for index in 0..<10 {
            try torrent.write(to: folder.appendingPathComponent("\(index).torrent"))
        }
        let copying = try poll(after: 15)
        let batch = try poll(copying, after: 18)
        precondition(batch.remaining && batch.downloads.count == 8 && batch.cursor != nil)
        history.cursor = batch.cursor
        let continued = try poll(batch, after: 21)
        let tried = (batch.downloads + continued.downloads).map(\.identity)
        precondition(Set(tried).count == 10)

        // No service is attached in a fresh installation. Editing a draft
        // does not launch a watcher or send a request.
        let service = TorrentSources(defaults: nil, cache: cache)
        precondition(service.sources.isEmpty)
        service.save(source)
        precondition(service.sources.count == 1 && service.checking.isEmpty && !service.canCheckNow(source))
        let link = root.appendingPathComponent("alias", isDirectory: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        let aliased = TorrentSource(kind: .folder, location: link.path, exclude: "preview")
        service.save(aliased)
        var aliasScan = SourceScan(history: SourceHistory())
        try aliasScan.watch(aliased, previous: [:], now: now, cache: cache)
        try service.claimWatch(copying, for: source)
        precondition((try? service.claimWatch(aliasScan, for: aliased)) == nil)
        service.remove(aliased.id)
        var duplicate = TorrentSource(kind: .folder, location: folder.path + "/", exclude: "PREVIEW")
        precondition(service.problem(for: duplicate.cleaned) != nil)
        service.save(duplicate)
        precondition(service.sources.count == 1)
        duplicate.include = "different release"
        service.save(duplicate)
        precondition(service.sources.count == 2)
        service.remove(duplicate.id)
        var renamed = source
        renamed.name = "Updated"
        service.save(renamed)
        precondition(service.sources.count == 1 && service.sources[0].title == "Updated")
        service.remove(source.id)
        precondition(service.sources.isEmpty)

        // A paused engine must not offer a manual scan. Only use a local
        // fixture and remove the watcher before yielding the main actor.
        let store = GUIStore()
        store.state.sourceCacheKeys = ""
        store.state.pollActive = false
        service.start(store: store)
        service.save(source)
        precondition(!service.canCheckNow(source))
        store.state.pollActive = true
        precondition(service.canCheckNow(source))
        var off = source
        off.enabled = false
        service.save(off)
        precondition(!service.canCheckNow(off))
        service.remove(off.id)

        // Restoring two older representations of the same location must
        // preserve the second configuration without checking it twice.
        let defaults = SourceFixturePreferences(suiteName: UUID().uuidString)!
        duplicate.location = folder.path + "/."
        duplicate.include = ""
        duplicate.tags = "Alternative"
        defaults.records["CpsTorrent.automaticSources.v1"] = try JSONEncoder().encode([source, duplicate])
        let migrated = TorrentSources(defaults: defaults, cache: cache)
        precondition(migrated.sources.map(\.enabled) == [true, false])
        precondition(migrated.problem(for: duplicate) != nil)
        var disabled = source
        disabled.enabled = false
        migrated.save(disabled)
        precondition(migrated.problem(for: duplicate) == nil)
        migrated.save(duplicate)
        let restarted = TorrentSources(defaults: defaults, cache: cache)
        precondition(restarted.sources.map(\.enabled) == [false, true])
        precondition(restarted.sources[1].tags == "Alternative")
    }

    private static func testTransferExclusions() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("source-recursion-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("incoming", isDirectory: true)
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = TorrentSource(kind: .folder, location: folder.path)
        let raw = Data("d4:infod6:lengthi1e4:name1:x12:piece lengthi16384e6:pieces20:01234567890123456789ee".utf8)
        let output = root.appendingPathComponent("output.torrent")
        try raw.write(to: output)
        try fm.linkItem(at: output, to: folder.appendingPathComponent("renamed.torrent"))
        try raw.write(to: folder.appendingPathComponent("output.torrent"))
        let transfer = Torrent(name: "output.torrent", totalSize: Double(raw.count),
                               pieceCount: 1, downloadDir: root.path)
        let now = Date()
        var first = SourceScan(history: SourceHistory())
        try first.watch(config, previous: [:], now: now, cache: cache, transfers: [transfer])
        precondition(first.previouslyImported.count == 1)
        var history = SourceHistory()
        history.record(first.previouslyImported)
        var later = SourceScan(history: history)
        try later.watch(config, previous: first.watchStamps, now: now.addingTimeInterval(3), cache: cache)
        // The unrelated file of the same name is eligible. The downloaded
        // hard link remains excluded after the transfer leaves the library.
        precondition(later.downloads.count == 1 && later.previouslyImported.count == 1)
        let container = Torrent(name: "incoming", totalSize: 100, pieceCount: 1, downloadDir: root.path)
        var blocked = SourceScan(history: SourceHistory())
        precondition((try? blocked.watch(config, previous: [:], now: now, cache: cache,
                                         transfers: [container])) == nil)
        let selfWatch = TorrentSource(kind: .folder, location: cache.path)
        precondition((try? blocked.watch(selfWatch, previous: [:], now: now, cache: cache)) == nil)
        let alias = root.appendingPathComponent("cacheAlias", isDirectory: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: cache)
        let cacheAlias = TorrentSource(kind: .folder, location: alias.path)
        precondition((try? blocked.watch(cacheAlias, previous: [:], now: now, cache: cache)) == nil)
    }
}
