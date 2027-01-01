import AppKit
import Combine
import SwiftUI

extension TorrentLibraryTests {
    @MainActor static func testLibraryEdits() throws {
        let store = GUIStore()
        let composer = ComposerReview(observing: store)
        var redraws = 0
        let token = composer.objectWillChange.sink { redraws += 1 }
        for i in 1...40 {
            store.state.statusUpRate = Double(i)
            store.state.transferActivity = "sample \(i)"
        }
        precondition(redraws == 0)
        store.state.addDownloadDir = "/tmp"
        store.state.addMagnetLink = "magnet:?xt=example"
        store.state.addPaused.toggle()
        precondition(redraws == 3)
        store.libraryWindow.setCovered(true, in: store)
        store.state.addPreviewSource = "verified source"
        store.state.addSwarmJSON = "{}"
        precondition(redraws == 3)
        store.libraryWindow.setCovered(false, in: store)
        store.state.addPreviewError = "Try another source."
        precondition(redraws == 4)
        token.cancel()
        store.state = GUIState()
        let row = Torrent(id: 7, name: "Example", infoHash: String(repeating: "a", count: 40),
                          state: "paused", addedDate: "2026-12-01 10:00:00.123456", pieceCount: 128,
                          downloadDir: "/Volumes/Example")
        let identity = LibraryTransferIdentity(row)
        store.state.selectedTorrentId = row.id
        store.state.torrents = [row]
        store.state.showAddTorrent = true
        store.state.duplicateInfo = #"{"ticket":9,"id":7,"hosts":["one.example.org","two.example.org"],"privateTorrent":false,"verified":true}"#
        let offer = DuplicateReview.read(store.state.duplicateInfo)!
        precondition(offer.offersMerge(row))
        precondition(offer.answer(.merge, in: store.state, target: identity) != nil)
        precondition(offer.answer(.resume, in: store.state, target: identity) != nil)
        precondition(offer.answer(.locate, in: store.state, target: identity,
                                  folder: URL(string: "https://example.org")) == nil)
        let url = URL(fileURLWithPath: "/Volumes/Media/Existing", isDirectory: true)
        guard case .libraryCommand(let ids, let op, let answer) =
            offer.answer(.locate, in: store.state, target: identity, folder: url) else {
            preconditionFailure("Missing duplicate choice")
        }
        let fields = try JSONSerialization.jsonObject(with: Data(answer.utf8)) as! [String: Any]
        precondition(ids == "" && op == "duplicate" && fields["folder"] as? String == url.path)
        precondition(fields["ticket"] as? Int == 9 && fields["choice"] as? String == "locate")
        let size = NSHostingController(rootView: TorrentComposer(store: store))
            .sizeThatFits(in: CGSize(width: 560, height: 900))
        precondition(size.width <= 560 && size.height > 100 && size.height < 500, "Duplicate review \(size)")
        var changed = store.state
        changed.torrents[0].protocolPrivate = true
        precondition(offer.answer(.merge, in: changed, target: identity) == nil)
        for i in 0..<384 {
            var next = store.state
            switch i % 6 {
            case 0: next.torrents[0].addedDate += "new"
            case 1: next.duplicateInfo = next.duplicateInfo.replacingOccurrences(of: "9", with: "\(10+i)")
            case 2: next.showAddTorrent = false
            case 3: next.torrents = []
            case 4: next.torrents[0].pendingAction = "removing"
            default: next.torrents[0].infoHash = String(repeating: "f", count: 40)
            }
            precondition(offer.answer(.resume, in: next, target: identity) == nil)
            precondition(offer.answer(.merge, in: next, target: identity) == nil)
            precondition(offer.answer(.locate, in: next, target: identity, folder: url) == nil)
        }
        print("PASS: optional tracker merge, native duplicate sheet bounds, expired choices and delayed folder callbacks")
        try testHealthRemedies(row)
        testLibraryUndoManager()
    }

