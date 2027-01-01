// Verify the actual decoder and bridge. readyToPlay and an advancing clock
// alone also pass for a movie with silent or unsupported video.
import AVKit

@main @MainActor
struct PlaybackStoreProbe {
    static func require(_ condition: Bool, _ why: String) {
        guard !condition else { return }
        FileHandle.standardError.write(Data(("Playback failed: " + why + "\n").utf8))
        exit(1)
    }

    static func wait(_ label: String, until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            require(ContinuousClock.now < deadline, label)
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    // Substitute only the Launch Services handoff. The listener, requests,
    // verified reader, file layout, pause and shutdown paths are production.
    static func systemPlayer(_ store: GUIStore, _ phase: String, refuse: Bool = false,
                             probeOnly: Bool = false, quickTime: Bool = false) async throws {
        let state = store.state
        let media = VerifiedMedia(id: state.selectedTorrentId, file: state.files[0])!
        let reader = TorrentPlayback(media: media) { store.send($0.action) }
        let original = try Data(contentsOf: URL(fileURLWithPath: media.title))
        let player = URL(fileURLWithPath: "/Test Movie Player.app")
        var target: URL?
        var resolved = false, dismissed = false
        let app = VideoApplication(resolve: { movie, file in
            require(!resolved && movie.file == media.file && movie.url == media.url, "wrong media")
            require((file == nil) == (phase == "downloading"), "wrong routing for \(phase)")
            resolved = true
            return player
        }, open: { resource, selected in
            require(resolved && target == nil && selected == player, "wrong player")
            target = resource
            if refuse { throw URLError(.unsupportedURL) }
        }, isQuickTime: { _ in quickTime })
        let session = SystemVideoSession(application: app, timeout: .seconds(probeOnly ? 1 : 12))
        defer { session.close() }
        session.open(media, in: store, reader: reader, preference: .system) { dismissed = true }
        await wait("handing off \(phase)") {
            require(reader.problem == nil, reader.problem ?? "")
            return target != nil
        }
        if refuse {
            await wait("fallback player") {
                require(reader.problem == nil, reader.problem ?? "")
                return reader.player?.currentItem?.status == .readyToPlay
            }
            require(!dismissed && session.stage == nil, "failed launch left external player active")
            print("PASS: declined system launch falls back to Swell")
            return
        }
        let url = target!
        require(reader.player == nil, "two players started")
        if quickTime && media.title == "hev1.mp4" {
            require(url.host == "127.0.0.1" && !url.isFileURL, "QuickTime got a sound-only file")
            let asset = AVURLAsset(url: url, options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ])
            let tracks = try await asset.loadTracks(withMediaType: .video)
            require(tracks.count == 1, "QuickTime stream is missing its picture")
            let (formats, canDecode) = try await tracks[0].load(.formatDescriptions, .isDecodable)
            require(canDecode && formats.first?.mediaSubType.rawValue == kCMVideoCodecType_HEVC,
                    "QuickTime stream does not expose a decodable HEVC video")
            let file = URL(fileURLWithPath: "transfers/\(media.title)/\(media.title)")
            require(try Data(contentsOf: file) == original, "compatibility stream changed the file")
            print("PASS: verified QuickTime compatibility stream with an unchanged HEVC file while \(phase)")
            return
        }
        if phase != "downloading" {
            await wait("file handoff") { dismissed }
            let expected = URL(fileURLWithPath: "transfers/\(media.title)/\(media.title)").resolvingSymlinksInPath()
            require(url.isFileURL && url == expected, "wrong completed path \(phase)")
            let bytes = try Data(contentsOf: url)
            require(bytes == original && store.state.torrents[0].state == phase, "file or transfer changed")
            print("PASS: system player opened original file while \(phase)")
            return
        }
        require(url.host == "127.0.0.1" && url.scheme == "http" && !url.absoluteString.contains(media.title),
                "non-local or identifying stream URL")
        // A system player normally covers Swell. Suspending the library
        // must never starve requests for the verified head or tail.
        store.libraryWindow.setCovered(true, in: store)
        defer { store.libraryWindow.setCovered(false, in: store) }
        require(store.libraryWindow.covered, "library did not suspend")
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        let (empty, header) = try await client.data(for: request)
        require(empty.isEmpty && header.expectedContentLength == media.size, "HEAD")
        request.httpMethod = "GET"
        for range in [0..<2, (media.size - 32)..<media.size, 27..<131_099] {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
            let (bytes, response) = try await client.data(for: request)
            require((response as? HTTPURLResponse)?.statusCode == 206 && bytes == original[range],
                    "wrong verified range")
            if range.count < 64 {
                require(session.stage == .opening("Test Movie Player"), "a header sniff counted as playback")
            }
            if probeOnly {
                await wait("probe-only fallback") {
                    require(reader.problem == nil, reader.problem ?? "")
                    return reader.player?.currentItem?.status == .readyToPlay
                }
                require(!dismissed && session.stage == nil, "probe-only player retained the local stream")
                print("PASS: probe-only system player falls back to Swell")
                return
            }
        }
        require(!dismissed && session.stage == .streaming("Test Movie Player"), "no payload confirmation")
        require(store.state.torrents[0].state == phase, "the stream required a complete file")
        reader.close()
        require(session.stage == nil, "retired reader left the stream running")
        do {
            _ = try await client.data(for: request)
            require(false, "listener survived close")
        } catch { }
        print("PASS: external player seeks into verified head and tail during download with Swell hidden")
    }

