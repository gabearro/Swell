import AVKit
import SwiftUI
import Combine
import UniformTypeIdentifiers

/// The asset URL names one opaque in-memory resource. Never pass the local
/// path, a tracker URL or a media playlist to AVFoundation.
struct VerifiedMedia: Identifiable {
    // Let this Mac's media framework advertise supported containers. Only
    // self-contained audio and movies can be served by our byte-range loader.
    // In particular, never treat a playlist as a local media file.
    private static var nativeTypes: [UTType] {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return AVURLAsset.audiovisualContentTypes }
        #endif
        return AVURLAsset.audiovisualTypes().compactMap { UTType($0.rawValue) }
    }

    private static let formats: [String: UTType] = {
        var result: [String: UTType] = ["mp4": .mpeg4Movie, "mpg4": .mpeg4Movie]
        let types = nativeTypes
        for type in types {
            guard !type.isDynamic,
                  type.conforms(to: .movie) || type.conforms(to: .audio),
                  !type.conforms(to: .playlist), !type.identifier.contains("protected") else { continue }
            for name in type.tags[.filenameExtension] ?? [] {
                let ext = name.lowercased()
                guard !["m3u8", "m3u", "pls", "mpd", "asx", "webloc"].contains(ext) else { continue }
                // Both public.mpeg-4 and public.mpeg-4-audio list "mp4".
                if result[ext] == nil || (result[ext] != .mpeg4Movie && type == UTType(filenameExtension: ext)) {
                    result[ext] = type
                }
            }
        }
        // AVFoundation can advertise only the MPEG-2 transport stream
        // parent. Its filename tags omit AVCHD's 192-byte packet variants.
        // Use the more specific type when available and let the normal
        // track inspection check the codecs before starting playback.
        if types.contains(.mpeg2TransportStream) {
            for ext in ["mts", "m2ts"] {
                result[ext] = UTType(filenameExtension: ext, conformingTo: .mpeg2TransportStream)
                    ?? .mpeg2TransportStream
            }
        }
        return result
    }()
    let id: Int
    let file: Int
    let path: String
    let title: String
    let size: Int
    let contentType: String
    let movie: Bool
    let url: URL

    static func supported(_ file: TorrentFile) -> Bool {
        guard file.index >= 0, let bytes = Int(exactly: file.size), bytes > 0 else { return false }
        return formats[(file.path as NSString).pathExtension.lowercased()] != nil
    }

    init?(id: Int, file: TorrentFile) {
        let ext = (file.path as NSString).pathExtension.lowercased()
        guard id >= 0, Self.supported(file), let type = Self.formats[ext],
              let url = URL(string: "cps-verified://preview/\(UUID().uuidString).\(ext)") else { return nil }
        self.id = id
        self.file = file.index
        path = file.path
        self.title = (file.path as NSString).lastPathComponent
        size = Int(file.size)
        contentType = type.identifier
        movie = type.conforms(to: .movie)
        self.url = url
    }

    static func canPlay(_ torrent: Torrent?, _ file: TorrentFile) -> Bool {
        supported(file) && unavailableReason(torrent, file) == nil
    }

    static func unavailableReason(_ torrent: Torrent?, _ file: TorrentFile) -> String? {
        guard let torrent else { return "Select this transfer to preview its files." }
        if torrent.transitionPending { return "Wait for the transfer to finish changing." }
        switch torrent.state {
        case "paused" where file.progress != 1: return "Resume this transfer to finish downloading the file."
        case "queued": return "Preview will be available when this transfer starts."
        case "waiting": return "Reconnect the download drive before playing this file."
        case "checking": return "Wait for verification to finish before playing this file."
        case "moving": return "Wait for the folder change to finish before playing this file."
        case "error": return "Retry this transfer before playing this file."
        case "downloading", "seeding", "selected", "paused":
            if !torrent.hasMetadata || torrent.openingSource { return "Wait for this transfer to open." }
            if file.priority == "skip" { return "Select a download priority for this skipped file to preview it." }
            return nil
        default: return "Start this transfer to preview its media."
        }
    }

    /// Validate the row that supplied the button again at presentation time
    /// and as the queue changes. Keep normal playback updates constant-time.
    func unavailableReason(in state: GUIState, row: inout Int) -> String? {
        let changed = "The selected file changed. Open the preview again."
        guard state.selectedTorrentId == id, state.files.indices.contains(file) else { return changed }
        let current = state.files[file]
        guard current.index == file, current.path == path, current.size == Double(size) else { return changed }
        if !state.torrents.indices.contains(row) || state.torrents[row].id != id {
            guard let index = state.torrents.firstIndex(where: { $0.id == id }) else { return changed }
            row = index
        }
        return Self.unavailableReason(state.torrents[row], current)
    }

    func range(start: Int64, current: Int64, length: Int, toEnd: Bool) -> Range<Int>? {
        guard start >= 0, start <= size, current >= 0, toEnd || length >= 0 else { return nil }
        let first = Int(start)
        // AVFoundation may use NSIntegerMax until it knows the content length.
        let end = toEnd ? size : first + min(length, size - first)
        let next = max(first, Int(current))
        return next <= end ? next..<end : nil
    }

    /// AVFoundation inspects the header and can seek straight to the
    /// file's final 64 KiB before it even knows the duration. Give these
    /// pieces priority before starting its short asset-loading timeout.
    var startupRanges: [Range<Int>] {
        let prefix = min(size, 3 * 65_536)
        if prefix == size || !needsMovieIndex { return [0..<prefix] }
        return [0..<prefix, max(prefix, size - 65_536)..<size]
    }

    var needsMovieIndex: Bool {
        ["mp4", "mpg4", "mov", "qt", "m4v", "m4a", "m4b", "3gp", "3gpp", "3g2", "3gp2", "sdv"]
            .contains(url.pathExtension)
    }
}

