import AppKit
import Combine
import UniformTypeIdentifiers

enum SwellVideoPlayer: String, Codable {
    case system, swell
    static let key = "playback.videoPlayer"

    static func selected(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .system
    }
}

/// Ask Launch Services about the movie, never the temporary HTTP URL.
/// A player's file association is per format and can change between plays.
@MainActor
struct VideoApplication {
    var resolve: (VerifiedMedia, URL?) -> URL?
    var open: (URL, URL) async throws -> Void
    var isQuickTime: (URL) -> Bool = { Bundle(url: $0)?.bundleIdentifier == "com.apple.QuickTimePlayerX" }

    static let workspace = Self(resolve: { media, file in
        let application: URL?
        if let file {
            application = NSWorkspace.shared.urlForApplication(toOpen: file)
        } else if let type = UTType(media.contentType) {
            application = NSWorkspace.shared.urlForApplication(toOpen: type)
        } else {
            return nil
        }
        guard let application, application != Bundle.main.bundleURL else { return nil }
        return application
    }, open: { resource, application in
        _ = try await NSWorkspace.shared.open([resource], withApplicationAt: application,
                                              configuration: NSWorkspace.OpenConfiguration())
    })
}

/// Own the launch and the ephemeral listener for exactly one presentation.
/// Closing, a replacement play, or fallback retires every outstanding callback.
@MainActor
final class SystemVideoSession: ObservableObject {
    enum Stage: Equatable {
        case preparing, checking(Int), opening(String), streaming(String)
    }

    @Published private(set) var stage: Stage?
    private let application: VideoApplication
    private weak var reader: TorrentPlayback?
    private var stream: VerifiedVideoStream?
    private var pending, watchdog: Task<Void, Never>?
    private var probe: StartupProbe?
    private var opened = false
    private var shutdown: AnyCancellable?
    private let timeout: Duration

    init(application: VideoApplication = .workspace, timeout: Duration = .seconds(12)) {
        self.application = application
        self.timeout = timeout
    }

    func open(_ media: VerifiedMedia, in store: GUIStore, reader: TorrentPlayback,
              preference: SwellVideoPlayer, didOpenFile: @escaping () -> Void) {
        guard !opened else { return }
        opened = true
        self.reader = reader
        // A replacement can retire the reader before SwiftUI dismisses
        // the old sheet. Stop the listener at that same boundary.
        reader.onClose = { [weak self] in self?.retire() }
        shutdown = NotificationCenter.default.publisher(for: .swellStoreClosing).sink { [weak self, weak store] note in
            guard let store, note.object as? GUIStore === store else { return }
            self?.close()
        }
        guard preference == .system, media.movie else {
            reader.open(in: store)
            return
        }
        stage = .preparing
        reader.open(in: store) { [weak self, weak store] in
            guard let self, let store, self.stage != nil else { return }
            var row = -1
            guard media.unavailableReason(in: store.state, row: &row) == nil else {
                self.fail("This file is no longer available.")
                return
            }
            let file = store.state.files[media.file]
            if file.progress == 1 {
                let torrent = store.state.torrents[row]
                guard let target = SwellQuickLookFile(torrent, file), target.current(in: store.state) else {
                    self.fail("Check the download location before opening this file.")
                    return
                }
                let launch = { [weak self, weak store] in
                    guard let self, let store, self.stage != nil else { return }
                    self.openFile(target, media: media, store: store, didOpen: didOpenFile)
                }
                if torrent.state == "paused" {
                    self.checkPaused(media, pieceLength: torrent.pieceLength, complete: launch)
                } else {
                    launch()
                }
            } else {
                guard let player = self.application.resolve(media, nil) else { self.playHere(); return }
                self.pending = Task { [weak self] in
                    guard let self, !Task.isCancelled, self.stage != nil else { return }
                    if self.application.isQuickTime(player) { _ = await self.reader?.prepareQuickTime() }
                    guard !Task.isCancelled, self.stage != nil else { return }
                    self.streamMovie(media, player: player)
                }
            }
        }
    }