    static func presentations(_ store: GUIStore) async throws {
        let state = store.state
        let media = VerifiedMedia(id: state.selectedTorrentId, file: state.files[0])!
        let presenter = TorrentMediaPresenter()
        defer { presenter.close() }
        var launches = 0
        let app = VideoApplication(resolve: { _, _ in URL(fileURLWithPath: "/Test Movie Player.app") },
                                   open: { _, _ in launches += 1 })
        presenter.play(media, in: store, preference: .system, application: app)
        await wait("completed handoff") { launches == 1 }
        try await Task.sleep(for: .milliseconds(300))
        require(presenter.preview == nil, "successful file launch left a delayed sheet")
        presenter.play(media, in: store, preference: .system, application: app)
        presenter.play(media, in: store, preference: .swell, application: app)
        let request = presenter.preview
        require(request != nil, "no native presentation")
        await wait("native preference") {
            require(request?.playback.problem == nil, request?.playback.problem ?? "")
            return request?.playback.player?.currentItem?.status == .readyToPlay
        }
        require(launches == 1 && presenter.preview?.id == request?.id, "superseded launch or wrong preference")
        print("PASS: direct system handoff, replacement, and explicit Swell preference")
    }

    static func rejectDamagedPause(_ store: GUIStore) async throws {
        let state = store.state
        let media = VerifiedMedia(id: state.selectedTorrentId, file: state.files[0])!
        let url = URL(fileURLWithPath: "transfers/\(media.title)/\(media.title)")
        let disk = try FileHandle(forUpdating: url)
        defer { try? disk.close() }
        let offset = UInt64(media.size / 2)
        try disk.seek(toOffset: offset)
        let byte = try disk.read(upToCount: 1)!
        try disk.seek(toOffset: offset)
        try disk.write(contentsOf: Data([byte[0] ^ 1]))
        defer {
            try? disk.seek(toOffset: offset)
            try? disk.write(contentsOf: byte)
        }
        let reader = TorrentPlayback(media: media) { store.send($0.action) }
        let session = SystemVideoSession(application: VideoApplication(resolve: { _, _ in
            require(false, "tried to open damaged file")
            return nil
        }, open: { _, _ in require(false, "launched damaged file") }))
        defer { session.close() }
        session.open(media, in: store, reader: reader, preference: .system) { require(false, "damaged file") }
        await wait("damaged piece in paused file") { reader.problem != nil }
        require(store.state.torrents[0].state == "paused", "resumed damaged transfer")
        print("PASS: changed bytes block file handoff without resuming")
    }