struct PreviewRead: Codable, Equatable {
    let token, id, file, offset, length, rate: Int

    var action: GUIAction {
        // Every key is a fixed string and all values are finite integers.
        let data = try? JSONEncoder().encode(self)
        return .readPreview(request: data.map { String(decoding: $0, as: UTF8.self) } ?? "")
    }
}

private struct PreviewResponse: Decodable {
    let token: Int
    let data: String?
    let waiting: Bool?
    let error: String?
}

private struct PreviewUpdate: Equatable {
    let issue: String?
    let result: String
}

@MainActor
protocol PreviewSink: AnyObject {
    var isCancelled: Bool { get }
    func deliver(_ bytes: Data)
    func finish(_ error: Error?)
}

extension AVAssetResourceLoadingRequest: PreviewSink {
    func deliver(_ bytes: Data) { dataRequest?.respond(with: bytes) }
    func finish(_ error: Error?) {
        guard !isCancelled && !isFinished else { return }
        if let error { finishLoading(with: error) } else { finishLoading() }
    }
}

@MainActor
private final class StartupProbe: PreviewSink {
    let isCancelled = false
    private let completion: () -> Void

    init(_ completion: @escaping () -> Void) { self.completion = completion }

    // Let the player read these ranges again through the normal verified
    // path. Holding the buffers here could bypass a subsequent recheck.
    func deliver(_ bytes: Data) {}
    func finish(_ error: Error?) { if error == nil { completion() } }
}

/// Bridge one bounded metadata read into the same cancellable, verified
/// queue used for normal playback. A close must resume the waiter as well.
@MainActor
private final class VideoHeaderRead: PreviewSink {
    let isCancelled = false
    private var data = Data()
    private var continuation: CheckedContinuation<Data, Error>?

    init(_ continuation: CheckedContinuation<Data, Error>) { self.continuation = continuation }
    func deliver(_ bytes: Data) { data.append(bytes) }
    func finish(_ error: Error?) {
        if let error { continuation?.resume(throwing: error) }
        else { continuation?.resume(returning: data) }
        continuation = nil
    }
}

/// AVFoundation can request the end of a movie while an earlier range waits
/// for pieces. Rotate pending ranges without overwriting the single reply slot.
@MainActor
final class TorrentPlayback: NSObject, ObservableObject, @preconcurrency AVAssetResourceLoaderDelegate {
    private struct Job {
        let sink: PreviewSink
        var offset: Int
        let end: Int
        var retryAt = 0.0
        var waitingSince: Double?
    }

    private static var serial = 0
    private static weak var current: TorrentPlayback?
    private let media: VerifiedMedia
    private let send: (PreviewRead) -> Void
    private let now: () -> Double
    private var jobs: [Job] = []
    private var flight: (request: PreviewRead, job: Job)?
    private var wakeup: Task<Void, Never>?
    private var inspection: Task<Void, Never>?
    private var loadingAsset: AVURLAsset?
    private var videoEntries: [Int] = []
    private var observation: NSKeyValueObservation?
    private var timeObservation: NSKeyValueObservation?
    private var replies: AnyCancellable?
    private var buffers: AnyCancellable?
    private var playbackFailure: AnyCancellable?
    private var closed = false
    private var requested = false
    private var rate = 0

