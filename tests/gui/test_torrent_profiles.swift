import Foundation
import SwiftUI

extension TorrentLibraryTests {
    @MainActor static func testBandwidthProfiles() {
        let store = GUIStore()
        precondition(store.state.maxConcurrent == "4" && store.state.automaticQueue)
        precondition(store.state.maxPeers == "100" && store.state.bandwidthPercent == "100")
        precondition(store.state.maxDownloadRate == "0" && store.state.maxUploadRate == "0")
        let deadline = Int(Date().timeIntervalSince1970) + 3600
        store.state.bandwidthState = """
            {"selected":"balanced","current":"background","pauseUntil":\(deadline),"limitUntil":\(deadline),
             "downloadBps":1048576,"uploadBps":131072,"choices":[
              {"key":"unlimited","name":"Unlimited","download":0,"upload":0},
              {"key":"balanced","name":"Balanced","download":8192,"upload":1024},
              {"key":"background","name":"Background","download":1024,"upload":128},
              {"key":"custom","name":"Custom","download":4096,"upload":512}]}
            """
        let snapshot = store.state.effectiveBandwidth
        precondition(snapshot.currentName == "Background" && snapshot.selected == "balanced")
        precondition(snapshot.downloadBps == 1_048_576 && snapshot.uploadBps == 131_072)
        precondition(snapshot.choices.first?.label == "Unlimited")
        precondition(SwellProfiles.current(store) == "background")
        let menu = SwellProfiles.menu(store: store)
        let choices = menu.children
        precondition(choices.contains { $0.title.hasPrefix("Balanced") && $0.selection == .on })
        precondition(choices.contains { $0.title == "End Temporary Speed Limits" })
        precondition(choices.contains { $0.title == "End App-Wide Pause" })
        let pause = choices.first { $0.title == "Pause All Temporarily" }!
        precondition(pause.children.map(\.title) == ["For 15 Minutes", "For 1 Hour", "Until Tomorrow"])
        let speeds = choices.first { $0.title == "Temporary Speed Limits" }!
        precondition(speeds.children.count == 4 && speeds.children.allSatisfy { $0.children.count == 3 })

        SwellProfiles.apply("custom", store: store)
        precondition(store.state.libraryOperation == "profile" && store.state.libraryIds.isEmpty)
        func payload() -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(store.state.libraryValue.utf8)) as? [String: Any]) ?? [:]
        }
        precondition(payload()["key"] as? String == "custom")
        SwellProfiles.save(SwellProfileDraft(download: " 40 ", upload: "0"), store: store, activate: false)
        precondition(payload()["saveOnly"] as? Bool == true && payload()["download"] as? Int == 40)
        let prior = store.state.libraryValue
        for invalid in ["", "-1", "3.5", "∞", "10000001"] {
            SwellProfiles.save(SwellProfileDraft(download: invalid, upload: "10"), store: store, activate: true)
            precondition(store.state.libraryValue == prior)
        }
        pause.children[2].action?()
        precondition(store.state.libraryOperation == "temporaryAll" && payload()["duration"] as? String == "tomorrow")
        speeds.children[2].children[1].action?()
        precondition(payload()["key"] as? String == "background" && payload()["duration"] as? String == "1h")
        var held = Torrent(id: 5, name: "One", state: "paused")
        held.timers.pauseUntil = deadline
        held.timers.limitUntil = deadline
        held.timers.download = 500
        precondition(held.activityLabel.contains(SwellProfiles.time(deadline)))
        precondition(held.temporaryLimitSummary?.contains("500") == true)
        let second = Torrent(id: 8, name: "Two", state: "downloading")
        store.state.torrents = [held, second]
        let selection = SwellProfiles.selection([held, second], store: store)
        selection.children.first { $0.title == "End Temporary Speed Limits" }?.action?()
        precondition(store.state.libraryOperation == "temporary" && store.state.libraryIds == "5")
        precondition(payload()["action"] as? String == "endLimit")
        let timed = selection.children.first { $0.title == "Temporary Speed Limits" }!.children[1]
        timed.children.first?.action?()
        precondition(store.state.libraryIds == "5,8" && payload()["key"] as? String == "balanced")
        precondition(payload()["duration"] as? String == "15m")
        let last = store.state.libraryValue
        let lastOperation = store.state.libraryOperation
        held.timers.pauseUntil += 900
        held.timers.download += 1
        store.state.torrents = [held, second]
        selection.children.first { $0.title == "Keep Paused" }?.action?()
        selection.children.first { $0.title == "End Temporary Speed Limits" }?.action?()
        store.state.bandwidthState = store.state.bandwidthState.replacingOccurrences(
            of: String(deadline), with: String(deadline + 900))
        choices.first { $0.title == "End App-Wide Pause" }?.action?()
        choices.first { $0.title == "End Temporary Speed Limits" }?.action?()
        precondition(store.state.libraryOperation == lastOperation && store.state.libraryValue == last)
        held.timers.pauseUntil = 0
        store.state.torrents = [held, second]
        selection.children.first { $0.title == "Pause Temporarily" }?.children.first?.action?()
        precondition(store.state.libraryValue == last)
        var replaced = second
        replaced.infoHash = String(repeating: "a", count: 40)
        store.state.torrents = [held, replaced]
        timed.children.last?.action?()
        precondition(store.state.libraryValue == last)
        store.state.torrents = [second]
        timed.children.last?.action?()
        precondition(store.state.libraryValue == last)
        store.state.bandwidthState = store.state.bandwidthState.replacingOccurrences(of: "4096", with: "8192")
        choices.first { $0.title.hasPrefix("Custom") }?.action?()
        speeds.children[3].children.first?.action?()
        let draft = SwellProfileDraft(download: "800", upload: "50")
        let staleIssue = SwellProfiles.save(draft, store: store, activate: true, replacing: snapshot.choice("custom"))
        precondition(staleIssue != nil && store.state.libraryValue == last)
        held.timers.pauseUntil = deadline
        store.state.torrents = [held, second]
        let currentRows = SwellProfiles.selection([held, second], store: store)
        SwellStoreLifetime.close(store)
        currentRows.children.first { $0.title == "Keep Paused" }?.action?()
        currentRows.children.first { $0.title == "Pause Temporarily" }?.children.first?.action?()
        pause.children.first?.action?()
        SwellProfiles.apply("balanced", store: store)
        precondition(SwellProfiles.save(draft, store: store, activate: false) != nil)
        precondition(store.state.libraryOperation == lastOperation && store.state.libraryValue == last)
        store.state.bandwidthState = "{"
        precondition(SwellProfiles.current(store) == "automatic")
        print("PASS: profile menus, temporary scopes, custom validation, status labels and stale menu targets")

        var state = GUIState()
        state.settingsTab = SettingsPane.bandwidth.rawValue
        state.maxConcurrent = "4"
        state.activeSchedule = String(repeating: "Evening", count: 18)
        let narrow = GUIStore(initial: state)
        let row = NSHostingController(rootView: VStack(spacing: 0) {
            TransferScheduleSettings(store: narrow).controlSize(.small)
        })
        for width in [340.0, 440.0, 530.0] {
            let size = row.sizeThatFits(in: CGSize(width: width, height: 500))
            precondition(size.height <= 70 && size.width <= width + 1)
        }
        func scrollArea(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let found = scrollArea(child) { return found }
            }
            return nil
        }
        let pane = NSHostingController(rootView: TorrentSettings(store: narrow))
        for height in [340.0, SettingsPane.bandwidth.height] {
            let size = pane.sizeThatFits(in: CGSize(width: 610, height: height))
            precondition(size.height <= height + 1 && size.width <= 611)
            // Exercise the real grouped form at regular control size. A
            // sizeThatFits result alone won't detect a clipped final row.
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.contentView = nil; window.close() }
            let host = NSHostingView(rootView: TorrentSettings(store: narrow))
            host.sizingOptions = []
            window.contentView = host
            host.setFrameSize(size)
            for _ in 0..<3 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
            }
            guard let scroll = scrollArea(host), let form = scroll.documentView else {
                preconditionFailure("Missing grouped settings form")
            }
            precondition(!window.isVisible && form.frame.width <= scroll.contentSize.width + 1)
            precondition(scroll.contentSize.height <= height - 40) // Save and Cancel stay outside.
            if height == SettingsPane.bandwidth.height {
                precondition(form.frame.height <= scroll.contentSize.height + 1)
            } else {
                precondition(form.frame.height > scroll.contentSize.height)
            }
        }
        print("PASS: compact transfer settings and small windows fit long schedule names")
    }
}
