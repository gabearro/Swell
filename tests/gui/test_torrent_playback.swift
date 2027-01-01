import Foundation

@MainActor
private final class PreviewFixture: PreviewSink {
    var isCancelled = false
    var bytes = Data()
    var finished = false
    var error: Error?

    func deliver(_ bytes: Data) {
        precondition(!isCancelled && !finished)
        self.bytes.append(bytes)
    }

    func finish(_ error: Error?) {
        precondition(!isCancelled && !finished)
        self.error = error
        finished = true
    }
}

extension TorrentLibraryTests {
    private static func testVideoResource(_ media: VerifiedMedia) {
        let resource = VideoResource(port: 54321, media: media)
        let url = resource.url
        let size = media.size
        precondition(url.host == "127.0.0.1" && url.port == 54321 && !url.absoluteString.contains("private"))
        precondition(url != VideoResource(port: 54321, media: media).url)
        func check(method: String = "GET", path: String? = nil, host: String = "127.0.0.1:54321",
                   headers: String = "", _ status: Int, _ body: Range<Int>?) -> String {
            let request = "\(method) \(path ?? url.path) HTTP/1.1\r\nHost: \(host)\(headers)"
            let response = resource.response(to: Data(request.utf8))
            let header = String(decoding: response.header, as: UTF8.self)
            precondition(header.hasPrefix("HTTP/1.1 \(status) ") && response.body == body)
            precondition(header.contains("Cache-Control: no-store") && header.hasSuffix("\r\n\r\n"))
            return header
        }
        let meta = check(method: "HEAD", 200, nil)
        precondition(meta.contains("Content-Length: \(size)\r\n") && meta.contains("Accept-Ranges: bytes"))
        _ = check(200, 0..<size)
        let beginning = check(headers: "\r\nRange: bytes=0-1", 206, 0..<2)
        precondition(beginning.contains("Content-Length: 2\r\n") && beginning.contains("Content-Range: bytes 0-1/\(size)"))
        _ = check(headers: "\r\nRange: bytes=524-", 206, 524..<size)
        _ = check(headers: "\r\nrange: bytes=-16", 206, size-16..<size)
        _ = check(headers: "\r\nRange: bytes=1-\(Int.max)", 206, 1..<size)
        for value in ["bytes=-0", "bytes=-", "bytes=8-5", "bytes=\(size)-", "bytes=+1-3",
                      "bytes=0-1,4-5", "bytes=9223372036854775808-", "items=0-1"] {
            let failed = check(headers: "\r\nRange: \(value)", 416, nil)
            precondition(failed.contains("Content-Range: bytes */\(size)\r\n"))
        }
        _ = check(method: "POST", 404, nil)
        _ = check(path: "/api/v1/transfers", 404, nil)
        _ = check(path: url.path + "?x", 404, nil)
        _ = check(host: "example.com", 404, nil)
        for field in ["Origin: https://example.com", "Referer: http://127.0.0.1:54322/",
                      "Host: duplicate", "Content-Length: 1", "Transfer-Encoding: chunked",
                      "Range: bytes=0-\r\nrange: bytes=1-", "Sec-Fetch-Site: cross-site"] {
            _ = check(headers: "\r\n\(field)", 404, nil)
        }
        print("PASS: system video resource supports seeking and only serves one local playback URL")
    }