    @Published private(set) var player: AVPlayer?
    @Published private(set) var timeControl: AVPlayer.TimeControlStatus = .paused
    @Published private(set) var waiting = false
    @Published private(set) var preparing = false
    @Published private(set) var problem: String?

    // AVFoundation reads ahead even while the clock is advancing. Only a
    // blocked player or startup probe should show a waiting indicator.
    var buffering: Bool {
        waiting && (preparing || timeControl == .waitingToPlayAtSpecifiedRate)
    }

    var statusText: String {
        if buffering { return "Waiting for verified pieces…" }
        if preparing { return "Preparing verified media…" }
        if timeControl == .playing { return "Playing verified pieces only" }
        return "Verified pieces only"
    }

    init(media: VerifiedMedia, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         send: @escaping (PreviewRead) -> Void) {
        self.media = media
        self.send = send
        self.now = now
    }

    func open(in store: GUIStore) {
        guard player == nil && !closed && replies == nil else { return }
        var row = -1
        if let message = media.unavailableReason(in: store.state, row: &row) {
            fail(message)
            return
        }
        // The bridge owns a single playback window. Retire a previous sheet
        // before its delayed disappearance can cancel the new file's window.
        Self.current?.close()
        Self.current = self
        buffers = store.previewResultEvents.sink { [weak self] packet in
            // Let the bridge finish its current dispatch before issuing
            // the next read. A seek or close may have retired this token.
            DispatchQueue.main.async { self?.receive(packet) }
        }
        // @Published delivers in willSet. Delay the next request until the
        // generated store finishes committing the patch for this read.
        replies = store.$state.map { [media] state in
            PreviewUpdate(issue: media.unavailableReason(in: state, row: &row), result: state.previewResult)
        }.removeDuplicates().sink { [weak self] update in
            guard update.issue != nil || !update.result.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                if let issue = update.issue { self.fail(issue) }
                else { self.receive(update.result) }
            }
        }
        if store.state.files[media.file].progress < 1 && store.state.torrents[row].progress < 1 {
            preparing = true
            prepare(media.startupRanges[...])
        } else {
            startPlayer()
        }
    }

    private func prepare(_ ranges: ArraySlice<Range<Int>>) {
        guard !closed else { return }
        guard let range = ranges.first else {
            startPlayer()
            return
        }
        let probe = StartupProbe { [weak self] in self?.prepare(ranges.dropFirst()) }
        enqueue(probe, range: range)
    }

    private func makeAsset() -> AVURLAsset {
        let asset = AVURLAsset(url: media.url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        asset.resourceLoader.setDelegate(self, queue: .main)
        loadingAsset = asset
        return asset
    }

    private func startPlayer() {
        guard !closed, loadingAsset == nil else { return }
        let asset = makeAsset()
        guard media.movie else { play(asset); return }
        if !preparing { preparing = true }
        inspection = Task { [weak self] in await self?.prepareMovie(asset) }
    }

    private func hasPlayableVideo(_ asset: AVURLAsset, allowAudioOnly: Bool) async throws -> Bool {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        // Audio-only MP4s exist. A video track that cannot be decoded is
        // different: AVPlayerItem can report readyToPlay for its audio alone.
        if tracks.isEmpty { return allowAudioOnly }
        for track in tracks {
            let (playable, decodable) = try await track.load(.isPlayable, .isDecodable)
            if playable || decodable { return true }
        }
        return false
    }

    private func prepareMovie(_ asset: AVURLAsset) async {
        defer { inspection = nil }
        do {
            if try await hasPlayableVideo(asset, allowAudioOnly: true) {
                play(asset)
                return
            }
            guard !closed else { return }
            if media.needsMovieIndex {
                let scanner = MP4VideoCompatibility { [weak self] range in
                    guard let self, !self.closed else { throw CancellationError() }
                    return try await withCheckedThrowingContinuation { continuation in
                        self.enqueue(VideoHeaderRead(continuation), range: range)
                    }
                }
                let entries = try await scanner.videoEntryOffsets(size: media.size)
                guard !closed else { return }
                if !entries.isEmpty {
                    asset.resourceLoader.setDelegate(nil, queue: nil)
                    asset.cancelLoading()
                    videoEntries = entries
                    let compatible = makeAsset()
                    if try await hasPlayableVideo(compatible, allowAudioOnly: false) {
                        play(compatible)
                        return
                    }
                }
            }
            if !closed {
                fail("This Mac can’t decode the video track. Once the file finishes downloading, try a player that supports its codec.")
            }
        } catch {
            if !closed { fail(error.localizedDescription) }
        }
    }

    private func play(_ asset: AVURLAsset) {
        guard !closed, loadingAsset === asset else { return }
        preparing = false
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 12
        observation = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateStatus() }
        }
        playbackFailure = NotificationCenter.default.publisher(
            for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item
        ).sink { [weak self] note in
            let reason = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                self.fail(reason ?? "The player could not continue. Reopen the preview to try again.")
            }
        }
        let player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = false
        self.player = player
        timeObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, let player = self.player else { return }
                self.timeControl = player.timeControlStatus
            }
        }
        player.play()
    }

    private func updateStatus() {
        guard let item = player?.currentItem else { return }
        if item.status == .failed {
            fail(item.error?.localizedDescription ?? "This media format could not be played.")
        } else if item.status == .readyToPlay {
            let duration = item.duration.seconds
            if duration > 0 && duration.isFinite {
                rate = Int(min(1_000_000_000, max(1, Double(media.size) / duration)))
            }
        }
    }

    func resourceLoader(_ loader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !closed, loader === loadingAsset?.resourceLoader, request.request.url == media.url else { return false }
        if let info = request.contentInformationRequest {
            if let allowed = info.allowedContentTypes, !allowed.contains(media.contentType) { return false }
            info.contentLength = Int64(media.size)
            info.contentType = media.contentType
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else { request.finish(nil); return true }
        guard let range = media.range(start: data.requestedOffset, current: data.currentOffset,
                                      length: data.requestedLength, toEnd: data.requestsAllDataToEndOfResource)
        else { return false }
        enqueue(request, range: range)
        return true
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        cancel(request)
    }

    func enqueue(_ sink: PreviewSink, range: Range<Int>) {
        guard !closed else { sink.finish(URLError(.cancelled)); return }
        guard !range.isEmpty else { sink.finish(nil); return }
        jobs.insert(Job(sink: sink, offset: range.lowerBound, end: range.upperBound), at: 0)
        pump()
    }

    func cancel(_ sink: PreviewSink) {
        jobs.removeAll { $0.sink === sink }
        // The backend serializes reads and drops superseded generations.
        // A seek must not wait for an obsolete read to time out.
        if flight?.job.sink === sink {
            wakeup?.cancel()
            flight = nil
        }
        pump()
    }

    private func read(offset: Int, length: Int) -> PreviewRead {
        Self.serial += 1
        return PreviewRead(token: Self.serial, id: media.id, file: media.file,
                           offset: offset, length: length, rate: rate)
    }

    func pump() {
        guard !closed && flight == nil else { return }
        wakeup?.cancel()
        jobs.removeAll { $0.sink.isCancelled }
        let time = now()
        let stalled = jobs.contains { $0.waitingSince != nil }
        if waiting != stalled { waiting = stalled }
        guard let index = jobs.firstIndex(where: { $0.retryAt <= time }) else {
            if let earliest = jobs.map(\.retryAt).min() {
                wakeup = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(earliest - time)) } catch { return }
                    self?.pump()
                }
            }
            return
        }
        let job = jobs.remove(at: index)
        let request = read(offset: job.offset, length: min(65_536, job.end - job.offset))
        flight = (request, job)
        wakeup = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.timeout(request.token)
        }
        requested = true
        send(request)
    }

    func timeout(_ token: Int) {
        guard let active = flight, token == active.request.token else { return }
        if active.job.sink.isCancelled { flight = nil; pump(); return }
        fail("No response from the transfer. Reopen the preview to try again.")
    }

    func receive(_ packet: Data) {
        guard let active = flight, packet.count >= 8 else { return }
        let token = packet.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard token == UInt64(active.request.token) else { return }
        wakeup?.cancel()
        flight = nil
        deliver(packet.dropFirst(8), to: active.job, maximum: active.request.length)
    }

    private func deliver(_ bytes: Data, to pending: Job, maximum: Int) {
        var job = pending
        guard !job.sink.isCancelled else { pump(); return }
        guard !bytes.isEmpty, bytes.count <= maximum, bytes.count <= job.end - job.offset else {
            job.sink.finish(URLError(.badServerResponse))
            fail("The transfer returned an invalid preview range.")
            return
        }
        do {
            let output = videoEntries.isEmpty ? bytes :
                try MP4VideoCompatibility.adapt(bytes, at: job.offset, offsets: videoEntries)
            job.sink.deliver(output)
        } catch {
            job.sink.finish(error)
            fail("The video format changed. Reopen the preview to try again.")
            return
        }
        job.offset += bytes.count
        job.waitingSince = nil
        if job.offset == job.end { job.sink.finish(nil) }
        else { jobs.append(job) }
        pump()
    }

    func receive(_ value: String) {
        guard let active = flight,
              let reply = try? JSONDecoder().decode(PreviewResponse.self, from: Data(value.utf8)),
              reply.token == active.request.token else { return }
        wakeup?.cancel()
        flight = nil
        var job = active.job
        guard !job.sink.isCancelled else { pump(); return }
        if let error = reply.error {
            job.sink.finish(URLError(.resourceUnavailable))
            fail(error)
        } else if reply.waiting == true {
            let time = now()
            let start = job.waitingSince ?? time
            guard time - start < 120 else {
                job.sink.finish(URLError(.timedOut))
                fail("These pieces are still unavailable. Try again when more of the file has downloaded.")
                return
            }
            job.waitingSince = start
            job.retryAt = time + 0.5
            jobs.append(job)
        } else if let encoded = reply.data, encoded.utf8.count <= (active.request.length + 2) / 3 * 4,
                  let data = Data(base64Encoded: encoded) {
            deliver(data, to: job, maximum: active.request.length)
            return
        } else {
            job.sink.finish(URLError(.badServerResponse))
            fail("The transfer returned an invalid preview range.")
        }
        pump()
    }

    private func fail(_ message: String) {
        problem = message
        close()
    }

    func close() {
        guard !closed else { return }
        closed = true
        preparing = false
        if Self.current === self { Self.current = nil }
        if waiting { waiting = false }
        wakeup?.cancel()
        inspection?.cancel()
        inspection = nil
        replies = nil
        buffers = nil
        playbackFailure = nil
        observation = nil
        timeObservation = nil
        timeControl = .paused
        player?.pause()
        let asset = loadingAsset
        loadingAsset = nil
        asset?.resourceLoader.setDelegate(nil, queue: nil)
        player?.replaceCurrentItem(with: nil)
        player = nil
        asset?.cancelLoading()
        if let flight { jobs.append(flight.job) }
        flight = nil
        let remaining = jobs
        jobs.removeAll()
        for job in remaining where !job.sink.isCancelled { job.sink.finish(URLError(.cancelled)) }
        if requested { send(read(offset: 0, length: 0)) }
    }
}

