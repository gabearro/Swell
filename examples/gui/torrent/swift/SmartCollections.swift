import AppKit
import SwiftUI

/// Store the user's criteria only. Match against the current bridge snapshot
/// so a saved collection never holds member names, tracker URLs or peer data.
struct SmartCollection: Identifiable, Codable, Equatable {
    enum Traffic: String, Codable, CaseIterable {
        case any = "Any", active = "Transferring", receiving = "Receiving", sending = "Sending", quiet = "No traffic"
    }

    enum Copies: String, Codable, CaseIterable {
        case any = "Any", unknown = "Unknown", atLeast = "At least", below = "Fewer than", exactly = "Exactly"
        var needsNumber: Bool { self != .any && self != .unknown }
    }

    enum Ratio: String, Codable, CaseIterable {
        case any = "Any", atLeast = "At least", below = "Below"
    }

    enum LastTransfer: String, Codable, CaseIterable {
        case any = "Any", never = "None recorded", within = "Within", inactive = "Inactive for at least"
        var timed: Bool { self == .within || self == .inactive }
    }

    enum Unit: String, Codable, CaseIterable {
        case minutes, hours, days, weeks
        var seconds: TimeInterval {
            switch self {
            case .minutes: 60
            case .hours: 3600
            case .days: 86_400
            case .weeks: 604_800
            }
        }
    }

    var id = UUID()
    var name = ""
    var matchAny = false
    var status = LibraryFilter.all
    var traffic = Traffic.any
    var availability = Copies.any
    var copies = 1
    var folder = ""
    var ratio = Ratio.any
    var threshold = 1.0
    var lastTransfer = LastTransfer.any
    var duration = 1
    var unit = Unit.days

    var timeLimit: TimeInterval? { lastTransfer.timed ? Double(duration) * unit.seconds : nil }

    private func trafficMatches(_ row: Torrent) -> Bool {
        switch traffic {
        case .any: true
        case .active: row.downloadRate > 0 || row.uploadRate > 0
        case .receiving: row.downloadRate > 0
        case .sending: row.uploadRate > 0
        case .quiet: row.downloadRate <= 0 && row.uploadRate <= 0
        }
    }

    private func copiesMatch(_ count: Int) -> Bool {
        switch availability {
        case .any: true
        case .unknown: count < 0
        case .atLeast: count >= copies
        case .below: count >= 0 && count < copies
        case .exactly: count == copies
        }
    }

    private func ratioMatches(_ value: Double) -> Bool {
        guard value.isFinite && value >= 0 else { return false }
        return ratio == .atLeast ? value >= threshold : value < threshold
    }

    private func timeMatches(_ timestamp: TimeInterval, now: TimeInterval) -> Bool {
        if lastTransfer == .never { return timestamp <= 0 }
        guard let timeLimit, timestamp.isFinite, timestamp > 0 else { return false }
        let expired = now >= timestamp + timeLimit
        return lastTransfer == .inactive ? expired : !expired
    }