    @MainActor private static func testMovieHeaders() async throws {
        func box(_ type: String, _ bytes: Data) -> Data {
            var size = UInt32(bytes.count + 8).bigEndian
            return withUnsafeBytes(of: &size) { Data($0) } + Data(type.utf8) + bytes
        }
        var header = Data([1]) + Data(repeating: 0, count: 21) + Data([3])
        for type: UInt8 in [32, 33, 34] {
            header += Data([type, 0, 1, 0, 3, type << 1, 1, 42])
        }
        precondition(MP4VideoCompatibility.hasParameterSets(header))
        for length in 0..<header.count {
            precondition(!MP4VideoCompatibility.hasParameterSets(header.prefix(length)))
        }
        var missingPPS = header
        missingPPS[22] = 2
        missingPPS.removeLast(8)
        precondition(!MP4VideoCompatibility.hasParameterSets(missingPPS))
        func movie(_ config: Data) -> Data {
            let entry = box("hev1", Data(repeating: 0, count: 78) + box("hvcC", config))
            let table = box("stsd", Data([0, 0, 0, 0, 0, 0, 0, 1]) + entry)
            return ["stbl", "minf", "mdia", "trak", "moov"].reduce(table) { box($1, $0) }
        }
        // A byte search would corrupt this identical sample description in mdat.
        let payload = box("mdat", movie(header))
        let movieData = payload + movie(header)
        let scanner = MP4VideoCompatibility { range in
            precondition(range.lowerBound >= payload.count || range.upperBound <= 8)
            return movieData[range]
        }
        let entries = try await scanner.videoEntryOffsets(size: movieData.count)
        precondition(entries == [payload.count + 5 * 8 + 16 + 4])
        for split in entries[0]...entries[0]+4 {
            let first = try MP4VideoCompatibility.adapt(movieData.prefix(split), at: 0, offsets: entries)
            let last = try MP4VideoCompatibility.adapt(movieData.dropFirst(split), at: split, offsets: entries)
            var expected = movieData
            expected.replaceSubrange(entries[0]..<entries[0]+4, with: "hvc1".utf8)
            precondition(first + last == expected)
        }
        for data in [movie(missingPPS), Data(movieData.dropLast()), box("free", movie(header)),
                     Data([0,0,0,1]) + Data("moov".utf8) + Data(repeating: 255, count: 8)] {
            let invalid = MP4VideoCompatibility { data[$0] }
            let offsets = try await invalid.videoEntryOffsets(size: data.count)
            precondition(offsets.isEmpty)
        }
        print("PASS: HEVC fallback reads the sample table only and changes one verified tag even across split reads")
    }

