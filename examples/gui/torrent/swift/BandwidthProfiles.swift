import AppKit
import SwiftUI

/// A snapshot of applied caps, independent of any open Settings draft.
/// Menu choices use KiB/s. Activity uses the final bytes per second after
/// the schedule, profile and percentage have all been applied.
struct SwellBandwidth: Decodable, Equatable {
    struct Choice: Decodable, Equatable, Identifiable {
        let key: String
        let name: String
        let download, upload: Int

        var id: String { key }
        var label: String {
            if key == "unlimited" { return name }
            func speed(_ kib: Int) -> String {
                if kib == 0 { return "∞" }
                if kib.isMultiple(of: 1024) { return "\((kib / 1024).formatted()) MiB/s" }
                return "\(kib.formatted()) KiB/s"
            }
            return "\(name) · ↓ \(speed(download))  ↑ \(speed(upload))"
        }
    }

    var selected = "automatic"
    var current = "automatic"
    var pauseUntil = 0
    var limitUntil = 0
    var downloadBps = 0
    var uploadBps = 0
    var choices: [Choice] = []

    func choice(_ key: String) -> Choice? { choices.first { $0.key == key } }

    var currentName: String { choice(current)?.name ?? "Settings and Schedule" }
}

extension GUIState {
    var effectiveBandwidth: SwellBandwidth {
        guard !bandwidthState.isEmpty,
              let value = try? JSONDecoder().decode(SwellBandwidth.self, from: Data(bandwidthState.utf8))
        else { return SwellBandwidth() }
        return value
    }
}

struct SwellProfileDraft {
    var download: String
    var upload: String

    var limits: (download: Int, upload: Int)? {
        guard let down = ScheduleDraft.rate(download), let up = ScheduleDraft.rate(upload) else { return nil }
        return (down, up)
    }
}

@MainActor enum SwellProfiles {
    private typealias Item = LibraryCommands.Item
    private enum Duration: String, CaseIterable {
        case quarter = "15m", hour = "1h", tomorrow

        var title: String {
            switch self {
            case .quarter: "For 15 Minutes"
            case .hour: "For 1 Hour"
            case .tomorrow: "Until Tomorrow"
            }
        }
    }