    /// Compare complete path components without enumerating the folder or
    /// waking a sleeping drive. A missing drive can still match its saved path.
    private static func folderPath(_ value: String) -> String? {
        guard value.hasPrefix("/") || value == "~" || value.hasPrefix("~/"),
              !value.contains("://"), value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let expanded = (value as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
    }

    private func folderMatches(_ value: String) -> Bool {
        guard let path = Self.folderPath(value) else { return false }
        return folder == "/" || path == folder || path.hasPrefix(folder + "/")
    }

    func matches(_ row: Torrent, now: TimeInterval = Date.now.timeIntervalSince1970) -> Bool {
        matches(row, now: now, inFolder: { folderMatches(row.downloadDir) })
    }

    /// Many torrents share one destination. Normalize it once per pass on
    /// the editor preview or list, without retaining paths between updates.
    func matches(_ row: Torrent, now: TimeInterval, folders: inout [String: Bool]) -> Bool {
        matches(row, now: now) {
            if let cached = folders[row.downloadDir] { return cached }
            let result = folderMatches(row.downloadDir)
            folders[row.downloadDir] = result
            return result
        }
    }

    private func matches(_ row: Torrent, now: TimeInterval, inFolder: () -> Bool) -> Bool {
        // For "any" a single hit decides the result. For "all" a single miss
        // does. Skip unused criteria for both modes.
        if status != .all, (row.state == status.state) == matchAny { return matchAny }
        if traffic != .any, trafficMatches(row) == matchAny { return matchAny }
        if availability != .any, copiesMatch(row.observedCopies) == matchAny { return matchAny }
        if ratio != .any, ratioMatches(row.ratio) == matchAny { return matchAny }
        if lastTransfer != .any, timeMatches(row.lastActivityAt, now: now) == matchAny { return matchAny }
        if !folder.isEmpty, inFolder() == matchAny { return matchAny }
        return !matchAny
    }

    /// Keep sorted offsets when a live counter stays on the same side of its
    /// boundary. Avoid normalizing paths on every rate publication.
    func sameMembership(_ a: Torrent, _ b: Torrent, now: TimeInterval) -> Bool {
        (status == .all || a.state == b.state) &&
        (traffic == .any || trafficMatches(a) == trafficMatches(b)) &&
        (availability == .any || copiesMatch(a.observedCopies) == copiesMatch(b.observedCopies)) &&
        (ratio == .any || ratioMatches(a.ratio) == ratioMatches(b.ratio)) &&
        (lastTransfer == .any || timeMatches(a.lastActivityAt, now: now) == timeMatches(b.lastActivityAt, now: now)) &&
        (folder.isEmpty || a.downloadDir == b.downloadDir)
    }

    var hasConditions: Bool {
        status != .all || traffic != .any || availability != .any || ratio != .any ||
        lastTransfer != .any || !folder.isEmpty
    }

    var normalized: Self? {
        var item = self
        item.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasConditions, !item.name.isEmpty, item.name.unicodeScalars.count <= 64,
              item.name.rangeOfCharacter(from: .controlCharacters) == nil,
              !item.name.contains("://"), !item.name.localizedCaseInsensitiveContains("magnet:?"),
              copies >= 0, threshold.isFinite, threshold >= 0, duration > 0 else { return nil }
        if !folder.isEmpty {
            guard let path = Self.folderPath(folder) else { return nil }
            item.folder = path
        }
        return item
    }

    static let storageKey = "Swell.smartCollections.v1"

    // Keep these as ordinary editable predicates. An explicitly empty
    // collection list (including a restored backup) stays empty forever.
    private static let starterCollections = [
        Self(id: UUID(uuidString: "9DFA86D5-7CAB-4F58-9ADC-5607D8ABD083")!,
             name: "Transferring", traffic: .active),
        Self(id: UUID(uuidString: "F3B71D98-3956-4BD6-A75B-0B9CA7F476C6")!,
             name: "Quiet Downloads", status: .downloading, traffic: .quiet),
        Self(id: UUID(uuidString: "3DF99A01-3872-4EF3-ACCD-269C8848041E")!,
             name: "No Other Seeds Seen", status: .seeding, availability: .exactly, copies: 0)
    ]

    static func validated(_ source: [Self]) -> [Self]? {
        var ids = Set<UUID>()
        var names = Set<String>()
        var results: [Self] = []
        for raw in source {
            guard let item = raw.normalized, ids.insert(item.id).inserted,
                  names.insert(item.name.lowercased()).inserted else { return nil }
            results.append(item)
        }
        return results
    }

    static func decode(_ data: Data) -> [Self]? {
        guard let source = try? JSONDecoder().decode([Self].self, from: data) else { return nil }
        return validated(source)
    }

    static func load(_ defaults: UserDefaults?) -> [Self] {
        guard let defaults else { return [] }
        guard let stored = defaults.object(forKey: storageKey) else { return starterCollections }
        return (stored as? Data).flatMap(decode) ?? []
    }
}

/// Kept with the menu's pinned snapshot. No live activity counters belong in
/// this value, even when two collections currently match the same transfers.
struct SmartCollectionMenuState: Equatable {
    let items: [SmartCollection]
    let selectedID: UUID?

    @MainActor init(_ controls: TorrentLibraryControls) {
        items = controls.smartCollections
        selectedID = controls.collectionID
    }