    /// Simulate concurrent AVKit ranges and the generated bridge's single
    /// result slot. No player, app window, file reads or real clocks needed.
    @MainActor static func testPlayback() throws {
        var file = TorrentFile(index: 8, path: "a/private clip.MP4", size: 131_075, priority: "normal")
        var row = Torrent(id: 21, state: "downloading", totalSize: file.size, pieceCount: 6)
        let media = VerifiedMedia(id: row.id, file: file)!
        testVideoResource(media)
        precondition(media.url.scheme == "cps-verified" && !media.url.absoluteString.contains("private"))
        precondition(media.title == "private clip.MP4" && VerifiedMedia.canPlay(row, file))
        var state = GUIState()
        state.selectedTorrentId = row.id
        state.torrents = [Torrent(id: 1), row]
        state.files = Array(repeating: TorrentFile(), count: file.index) + [file]
        var owner = -1
        precondition(media.unavailableReason(in: state, row: &owner) == nil && owner == 1)
        state.torrents.removeFirst()
        precondition(media.unavailableReason(in: state, row: &owner) == nil && owner == 0)
        for inactive in ["queued", "waiting", "checking", "moving", "paused", "error", "idle"] {
            state.torrents[0].state = inactive
            precondition(media.unavailableReason(in: state, row: &owner) != nil)
        }
        state.torrents[0].state = "seeding"
        state.files[file.index].priority = "skip"
        precondition(media.unavailableReason(in: state, row: &owner) != nil)
        state.files[file.index].priority = "normal"
        precondition(media.unavailableReason(in: state, row: &owner) == nil)
        state.files[file.index].path = "other/private clip.MP4"
        precondition(media.unavailableReason(in: state, row: &owner) != nil)
        state.files[file.index] = file
        state.selectedTorrentId = 99
        precondition(media.unavailableReason(in: state, row: &owner) != nil)
        let stale = TorrentPlayback(media: media) { _ in preconditionFailure("An unopened preview sent a request") }
        stale.open(in: GUIStore(initial: state))
        precondition(stale.problem != nil && stale.player == nil)
        stale.close()
        file.priority = "skip"
        precondition(!VerifiedMedia.canPlay(row, file))
        file.priority = "normal"
        row.state = "paused"
        precondition(!VerifiedMedia.canPlay(row, file))
        file.progress = 1
        precondition(VerifiedMedia.canPlay(row, file))
        row.pendingAction = "removing"
        precondition(!VerifiedMedia.canPlay(row, file))
        row.pendingAction = ""
        file.priority = "skip"
        precondition(!VerifiedMedia.canPlay(row, file))
        file.priority = "normal"
        for ext in ["mp4", "mov", "m4v", "mp3", "m4a", "aac", "wav", "aiff", "aif", "caf", "flac",
                    "ts", "mts", "m2ts", "M2TS"] {
            file.path = "clip." + ext
            precondition(VerifiedMedia.canPlay(row, file), ext)
        }
        precondition(media.movie && media.contentType == "public.mpeg-4")
        for path in ["playlist.m3u8", "file.m3u", "data.torrent", "movie.mpd", "no-extension", "private.m4p"] {
            file.path = path
            precondition(VerifiedMedia(id: row.id, file: file) == nil)
        }
        file.path = "track.mp3"
        precondition(!VerifiedMedia(id: row.id, file: file)!.movie)
        var checked = false
        Task { @MainActor in
            try! await testMovieHeaders()
            checked = true
        }
        let deadline = Date().addingTimeInterval(10)
        while !checked && Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: deadline)
        }
        precondition(checked)
        file.size = .infinity
        precondition(VerifiedMedia(id: row.id, file: file) == nil)

        precondition(media.range(start: -1, current: 0, length: 1, toEnd: false) == nil)
        precondition(media.range(start: 4, current: 7, length: 10, toEnd: false) == 7..<14)
        precondition(media.range(start: 7, current: 0, length: Int.max, toEnd: false) == 7..<media.size)
        precondition(media.range(start: 4, current: 5, length: 0, toEnd: true) == 5..<media.size)
        precondition(media.range(start: 4, current: 12, length: 3, toEnd: false) == nil)
        precondition(media.range(start: Int64(media.size), current: 0, length: 2, toEnd: false)?.isEmpty == true)

        var reads: [PreviewRead] = []
        var clock = 0.0
        let loader = TorrentPlayback(media: media, now: { clock }) { reads.append($0) }
        let first = PreviewFixture()
        let tail = PreviewFixture()
        loader.enqueue(first, range: 0..<media.size)
        loader.enqueue(tail, range: media.size - 2..<media.size)
        precondition(reads.count == 1 && reads[0].length == 65_536 && reads[0].offset == 0)
        guard case let .readPreview(payload) = reads[0].action else { preconditionFailure() }
        let request = try JSONDecoder().decode(PreviewRead.self, from: Data(payload.utf8))
        precondition(request.id == 21 && request.file == 8 && request == reads[0])

        loader.receive("{\"token\":\(request.token + 1),\"data\":\"YQ==\"}")
        precondition(first.bytes.isEmpty && reads.count == 1)
        loader.receive("{\"token\":\(request.token),\"waiting\":true}")
        precondition(loader.waiting && reads.count == 2 && reads[1].offset == media.size - 2)
        func binary(_ token: Int, _ bytes: [UInt8]) -> Data {
            withUnsafeBytes(of: UInt64(token).littleEndian) { Data($0) } + Data(bytes)
        }
        do {
            // Media probes may fetch the tail even when sequential playback
            // starts at zero. Delay AVPlayer until both ends are verified.
            precondition(media.startupRanges == [0..<media.size])
            var large = state.files[media.file]
            large.size = 196_609
            let overlap = VerifiedMedia(id: row.id, file: large)!
            precondition(overlap.startupRanges == [0..<196_608, 196_608..<196_609])
            large.size = 1_048_576
            let preview = VerifiedMedia(id: row.id, file: large)!
            precondition(preview.startupRanges == [0..<196_608, 983_040..<1_048_576])
            var partial = state
            partial.torrents[0].state = "downloading"
            partial.torrents[0].totalSize = large.size
            partial.selectedTorrentId = row.id
            partial.files[media.file] = large
            let store = GUIStore(initial: partial)
            var probes: [PreviewRead] = []
            var time = 0.0
            let opening = TorrentPlayback(media: preview, now: { time }) { probes.append($0) }
            opening.open(in: store)
            precondition(opening.preparing && probes.count == 1 && opening.player == nil)
            for i in 0..<3 {
                precondition(probes[i].offset == i * 65_536 && probes[i].length == 65_536)
                opening.receive(binary(probes[i].token, Array(repeating: 0, count: 65_536)))
            }
            precondition(probes.count == 4 && probes[3].offset == 983_040)
            opening.receive("{\"token\":\(probes[3].token),\"waiting\":true}")
            time += 12
            opening.pump()
            precondition(probes.count == 5 && probes[4].offset == probes[3].offset)
            precondition(opening.preparing && opening.waiting && opening.player == nil)
            precondition(opening.buffering && opening.statusText.contains("Waiting"))
            opening.close()
            opening.receive(binary(probes[4].token, Array(repeating: 0, count: 65_536)))
            precondition(probes.count == 6 && probes.last?.length == 0)
            precondition(!opening.preparing && !opening.waiting && opening.player == nil)
            precondition(!opening.buffering && !opening.statusText.contains("Waiting"))
        }
        loader.receive(Data([1, 2]))
        loader.receive(binary(request.token, [9]))
        precondition(tail.bytes.isEmpty)
        loader.receive(binary(reads[1].token, [1, 2]))
        precondition(tail.bytes == Data([1, 2]) && tail.finished && tail.error == nil)
        precondition(first.bytes.isEmpty && reads.count == 2)
        clock += 0.5
        loader.pump()
        precondition(reads.count == 3 && reads[2].offset == 0 && reads[2].token != request.token)
        let chunk = Data(repeating: 3, count: 65_536)
        loader.receive("{\"token\":\(reads[2].token),\"data\":\"\(chunk.base64EncodedString())\"}")
        precondition(first.bytes == chunk && reads[3].offset == chunk.count && !loader.waiting)

        first.isCancelled = true
        loader.cancel(first)
        let seek = PreviewFixture()
        loader.enqueue(seek, range: 832..<835)
        precondition(reads.count == 5 && reads[4].offset == 832)
        loader.receive("{\"token\":\(reads[3].token),\"error\":\"obsolete\"}")
        precondition(loader.problem == nil && reads.count == 5 && reads[4].offset == 832)
        loader.timeout(reads[3].token)
        loader.receive("{\"token\":\(reads[4].token),\"data\":\"AQI=\"}")
        precondition(!seek.finished && reads[5].offset == 834 && reads[5].length == 1)
        loader.receive("{\"token\":\(reads[5].token),\"data\":\"Aw==\"}")
        precondition(seek.finished && seek.bytes == Data([1, 2, 3]) && seek.error == nil)
        loader.close()
        loader.close()
        precondition(reads.count == 7 && reads.last?.length == 0)

        for failure in ["timeout", "waiting", "error", "oversize", "malformed", "closed"] {
            let session = TorrentPlayback(media: media, now: { clock }) { reads.append($0) }
            let sink = PreviewFixture()
            session.enqueue(sink, range: 20..<21)
            let token = reads.last!.token
            switch failure {
            case "timeout": session.timeout(token)
            case "waiting":
                session.receive("{\"token\":\(token),\"waiting\":true}")
                clock += 121
                session.pump()
                session.receive("{\"token\":\(reads.last!.token),\"waiting\":true}")
            case "error": session.receive("{\"token\":\(token),\"error\":\"Stopped\"}")
            case "oversize": session.receive("{\"token\":\(token),\"data\":\"AQI=\"}")
            case "malformed": session.receive("{\"token\":\(token),\"data\":\"!!!!\"}")
            default: session.close()
            }
            session.receive("{\"token\":\(token),\"data\":\"YQ==\"}")
            precondition(sink.finished && sink.bytes.isEmpty && sink.error != nil)
            precondition(reads.last?.length == 0 && (session.problem != nil || failure == "closed"))
        }
        print("PASS: verified media requests, bounded ranges, seeking, waits and cancellation")
    }
}
