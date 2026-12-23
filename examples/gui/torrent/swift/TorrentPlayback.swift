import AVKit
import SwiftUI
import Combine
import UniformTypeIdentifiers

/// The asset URL names one opaque in-memory resource. Never pass the local
/// path, a tracker URL or a media playlist to AVFoundation.
struct VerifiedMedia: Identifiable {
    private static let extensions: Set<String> = [
        "mp4", "mov", "m4v", "mp3", "m4a", "aac", "wav", "aiff", "aif", "caf", "flac"
    ]
    let id: Int
    let file: Int
    let path: String
    let title: String
    let size: Int
    let contentType: String
    let url: URL

    static func supported(_ file: TorrentFile) -> Bool {
        guard file.index >= 0, let bytes = Int(exactly: file.size), bytes > 0 else { return false }
        return extensions.contains((file.path as NSString).pathExtension.lowercased())
    }

    init?(id: Int, file: TorrentFile) {
        let ext = (file.path as NSString).pathExtension.lowercased()
        guard id >= 0, Self.supported(file), let type = UTType(filenameExtension: ext),
              let url = URL(string: "cps-verified://preview/\(UUID().uuidString).\(ext)") else { return nil }
        self.id = id
        self.file = file.index
        path = file.path
        self.title = (file.path as NSString).lastPathComponent
        size = Int(file.size)
        contentType = type.identifier
        self.url = url
    }

    static func canPlay(_ torrent: Torrent?, _ file: TorrentFile) -> Bool {
        supported(file) && unavailableReason(torrent, file) == nil
    }

    static func unavailableReason(_ torrent: Torrent?, _ file: TorrentFile) -> String? {
        guard let torrent else { return "Select this transfer to preview its files." }
        switch torrent.state {
        case "paused": return "Resume this transfer to preview the file."
        case "queued": return "Preview will be available when this transfer starts."
        case "waiting": return "Reconnect the download drive before playing this file."
        case "checking": return "Wait for verification to finish before playing this file."
        case "moving": return "Wait for the folder change to finish before playing this file."
        case "error": return "Retry this transfer before playing this file."
        case "downloading", "seeding", "selected":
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
        if prefix == size { return [0..<size] }
        return [0..<prefix, max(prefix, size - 65_536)..<size]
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
    private var observation: NSKeyValueObservation?
    private var timeObservation: NSKeyValueObservation?
    private var replies: AnyCancellable?
    private var buffers: AnyCancellable?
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
        if preparing { return "Checking the start and end of the file…" }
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
            preparing = false
            startPlayer()
            return
        }
        let probe = StartupProbe { [weak self] in self?.prepare(ranges.dropFirst()) }
        enqueue(probe, range: range)
    }

    private func startPlayer() {
        let asset = AVURLAsset(url: media.url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        asset.resourceLoader.setDelegate(self, queue: .main)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 12
        observation = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateStatus() }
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
        guard !closed, request.request.url == media.url else { return false }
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
        job.sink.deliver(bytes)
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
        replies = nil
        buffers = nil
        observation = nil
        timeObservation = nil
        timeControl = .paused
        player?.pause()
        let asset = player?.currentItem?.asset as? AVURLAsset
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