    @MainActor private static func testHealthRemedies(_ sample: Torrent) throws {
        let store = GUIStore()
        let controls = TorrentLibraryControls()
        let location = TorrentLocationFlow()
        for action in TransferRemedy.allCases {
            var row = sample
            switch action {
            case .resume: row.state = "paused"; row.timers.pauseUntil = 5000
            case .first: row.state = "queued"; row.queueYielded = true
            case .retry: row.state = "error"
            case .drives: row.state = "waiting"
            default: row.state = "downloading"
            }
            let trace = try JSONSerialization.data(withJSONObject: [
                "id": row.id, "remedy": action.rawValue, "samples": [], "events": [],
                "diagnosis": "Looking for peers with the remaining pieces. Swell is still searching for sources."
            ])
            let encoded = String(decoding: trace, as: UTF8.self)
            store.state.transferActivity = encoded
            store.state.torrents = [row]
            store.state.selectedTorrentId = row.id
            store.state.detailTab = 0
            let target = TransferHealthTarget(row)
            precondition(target.resolve(action, in: store.state) == row)
            for i in 0..<7 {
                var other = store.state
                switch i {
                case 0: other.torrents[0].pendingAction = "removing"
                case 1: other.selectedTorrentId = 12
                case 2: other.torrents[0].infoHash = "replaced"
                case 3: other.detailTab = 4
                case 4: other.transferActivity = "{}"
                case 5: other.torrents[0].timers.pauseUntil += 1
                default: other.showAddTorrent = true
                }
                precondition(target.resolve(action, in: other) == nil)
            }
            let card = TransferActivity(torrent: row, encoded: encoded, isDark: false, store: store)
                .environmentObject(controls).environmentObject(location)
            let size = NSHostingController(rootView: card).sizeThatFits(in: CGSize(width: 320, height: 900))
            precondition(size.width <= 320 && size.height > 100, "\(action) at narrow width \(size)")
            switch action {
            case .files, .peers, .trackers, .pieces:
                action.perform(target, store: store, controls: controls, location: location)
                let tabs: [TransferRemedy: TransferTab] = [.files: .files, .peers: .peers, .trackers: .trackers, .pieces: .pieces]
                precondition(store.state.detailTab == tabs[action]!.rawValue)
            case .first, .retry, .resume:
                action.perform(target, store: store, controls: controls, location: location)
                precondition(store.state.libraryIds == "7")
                precondition(store.state.libraryOperation == (action == .first ? "priority" : "resume"))
            default: break
            }
        }
        print("PASS: all ten health actions fit a narrow card, revalidate intent and act only on the current identity")
    }

    @MainActor private static func testLibraryUndoManager() {
        let store = GUIStore()
        let manager = UndoManager()
        manager.groupsByEvent = false
        let binding = TransferUndoBinding()
        func install(_ revision: Int) {
            store.state.undoRevision = revision
            store.state.undoTitle = "Move in Queue"
            binding.refresh(manager: manager, store: store, revision: revision, title: store.state.undoTitle)
        }
        install(17)
        precondition(manager.undoActionName == "Move in Queue" && manager.canUndo)
        manager.undo()
        precondition(store.state.libraryOperation == "undo" && store.state.libraryValue == "17")
        precondition(!manager.canUndo && !manager.canRedo)
        install(18)
        store.state.undoRevision = 19
        manager.undo()
        precondition(store.state.libraryValue == "17")
        let editor = NSMutableString(string: "typed")
        install(20)
        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: editor) { $0.setString("") }
        manager.setActionName("Type")
        for i in 21..<220 { install(i) }
        manager.endUndoGrouping()
        // The group-close observer reconciles on the main queue. A fixed
        // 30 ms run can finish before that callback on a busy CI runner.
        let deadline = Date().addingTimeInterval(5)
        while manager.undoActionName != "Move in Queue" && Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: deadline)
        }
        precondition(manager.undoActionName == "Move in Queue")
        manager.undo()
        precondition(store.state.libraryValue == "219")
        binding.disconnect()
        precondition(manager.canUndo)
        manager.undo()
        precondition(editor.length == 0 && !manager.canUndo)
        install(220)
        SwellStoreLifetime.close(store)
        manager.undo()
        precondition(store.state.libraryValue == "219")
        print("PASS: UndoManager scopes revisions, survives re-registration, preserves text edits and rejects closed stores")
    }
}
