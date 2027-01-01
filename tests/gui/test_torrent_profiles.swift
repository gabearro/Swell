import Combine
import Foundation
import SwiftUI

extension TorrentLibraryTests {
    @MainActor static func testSettingsDraft(_ bandwidth: String) {
        let panes = SettingsPane.allCases
        precondition(Set(panes.map(\.rawValue)).count == panes.count)
        precondition(panes.allSatisfy { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil) != nil })
        precondition((0...5).map { SettingsPane(rawValue: $0)! } ==
                     [.general, .network, .nat, .bitTorrent, .downloads, .bandwidth])
        precondition(SettingsPane.matches(" ") == panes && SettingsPane.matches("zzznosuchpane").isEmpty)
        precondition(SettingsPane.matches("auto-nat") == [.nat])
        precondition(SettingsPane.matches("BEP 28") == [.bitTorrent])
        precondition(ProtocolSettings.Group.match("BEP 28") == .trackers)
        precondition(ProtocolSettings.Group.match("BEP 5") == .discovery)
        precondition(ProtocolSettings.Group.match("optimistic verification") == .requests)
        precondition(ProtocolSettings.Group.match("super-seeding") == .sharing)
        for (text, pane) in [("backup", SettingsPane.library), ("smart collections", .library),
                             ("activity", .general), ("DHT index", .search), ("queue", .downloads),
                             ("eject", .downloads), ("CUSTOM profile", .bandwidth), ("LAST seed", .seeding),
                             ("UPnP", .nat), ("proxy", .network), ("WebRTC", .bitTorrent)] {
            precondition(SettingsPane.matches(text).contains(pane), text)
        }
        let suite = "SwellTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var state = GUIState()
        state.bandwidthState = bandwidth
        state.dhtEnabled = true
        state.settingsOptions = String(decoding: try! JSONEncoder().encode(SettingsOptions()), as: UTF8.self)
        let draft = SettingsDraft(state, search: SearchDefaults(defaults))
        precondition(!draft.changed(state) && draft.problem(state) == nil)
        draft.search.includeFiles = true
        draft.search.grouped = false
        precondition(draft.changed(state) && !draft.bridgeChanged(state))
        precondition(!SearchDefaults(defaults).includeFiles && SearchDefaults(defaults).grouped)
        precondition((try! draft.changes(state).encoded()).isEmpty)
        draft.commitSearch(to: defaults)
        precondition(SearchDefaults(defaults) == draft.search)
        draft.value.queue = false
        draft.value.indexing = true
        draft.value.seeding.minutes = "-1"
        precondition(draft.problem(state)?.0 == .seeding)
        draft.value.seeding.minutes = "10"
        for ratio in ["", "-1", "nan", "inf", "10001"] {
            draft.value.seeding.ratio = ratio
            precondition(draft.problem(state)?.0 == .seeding)
        }
        draft.value.seeding.ratio = "1.25"
        state.dhtEnabled = false
        precondition(draft.problem(state)?.0 == .search)
        state.dhtEnabled = true
        var options = SettingsOptions(indexChecks: 4, proxyActive: true)
        func refreshOptions() {
            draft.updateOptions(String(decoding: try! JSONEncoder().encode(options), as: UTF8.self), queue: true)
        }
        refreshOptions()
        precondition(draft.problem(state)?.0 == .search && draft.value.checks == 4 && !draft.value.queue)
        options.proxyActive = false
        refreshOptions()
        precondition(draft.problem(state) == nil)
        draft.selectProfile("custom")
        draft.value.download = "abc"
        precondition(draft.problem(state)?.0 == .bandwidth)
        draft.selectProfile("unlimited")
        precondition(draft.value.custom != nil && draft.problem(state) == nil)
        var next = state.effectiveBandwidth
        next.selected = "background"
        draft.updateBandwidth(next)
        precondition(draft.value.profile == "unlimited" && draft.original.profile == "background")
        let patch = draft.changes(state)
        precondition(draft.editedPanes(state) == [.downloads, .bandwidth, .search, .seeding])
        precondition(patch.indexEnabled == true && patch.automaticQueue == false && patch.indexChecks == nil)
        precondition(patch.seedingDefaults?.seedMinutes == 10 && patch.profile == "unlimited" && patch.custom == nil)
        let fresh = SettingsDraft(state)
        fresh.updateBandwidth(next)
        precondition(fresh.value.profile == "background" && !fresh.changed(state))
        state.statusDownRate += 1
        state.settingsTab = SettingsPane.search.rawValue
        precondition(!fresh.changed(state))
        state.maxConcurrent = "-1"
        precondition(fresh.changed(state) && fresh.problem(state)?.0 == .downloads)
        state.maxConcurrent = "5"
        state.listenPort = "0"
        precondition(fresh.problem(state)?.0 == .network)
        precondition(fresh.editedPanes(state) == [.downloads, .network])
        print("PASS: Settings search, stable navigation, validation, sparse changes and live profile updates")