/// Host the native player directly. This also keeps the same playback view
/// and scrubber alive as the bridge publishes new chunks and progress.
struct TorrentPlayerView: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = true
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player = nil
    }
}

struct TorrentPlaybackSheet: View {
    private let store: GUIStore
    private let media: VerifiedMedia
    @StateObject private var playback: TorrentPlayback

    init(store: GUIStore, media: VerifiedMedia) {
        self.store = store
        self.media = media
        _playback = StateObject(wrappedValue: TorrentPlayback(media: media) { [weak store] in
            store?.send($0.action)
        })
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(media.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Close") {
                    playback.close()
                    dismiss()
                }.keyboardShortcut(.cancelAction)
            }
            if let message = playback.problem {
                ContentUnavailableView("Preview Unavailable", systemImage: "play.slash",
                                       description: Text(message)).frame(height: 240)
            } else {
                Group {
                    if playback.preparing {
                        ProgressView("Preparing media…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .environment(\.colorScheme, .dark)
                    } else {
                        TorrentPlayerView(player: playback.player)
                    }
                }
                .frame(height: 320)
                .background(Color.black, in: RoundedRectangle(cornerRadius: 8))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                HStack(spacing: 8) {
                    if playback.buffering && !playback.preparing { ProgressView().controlSize(.small) }
                    Text(playback.statusText)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .padding(18)
        .frame(width: 616)
        .onAppear { playback.open(in: store) }
        .onDisappear { playback.close() }
    }

    @Environment(\.dismiss) private var dismiss
}