    static func decode(_ store: GUIStore, _ phase: String) async {
        let state = store.state
        let file = state.files[0]
        require(VerifiedMedia.canPlay(state.torrents[0], file), "Play disabled during \(phase)")
        let media = VerifiedMedia(id: state.selectedTorrentId, file: file)!
        let session = TorrentPlayback(media: media) { store.send($0.action) }
        session.open(in: store)
        defer { session.close() }
        await wait("preparing during \(phase)") {
            require(session.problem == nil, session.problem ?? "")
            return session.player?.currentItem?.status == .readyToPlay
        }
        let player = session.player!
        player.isMuted = true
        let item = player.currentItem!
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(output)
        defer { item.remove(output) }
        var frames = 0
        await wait("no video frames during \(phase)") {
            require(session.problem == nil, session.problem ?? "")
            let now = player.currentTime()
            if output.hasNewPixelBuffer(forItemTime: now),
               let frame = output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: nil) {
                require(CVPixelBufferGetWidth(frame) > 0 && CVPixelBufferGetHeight(frame) > 0, "empty image")
                frames += 1
            }
            return frames >= 3 && now.seconds > 0.3
        }
        require(store.state.torrents[0].state == phase, "first frames missed the \(phase) phase")
        let jumped = await player.seek(to: CMTime(seconds: 6, preferredTimescale: 600),
                                       toleranceBefore: .zero, toleranceAfter: .zero)
        require(jumped, "seek during \(phase)")
        await wait("no picture after seek during \(phase)") {
            require(session.problem == nil, session.problem ?? "")
            let now = player.currentTime()
            return now.seconds >= 6.1 && output.hasNewPixelBuffer(forItemTime: now)
                && output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: nil) != nil
        }
        if phase == "paused" { require(store.state.torrents[0].state == phase, "resumed a paused transfer") }
        print("PASS: \(file.path) decoded pictures and sought while \(phase)")
    }

    static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.currentDirectoryPath
        require(env["HOME"] == home && env["CFFIXED_USER_HOME"] == home &&
            URL(fileURLWithPath: home).lastPathComponent.hasPrefix("swell-playback-") &&
            FileManager.default.fileExists(atPath: "loopback-only.txt") &&
            FileManager.default.fileExists(atPath: "Library/Application Support/CpsTorrent/session.json") &&
            FileManager.default.fileExists(atPath: env["GUI_BRIDGE_DYLIB"] ?? ""), "expected disposable session")
        NSApplication.shared.setActivationPolicy(.prohibited)
        let store = GUIStore()
        store.send(.startPoll)
        await wait("starting download") { store.state.torrents.first?.state == "downloading" }
        let id = store.state.torrents[0].id
        store.send(.selectTorrent(torrentId: id))
        store.send(.setDetailTab(tab: 1))
        await wait("opening file list") { store.state.files.count == 1 }
        require(FileManager.default.createFile(atPath: "ready", contents: nil), "signal peer")
        try await systemPlayer(store, "downloading")
        try await systemPlayer(store, "downloading", probeOnly: true)
        await decode(store, "downloading")
        await wait("seeding") { store.state.torrents[0].state == "seeding" }
        try await systemPlayer(store, "seeding")
        try await systemPlayer(store, "seeding", quickTime: true)
        try await systemPlayer(store, "seeding", refuse: true)
        try await presentations(store)
        await decode(store, "seeding")
        store.send(.pauseTorrent(torrentId: id))
        await wait("pausing") {
            let row = store.state.torrents[0]
            return row.state == "paused" && !row.transitionPending && store.state.files.first?.progress == 1
        }
        try await systemPlayer(store, "paused")
        if store.state.files[0].path.hasSuffix("hev1.mp4") {
            try await systemPlayer(store, "paused", quickTime: true)
        }
        await decode(store, "paused")
        try await rejectDamagedPause(store)
        await withCheckedContinuation { done in store.shutdown { done.resume() } }
    }
}