    // Paused progress is saved evidence, not proof about today's disk bytes.
    // The paused reader hashes the WHOLE covering piece for a one-byte read.
    // Start at zero, stride one piece and include the final byte, even when
    // a file starts in the middle of a piece shared with its neighbour.
    private func checkPaused(_ media: VerifiedMedia, pieceLength: Int, offset: Int = 0,
                             complete: @escaping () -> Void) {
        guard stage != nil, let reader else { return }
        guard pieceLength > 0 else { playHere(); return }
        let next = Stage.checking(Int(100 * Double(offset) / Double(media.size)))
        if stage != next { stage = next }
        let probe = StartupProbe { [weak self] in
            guard let self, self.stage != nil else { return }
            self.probe = nil
            let left = media.size - 1 - offset
            if left == 0 { complete() }
            else {
                self.checkPaused(media, pieceLength: pieceLength, offset: offset + min(pieceLength, left),
                                 complete: complete)
            }
        }
        self.probe = probe
        reader.enqueue(probe, range: offset..<(offset + 1))
    }

    private func openFile(_ file: SwellQuickLookFile, media: VerifiedMedia,
                          store: GUIStore, didOpen: @escaping () -> Void) {
        pending = Task { [weak self, weak store] in
            let url: URL
            do {
                url = try await Task.detached(priority: .userInitiated) { try file.completeURL() }.value
            } catch {
                if !Task.isCancelled { self?.fail(error.localizedDescription) }
                return
            }
            guard let self, !Task.isCancelled, self.stage != nil else { return }
            guard let store, SwellStoreLifetime.active(store), file.current(in: store.state) else {
                self.fail("The selected file changed. Open the video again.")
                return
            }
            guard let player = self.application.resolve(media, url) else { self.playHere(); return }
            if self.application.isQuickTime(player) {
                let adapted = await self.reader?.prepareQuickTime() == true
                guard !Task.isCancelled, self.stage != nil else { return }
                guard SwellStoreLifetime.active(store), file.current(in: store.state) else {
                    self.fail("The selected file changed. Open the video again.")
                    return
                }
                if adapted { self.streamMovie(media, player: player); return }
            }
            self.stage = .opening(player.deletingPathExtension().lastPathComponent)
            do {
                try await self.application.open(url, player)
                guard !Task.isCancelled, self.stage != nil else { return }
                self.close()
                didOpen()
            } catch {
                if !Task.isCancelled { self.playHere() }
            }
        }
    }

    private func streamMovie(_ media: VerifiedMedia, player: URL) {
        guard let reader,
              let service = try? VerifiedVideoStream(reader: reader) else { playHere(); return }
        stream = service
        let name = player.deletingPathExtension().lastPathComponent
        stage = .opening(name)
        // Launch Services can report success even when a file-only app
        // ignores a URL. Require an actual payload read before committing.
        watchdog = Task { [weak self, timeout] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: timeout) } catch { return }
                guard let self, let service = self.stream, !service.delivered else { return }
                // A verified range may still be arriving from the swarm.
                // The reader has its own bounded timeout for missing pieces.
                if service.hasMediaRequest && self.reader?.waiting == true { continue }
                self.playHere()
                return
            }
        }
        service.start(media: media, ready: { [weak self] url in
            self?.pending = Task { [weak self] in
                guard let self, !Task.isCancelled, self.stream != nil else { return }
                do { try await self.application.open(url, player) }
                catch { if !Task.isCancelled { self.playHere() } }
            }
        }, playing: { [weak self] in
            self?.watchdog?.cancel()
            self?.stage = .streaming(name)
        }, failed: { [weak self] in self?.playHere() })
    }

    private func retire() {
        pending?.cancel()
        pending = nil
        watchdog?.cancel()
        watchdog = nil
        stream?.stop()
        stream = nil
        if let probe { reader?.cancel(probe) }
        probe = nil
        stage = nil
    }

    func playHere() {
        guard stage != nil else { return }
        retire()
        reader?.playInSwell()
    }

    private func fail(_ reason: String) {
        retire()
        reader?.fail(reason)
    }

    func close() {
        shutdown = nil
        retire()
        reader?.close()
        reader = nil
    }
}
