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

    static func main() async {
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
        await decode(store, "downloading")
        await wait("seeding") { store.state.torrents[0].state == "seeding" }
        await decode(store, "seeding")
        store.send(.pauseTorrent(torrentId: id))
        await wait("pausing") {
            let row = store.state.torrents[0]
            return row.state == "paused" && !row.transitionPending && store.state.files.first?.progress == 1
        }
        await decode(store, "paused")
        await withCheckedContinuation { done in store.shutdown { done.resume() } }
    }
}