    var selected: SmartCollection? { items.first { $0.id == selectedID } }
}

extension TorrentLibraryControls {
    /// Resolve a retained menu item against the latest collection list.
    /// Never treat a deleted collection as a new draft, or replace a sheet.
    @discardableResult
    func beginCollectionEditor(_ id: UUID? = nil) -> Bool {
        guard editor == nil, collectionEditor == nil, !showCommandPalette, !showSearch else { return false }
        if let id {
            guard let item = smartCollections.first(where: { $0.id == id }) else { return false }
            collectionEditor = item
        } else {
            collectionEditor = SmartCollection(status: filter)
        }
        return true
    }

    /// Only commit the version shown in the editor. An imported library can
    /// replace or remove a collection while the sheet still owns a draft.
    @discardableResult
    func editCollection(_ original: SmartCollection?, to replacement: SmartCollection?) -> Bool {
        var items = smartCollections
        if let original {
            guard let index = items.firstIndex(of: original) else { return false }
            if let replacement {
                guard replacement.id == original.id else { return false }
                items[index] = replacement
            } else {
                items.remove(at: index)
            }
        } else if let replacement {
            items.append(replacement)
        } else { return false }
        return setSmartCollections(items)
    }
}

struct SmartCollectionMenu: View {
    let controls: TorrentLibraryControls
    let state: SmartCollectionMenuState

    var body: some View {
        Menu("Smart Collections") {
            if !state.items.isEmpty {
                Picker("Collection", selection: Binding(get: { state.selectedID }, set: { id in
                    if let id { controls.showCollection(id) }
                    else { controls.collectionID = nil }
                })) {
                    Text("No Collection Filter").tag(UUID?.none)
                    ForEach(state.items) { item in Text(item.name).tag(Optional(item.id)) }
                }
                .pickerStyle(.inline)
                Divider()
            }
            Button("New Smart Collection…") { controls.beginCollectionEditor() }
            if let selected = state.selected {
                Button("Edit “\(selected.name)”…") {
                    controls.beginCollectionEditor(selected.id)
                }
            }
        }
    }
}

struct SmartCollectionEditor: View {
    @ObservedObject var controls: TorrentLibraryControls
    let selectOnCreation: Bool
    @SwiftUI.State private var original: SmartCollection?
    private var editing: Bool { original != nil }
    @Environment(\.dismiss) private var dismiss
    @StateObject private var panels = TorrentPanels()
    @SwiftUI.State private var draft: SmartCollection
    @SwiftUI.State private var copies: String
    @SwiftUI.State private var ratio: String
    @SwiftUI.State private var duration: String
    @SwiftUI.State private var removing = false
    @SwiftUI.State private var preview: Int?

    init(controls: TorrentLibraryControls, item: SmartCollection, selectOnCreation: Bool = true) {
        self.controls = controls
        self.selectOnCreation = selectOnCreation
        let previous = controls.smartCollections.contains { $0.id == item.id } ? item : nil
        _original = SwiftUI.State(initialValue: previous)
        _draft = SwiftUI.State(initialValue: item)
        _copies = SwiftUI.State(initialValue: String(item.copies))
        _ratio = SwiftUI.State(initialValue: String(item.threshold))
        _duration = SwiftUI.State(initialValue: String(item.duration))
    }

    private var candidate: SmartCollection {
        var item = draft
        item.copies = item.availability.needsNumber ? Int(copies) ?? -1 : 1
        item.threshold = item.ratio != .any ? Double(ratio.replacingOccurrences(of: ",", with: ".")) ?? -1 : 1
        item.duration = item.lastTransfer.timed ? Int(duration) ?? 0 : 1
        return item
    }

    private var problem: String? {
        let item = candidate
        if let original, !controls.smartCollections.contains(original) {
            return "This collection changed. Reopen it to edit."
        }
        if !item.hasConditions { return "Choose at least one condition." }
        if item.copies < 0 { return "Enter a whole number of copies, zero or more." }
        if item.duration <= 0 { return "Enter a whole number of minutes, hours, days or weeks above zero." }
        if !item.threshold.isFinite || item.threshold < 0 { return "Enter a ratio of zero or more." }
        guard let value = item.normalized else { return "Use a name of 1–64 characters without links." }
        if controls.smartCollections.contains(where: {
            $0.id != value.id && $0.name.lowercased() == value.name.lowercased()
        }) { return "A collection already has that name." }
        return nil
    }