        let live = GUIStore()
        let scoped = SettingsDraft(observing: live)
        var redraws = 0
        let subscription = scoped.objectWillChange.sink { redraws += 1 }
        for i in 1...1_000 {
            live.state.statusDownRate = Double(i)
            live.state.statusUpRate = Double(i)
            live.state.selectedTorrentId = i
        }
        precondition(redraws == 0)
        live.state.bandwidthPercent = "80"
        live.state.settingsTab = SettingsPane.nat.rawValue
        live.state.incomingPeersEnabled.toggle()
        live.state.dhtEnabled.toggle()
        precondition(redraws == 4 && scoped.editedPanes(live.state) == [.bandwidth, .nat, .bitTorrent])
        subscription.cancel()
        print("PASS: 3,000 unrelated state publications cause no Settings draft updates")
        testSettingsVisibility()
    }

    @MainActor private static func testSettingsVisibility() {
        var state = GUIState()
        state.showSettings = true
        state.settingsTab = SettingsPane.seeding.rawValue
        state.torrents = [Torrent(id: 1, name: "One", state: "paused"),
                          Torrent(id: 2, name: "Two", state: "downloading")]
        state.selectedTorrentId = 2
        let store = GUIStore(initial: state)
        store.libraryWindow.setCovered(true, in: store)
        let draft = SettingsDraft(observing: store)
        draft.value.seeding.minutes = "12"
        var redraws = 0
        let observation = draft.objectWillChange.sink { redraws += 1 }
        defer { observation.cancel() }

        for i in 1...1_000 {
            store.state.torrents[1].downloadRate = Double(i)
            store.state.natDetail = "Check \(i)"
        }
        store.state.torrents.swapAt(0, 1)
        store.state.torrents[1].name = "Unselected"
        precondition(redraws == 0)
        store.state.torrents[0].name = "Renamed"
        store.state.torrents[0].state = "moving"
        store.state.torrents[0].infoHash = String(repeating: "a", count: 40)
        store.state.selectedTorrentId = 1
        store.state.torrents.removeLast()
        precondition(redraws == 5)

        store.state.settingsTab = SettingsPane.nat.rawValue
        redraws = 0
        store.state.torrents[0].name = "Hidden"
        store.state.activeSchedule = "Work"
        store.state.webTorrentAvailable.toggle()
        precondition(redraws == 0)
        store.state.natInbound6 = "Confirmed"
        store.state.routerCheck = "Checking…"
        store.state.routerMappings = "{}"
        precondition(redraws == 3 && draft.editedPanes(store.state) == [.seeding])

        // Keep bindings alive across bridge updates and a hide/reveal cycle.
        let queue = store.setting(\.maxConcurrent)
        let folder = store.setting(\.completedDir)
        let incoming = store.setting(\.incomingPeersEnabled)
        let dht = store.setting(\.dhtEnabled)
        draft.setCovered(true, in: store)
        redraws = 0
        store.state.maxConcurrent = "9"
        store.state.natInbound4 = "Confirmed"
        store.state.settingsTab = SettingsPane.bandwidth.rawValue
        for _ in 1...1_000 { store.state.statusUpRate += 1 }
        precondition(redraws == 0 && queue.wrappedValue == "9")
        draft.setCovered(false, in: store)
        draft.setCovered(false, in: store)
        precondition(redraws == 1 && draft.value.seeding.minutes == "12")
        draft.setCovered(true, in: store)
        store.state.statusDownRate += 1
        draft.setCovered(false, in: store)
        precondition(redraws == 1)
        store.state.activeSchedule = "Weekend"
        precondition(redraws == 2 && store.libraryWindow.covered)
        queue.wrappedValue = "7"
        folder.wrappedValue = "/Volumes/Test"
        incoming.wrappedValue = false
        dht.wrappedValue = false
        precondition(redraws == 6 && store.state.maxConcurrent == "7" && store.state.completedDir == "/Volumes/Test")
        precondition(!store.state.incomingPeersEnabled && !store.state.dhtEnabled && store.state.statusUpRate == 1_000)
        precondition(draft.editedPanes(store.state) == [.seeding, .downloads, .nat, .bitTorrent])
        store.state.settingsTab = SettingsPane.bitTorrent.rawValue
        redraws = 0
        store.state.webTorrentAvailable.toggle()
        store.state.settingsError = "Checking download folders…"
        precondition(redraws == 2 && store.state.checkingFolders)
        print("PASS: Settings follows its own visibility, live pane data and current bindings across library updates")
    }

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
        testSettingsDraft(store.state.bandwidthState)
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
        for category in SettingsPane.allCases {
            var sample = GUIState()
            sample.settingsTab = category.rawValue
            sample.settingsOptions = String(decoding: try! JSONEncoder().encode(SettingsOptions()), as: UTF8.self)
            sample.bandwidthState = state.bandwidthState
            let host = NSHostingController(rootView: TorrentSettings(store: GUIStore(initial: sample)))
            for frame in [CGSize(width: 527, height: 408), CGSize(width: 633, height: category.height)] {
                let fit = host.sizeThatFits(in: frame)
                precondition(fit.width <= frame.width + 1 && fit.height <= frame.height + 1, category.title)
            }
        }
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