    nonisolated static func time(_ seconds: Int) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        return date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
                              time: .shortened)
    }

    static func current(_ store: GUIStore) -> String { store.state.effectiveBandwidth.current }

    // A native menu can remain open across a poll or library restore.
    // Revalidate its identities and any deadlines it intends to cancel.
    private static func send(_ payload: [String: Any], store: GUIStore, operation: String,
                             targets: LibraryTargets? = nil, check: (Torrent) -> Bool = { _ in true }) {
        guard SwellStoreLifetime.active(store) else { return }
        var ids: [Int] = []
        if operation == "temporary" {
            guard let rows = targets?.resolve(in: store.state.torrents),
                  rows.allSatisfy({ $0.canRevise && check($0) }) else { return }
            ids = rows.map(\.id)
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: payload) else { return }
        store.send(.library(ids, operation, String(decoding: bytes, as: UTF8.self)))
    }

    static func apply(_ key: String, store: GUIStore) {
        guard ["automatic", "unlimited", "balanced", "background", "custom"].contains(key) else { return }
        send(["key": key], store: store, operation: "profile")
    }

    @discardableResult
    static func save(_ draft: SwellProfileDraft, store: GUIStore, activate: Bool,
                     replacing previous: SwellBandwidth.Choice? = nil) -> String? {
        guard SwellStoreLifetime.active(store) else { return "The library has closed." }
        guard let limits = draft.limits else { return "Check the download and upload limits." }
        if let previous, store.state.effectiveBandwidth.choice("custom") != previous {
            return "Custom changed. Reopen this panel to review the new limits."
        }
        send(["key": "custom", "download": limits.download, "upload": limits.upload,
              "saveOnly": !activate], store: store, operation: "profile")
        let applied = store.state.effectiveBandwidth
        guard let saved = applied.choice("custom"), saved.download == limits.download,
              saved.upload == limits.upload,
              !activate || (applied.selected == "custom" && applied.limitUntil == 0) else {
            return "Swell could not apply these changes. Try again."
        }
        return nil
    }

    private static func durations(store: GUIStore, targets: LibraryTargets?,
                                  choice: SwellBandwidth.Choice? = nil) -> [Item] {
        Duration.allCases.map { duration in
            Item(title: duration.title) {
                if let choice, store.state.effectiveBandwidth.choice(choice.key) != choice { return }
                let key = choice?.key
                var payload = ["action": key == nil ? "pause" : "limit", "duration": duration.rawValue]
                payload["key"] = key
                send(payload, store: store, operation: targets == nil ? "temporaryAll" : "temporary", targets: targets) {
                    key != nil || $0.canPause || $0.timers.pauseUntil > 0
                }
            }
        }
    }

    private static func limits(_ snapshot: SwellBandwidth, store: GUIStore, targets: LibraryTargets?) -> Item {
        let entries = snapshot.choices.map { choice in
            Item(title: choice.label, children: durations(store: store, targets: targets, choice: choice))
        }
        return Item(title: "Temporary Speed Limits", symbol: "timer", enabled: !entries.isEmpty,
                    children: entries)
    }

    static func menu(store: GUIStore, temporaryOnly: Bool = false) -> LibraryCommands.Item {
        let snapshot = store.state.effectiveBandwidth
        var entries: [Item] = []
        if snapshot.limitUntil > 0 {
            entries.append(Item(title: "\(snapshot.currentName) until \(time(snapshot.limitUntil))", enabled: false))
            entries.append(Item(title: "End Temporary Speed Limits") {
                let live = store.state.effectiveBandwidth
                guard live.limitUntil == snapshot.limitUntil, live.current == snapshot.current,
                      live.choice(live.current) == snapshot.choice(snapshot.current) else { return }
                send(["action": "endLimit"], store: store, operation: "temporaryAll")
            })
            entries.append(.divider)
        }
        func choice(_ name: String, key: String) -> Item {
            Item(title: name, selection: key == snapshot.selected ? .on : .off) {
                guard store.state.effectiveBandwidth.choice(key) == snapshot.choice(key) else { return }
                apply(key, store: store)
            }
        }
        if !temporaryOnly {
            entries.append(choice("Use Settings and Schedule", key: "automatic"))
            for option in snapshot.choices { entries.append(choice(option.label, key: option.key)) }
            if snapshot.choice("custom") != nil {
                entries.append(Item(title: "Edit Custom Profile…") {
                    SwellCustomProfilePanel.open(store: store)
                })
            }
            entries.append(.divider)
        }
        entries.append(limits(snapshot, store: store, targets: nil))
        entries.append(Item(title: "Pause All Temporarily", symbol: "pause.circle",
                            children: durations(store: store, targets: nil)))
        if snapshot.pauseUntil > 0 {
            entries.append(Item(title: "Paused until \(time(snapshot.pauseUntil))", enabled: false))
            entries.append(Item(title: "End App-Wide Pause") {
                guard store.state.effectiveBandwidth.pauseUntil == snapshot.pauseUntil else { return }
                send(["action": "endPause"], store: store, operation: "temporaryAll")
            })
        }
        return Item(title: temporaryOnly ? "Temporary Controls" : "Bandwidth",
                    symbol: temporaryOnly ? "timer" : "speedometer", children: entries)
    }

    static func selection(_ rows: [Torrent], store: GUIStore) -> LibraryCommands.Item {
        let pausable = rows.filter { $0.canPause || $0.timers.pauseUntil > 0 }
        let held = rows.filter { $0.timers.pauseUntil > 0 }
        let limited = rows.filter { $0.timers.limitUntil > 0 }
        var entries: [Item] = []
        if !pausable.isEmpty {
            entries.append(Item(title: "Pause Temporarily", symbol: "pause.circle",
                                children: durations(store: store, targets: LibraryTargets(pausable))))
        }
        if !held.isEmpty {
            if rows.count == 1, let row = rows.first {
                entries.append(Item(title: "Paused until \(time(row.timers.pauseUntil))", enabled: false))
            }
            let reviewed = LibraryTargets(held)
            let deadlines = held.reduce(into: [Int: Int]()) { $0[$1.id] = $1.timers.pauseUntil }
            entries.append(Item(title: "Keep Paused") {
                let now = Int(Date().timeIntervalSince1970)
                guard SwellStoreLifetime.active(store), let live = reviewed.resolve(in: store.state.torrents),
                      live.allSatisfy({ $0.canRevise && $0.timers.pauseUntil > now &&
                          deadlines[$0.id] == $0.timers.pauseUntil }) else { return }
                store.send(.library(live.map(\.id), "pause"))
            })
        }
        entries.append(limits(store.state.effectiveBandwidth, store: store, targets: LibraryTargets(rows)))
        if !limited.isEmpty {
            if rows.count == 1, let row = rows.first {
                entries.append(Item(title: "Limited until \(time(row.timers.limitUntil))", enabled: false))
            }
            let reviewed = LibraryTargets(limited)
            let previous = limited.reduce(into: [Int: (Int, Int, Int)]()) {
                $0[$1.id] = ($1.timers.limitUntil, $1.timers.download, $1.timers.upload)
            }
            entries.append(Item(title: "End Temporary Speed Limits") {
                send(["action": "endLimit"], store: store, operation: "temporary", targets: reviewed) { row in
                    guard let prior = previous[row.id] else { return false }
                    return prior == (row.timers.limitUntil, row.timers.download, row.timers.upload)
                }
            })
        }
        return Item(title: "Temporary Controls", symbol: "clock",
                    enabled: !rows.isEmpty && rows.allSatisfy(\.canRevise), children: entries)
    }
}