    private func save() {
        guard problem == nil, let value = candidate.normalized,
              controls.editCollection(original, to: value) else { return }
        if !editing && selectOnCreation {
            controls.query = ""
            controls.showCollection(value.id)
        }
        dismiss()
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.title = "Choose Download Folder"
        panel.prompt = "Choose"
        panels.present(panel) { url in draft.folder = url.path }
    }

    private var conditions: some View {
        Section {
            Picker("Status", selection: $draft.status) {
                ForEach(LibraryFilter.allCases, id: \.self) { item in
                    Text(item == .all ? "Any" : item.rawValue).tag(item)
                }
            }
            Picker("Activity", selection: $draft.traffic) {
                ForEach(SmartCollection.Traffic.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            HStack {
                Picker("Available copies", selection: $draft.availability) {
                    ForEach(SmartCollection.Copies.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if draft.availability.needsNumber {
                    TextField("Copies", text: $copies).labelsHidden().frame(width: 65).textFieldStyle(.roundedBorder)
                }
            }
            HStack {
                Picker("Share ratio", selection: $draft.ratio) {
                    ForEach(SmartCollection.Ratio.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if draft.ratio != .any {
                    TextField("Ratio", text: $ratio).labelsHidden().frame(width: 65).textFieldStyle(.roundedBorder)
                }
            }
            HStack {
                Picker("Last transfer", selection: $draft.lastTransfer) {
                    ForEach(SmartCollection.LastTransfer.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if draft.lastTransfer.timed {
                    TextField("Length", text: $duration).labelsHidden().frame(width: 55).textFieldStyle(.roundedBorder)
                    Picker("Time unit", selection: $draft.unit) {
                        ForEach(SmartCollection.Unit.allCases, id: \.self) { unit in
                            Text(Int(duration) == 1 ? String(unit.rawValue.dropLast()) : unit.rawValue).tag(unit)
                        }
                    }.labelsHidden()
                }
            }
            HStack(spacing: 8) {
                Text("Location").fixedSize()
                Spacer(minLength: 4)
                Text(draft.folder.isEmpty ? "Any folder" : draft.folder)
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(draft.folder)
                if !draft.folder.isEmpty {
                    Button { draft.folder = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Clear folder")
                }
                Button("Choose…", action: chooseFolder).fixedSize()
            }
        } footer: {
            Text("Swell counts other peers with complete copies. Choose Unknown or None recorded to find missing observations. Locations include subfolders.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(editing ? "Edit Smart Collection" : "New Smart Collection").font(.headline).padding(.top, 18)
            Form {
                Section {
                    TextField("Name", text: $draft.name)
                    Picker("Match", selection: $draft.matchAny) {
                        Text("All conditions").tag(false)
                        Text("Any condition").tag(true)
                    }
                }
                conditions
            }
            .formStyle(.grouped)
            .frame(minHeight: 240, idealHeight: 422, maxHeight: 422)
            HStack {
                if editing {
                    Button("Delete…", role: .destructive) { removing = true }
                        .alert("Delete this smart collection?", isPresented: $removing) {
                            Button("Cancel", role: .cancel) {}
                            Button("Delete", role: .destructive) {
                                controls.editCollection(original, to: nil)
                                dismiss()
                            }
                        } message: { Text("All transfers and files will stay in place.") }
                }
                Spacer()
                if let problem {
                    Text(problem).foregroundStyle(.secondary).font(.callout)
                } else if let preview {
                    Text(preview == 1 ? "1 matching torrent" : "\(preview.formatted()) matching torrents")
                        .foregroundStyle(.secondary).font(.callout).monospacedDigit()
                }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).disabled(problem != nil)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 18)
        }
        .frame(width: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(TorrentPanelAnchor(panels: panels).frame(width: 0, height: 0))
        .neutralInitialFocus()
        .task(id: candidate.normalized) {
            preview = nil
            guard let item = candidate.normalized else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            preview = controls.index.matchingCount(item)
        }
    }
}