@MainActor private final class SwellCustomProfilePanel: NSObject, NSWindowDelegate {
    private static var current: SwellCustomProfilePanel?
    private let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow],
                                backing: .buffered, defer: false)

    private weak var owner: GUIStore?

    static func open(store: GUIStore) {
        guard SwellStoreLifetime.active(store), let choice = store.state.effectiveBandwidth.choice("custom") else { return }
        if let current, current.owner === store {
            current.panel.makeKeyAndOrderFront(nil)
            return
        }
        current?.panel.close()
        let editor = SwellCustomProfilePanel()
        current = editor
        editor.owner = store
        NotificationCenter.default.addObserver(editor, selector: #selector(storeClosed(_:)),
                                               name: .swellStoreClosing, object: store)
        let draft = SwellProfileDraft(download: String(choice.download), upload: String(choice.upload))
        let view = SwellCustomProfileEditor(draft: draft) { [weak editor] in
            editor?.panel.close()
        } save: { [weak editor, weak store] draft, activate in
            guard let editor, let store, current === editor else { return "The editor has closed." }
            let issue = SwellProfiles.save(draft, store: store, activate: activate, replacing: choice)
            if issue == nil { editor.panel.close() }
            return issue
        }
        let host = NSHostingController(rootView: view.neutralInitialFocus())
        editor.panel.title = "Custom Bandwidth Profile"
        editor.panel.isReleasedWhenClosed = false
        editor.panel.delegate = editor
        editor.panel.contentViewController = host
        editor.panel.setContentSize(host.view.fittingSize)
        editor.panel.center()
        editor.panel.makeKeyAndOrderFront(nil)
    }

    @objc private func storeClosed(_ notification: Notification) { panel.close() }

    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        if Self.current === self { Self.current = nil }
    }
}

private struct SwellCustomProfileEditor: View {
    @SwiftUI.State var draft: SwellProfileDraft
    let cancel: () -> Void
    let save: (SwellProfileDraft, Bool) -> String?
    @SwiftUI.State private var problem: String?

    private func field(_ name: String, value: Binding<String>) -> some View {
        HStack {
            Text(name)
            Spacer()
            TextField(name, text: value)
                .labelsHidden().accessibilityLabel("\(name) in KiB per second")
                .monospacedDigit().multilineTextAlignment(.trailing).frame(width: 120)
            Text("KiB/s").foregroundStyle(.secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            field("Download", value: $draft.download)
            field("Upload", value: $draft.upload)
            Group {
                if draft.limits == nil {
                    Text("Use whole numbers from 0 to \(ScheduleDraft.maxRate.formatted()) KiB/s.")
                        .foregroundStyle(.red)
                } else if let problem {
                    Text(problem).foregroundStyle(.red)
                } else {
                    Text("Zero means unlimited. Save updates the Custom profile. Save and Use also selects it for all transfers.")
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(2, reservesSpace: true)
            Divider()
            HStack {
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save and Use") { problem = save(draft, true) }.disabled(draft.limits == nil)
                Button("Save") { problem = save(draft, false) }.disabled(draft.limits == nil)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 400, alignment: .leading)
    }
}
