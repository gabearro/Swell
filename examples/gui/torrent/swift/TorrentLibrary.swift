import SwiftUI

extension Torrent {
    var transitionPending: Bool { !pendingAction.isEmpty }
    var canRevise: Bool { !changingLocation && !transitionPending }
    var canPause: Bool {
        guard !transitionPending else { return false }
        return state == "downloading" || state == "seeding" || state == "selected" || state == "idle" ||
            state == "checking" || state == "queued" || state == "waiting"
    }
}

enum LibraryFilter: String, CaseIterable, Codable {
    case all = "All Torrents", downloading = "Downloading", seeding = "Seeding"
    case queued = "Queued", paused = "Paused", checking = "Checking", moving = "Moving"
    case selected = "Selection Complete", idle = "No Files Selected"
    case waiting = "Waiting for Drive", error = "Errors"

    var state: String {
        switch self {
        case .selected: "selected"
        case .idle: "idle"
        case .waiting: "waiting"
        case .error: "error"
        default: rawValue.lowercased()
        }
    }

    var symbol: String {
        switch self {
        case .all: "tray.full"
        case .downloading: "arrow.down.circle"
        case .seeding: "arrow.up.circle"
        case .selected: "checkmark.circle"
        case .idle: "minus.circle"
        case .paused: "pause.circle"
        case .checking: "checkmark.shield"
        case .queued: "clock"
        case .moving: "folder.badge.gearshape"
        case .waiting: "externaldrive.badge.exclamationmark"
        case .error: "exclamationmark.triangle"
        }
    }
}

enum LibraryOrder: String, CaseIterable {
    case queue = "Queue Order", added = "Recently Added", name = "Name"
    case progress = "Progress", speed = "Transfer Speed", status = "Status", size = "Size"
    case download = "Download Speed", upload = "Upload Speed", eta = "Time Remaining"
    case peers = "Peers", ratio = "Ratio", tags = "Tags"

    var ascending: Bool {
        switch self {
        case .queue, .name, .status, .eta, .tags: true
        default: false
        }
    }
}

extension Torrent {
    var estimatedSeconds: Double {
        guard !eta.isEmpty, downloadRate > 0 else { return .infinity }
        return max(0, wantedRemaining) / downloadRate
    }
}

/// Keep the order separate from the live transfer values. A status update can
/// reuse the row IDs and offsets while the visible cells read the latest values.
struct LibraryIndex {
    /// Arrays of transfer values use copy-on-write. While we keep the prior
    /// snapshot, a mutation must obtain different backing storage. Compare
    /// only inside the pointer scopes, never across releases of a snapshot.
    static func sharesStorage<Element>(_ lhs: [Element], _ rhs: [Element]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    struct Row: Identifiable {
        let id: Int
        let offset: Int
        let groups: String
    }

    private struct Criteria: Equatable {
        let order: LibraryOrder
        let reversed: Bool
        let term: String
        let filter: LibraryFilter
        let group: LibraryGroup
        let rules: [LibraryRule]
        let collection: SmartCollection?
        let locale: String

        func sameGroupInputs(_ previous: Torrent, _ current: Torrent) -> Bool {
            previous.id == current.id && previous.tags == current.tags &&
                (rules.isEmpty || (previous.name == current.name && previous.downloadDir == current.downloadDir &&
                    previous.trackerHosts == current.trackerHosts))
        }

        func includes(_ item: Torrent, tags: [String], state: String, now: TimeInterval,
                      folders: inout [String: Bool]) -> Bool {
            group.includes(tags) && (filter == .all || item.state == state) &&
                collection?.matches(item, now: now, folders: &folders) != false &&
                LibraryIndex.matches(item, tags: tags, term: term)
        }

        func sameMembership(_ previous: Torrent, _ current: Torrent, state: String, now: TimeInterval) -> Bool {
            guard sameGroupInputs(previous, current) else { return false }
            if filter != .all {
                if previous.state != state { return current.state != state }
                if current.state != state { return false }
            }
            if let collection, !collection.sameMembership(previous, current, now: now) { return false }
            return term.isEmpty || (previous.name == current.name && previous.infoHash == current.infoHash)
        }

        /// Use the same ordering for full sorts and individual moves.
        func precedes(_ first: Row, _ second: Row, in torrents: [Torrent]) -> Bool {
            let (lhs, rhs) = reversed ? (second, first) : (first, second)
            let a = lhs.offset
            let b = rhs.offset
            switch order {
            case .queue:
                if torrents[a].queuePosition != torrents[b].queuePosition {
                    return torrents[a].queuePosition < torrents[b].queuePosition
                }
                return lhs.id < rhs.id
            case .name:
                let comparison = torrents[a].name.localizedStandardCompare(torrents[b].name)
                if comparison != .orderedSame { return comparison == .orderedAscending }
            case .download:
                if torrents[a].downloadRate != torrents[b].downloadRate {
                    return torrents[a].downloadRate > torrents[b].downloadRate
                }
            case .upload:
                if torrents[a].uploadRate != torrents[b].uploadRate {
                    return torrents[a].uploadRate > torrents[b].uploadRate
                }
            case .size:
                if torrents[a].totalSize != torrents[b].totalSize { return torrents[a].totalSize > torrents[b].totalSize }
            case .status:
                let comparison = torrents[a].activityLabel.localizedStandardCompare(torrents[b].activityLabel)
                if comparison != .orderedSame { return comparison == .orderedAscending }
            case .eta:
                let seconds = torrents[a].estimatedSeconds, other = torrents[b].estimatedSeconds
                if seconds.isFinite != other.isFinite { return first.offset == (seconds.isFinite ? a : b) }
                if seconds != other { return seconds < other }
            case .peers:
                if torrents[a].peerCount != torrents[b].peerCount { return torrents[a].peerCount > torrents[b].peerCount }
            case .ratio:
                if torrents[a].ratio != torrents[b].ratio { return torrents[a].ratio > torrents[b].ratio }
            case .tags:
                let comparison = lhs.groups.localizedStandardCompare(rhs.groups)
                if comparison != .orderedSame { return comparison == .orderedAscending }
            case .speed:
                let left = torrents[a].downloadRate + torrents[a].uploadRate
                let right = torrents[b].downloadRate + torrents[b].uploadRate
                if left != right { return left > right }
            case .progress:
                if torrents[a].sidebarProgress != torrents[b].sidebarProgress {
                    return torrents[a].sidebarProgress > torrents[b].sidebarProgress
                }
            case .added: return lhs.offset > rhs.offset
            }
            return lhs.id > rhs.id
        }

        func sameSortValue(_ previous: Torrent, _ current: Torrent) -> Bool {
            switch order {
            case .queue: return previous.queuePosition == current.queuePosition
            case .added: return true
            case .name: return previous.name == current.name
            case .progress: return previous.sidebarProgress == current.sidebarProgress
            case .download: return previous.downloadRate == current.downloadRate
            case .upload: return previous.uploadRate == current.uploadRate
            case .size: return previous.totalSize == current.totalSize
            case .status: return previous.activityLabel == current.activityLabel
            case .eta: return previous.estimatedSeconds == current.estimatedSeconds
            case .peers: return previous.peerCount == current.peerCount
            case .ratio: return previous.ratio == current.ratio
            case .tags: return true // Group membership was already checked.
            case .speed:
                return previous.downloadRate + previous.uploadRate == current.downloadRate + current.uploadRate
            }
        }
    }

    private var criteria: Criteria?
    private var previous: [Torrent] = []
    private var cached: [Row] = []
    private var collectionTime: TimeInterval = 0
    private(set) var nextCollectionChange: TimeInterval?
    private(set) var labels: [String] = []
    private(set) var stateCounts: [String: Int] = [:]
    private(set) var groupCounts: [LibraryGroup: Int] = [:]
    private var pauseCandidates = 0
    private var resumeCandidates = 0
    var canPause: Bool { pauseCandidates > 0 }
    var canResume: Bool { resumeCandidates > 0 }
    private(set) var torrentIDs: Set<Int> = []
    private var offsets: [Int: Int] = [:]
    private(set) var matchingIDs: Set<Int> = []
    // At most one large batch, owned by this window's current projection.
    // The pinned menu retains its own immutable targets while it is open.
    var menuBatch: LibraryCommandContext.Batch?

    func represents(_ torrents: [Torrent]) -> Bool { Self.sharesStorage(previous, torrents) }

    /// The toolbar, menu and table all resolve the primary. Keep offsets tied
    /// to the same immutable array as the filtered rows, never to an ID alone.
    func torrent(_ id: Int, in torrents: [Torrent]) -> Torrent? {
        if Self.sharesStorage(previous, torrents), offsets.count == torrents.count {
            return offsets[id].map { torrents[$0] }
        }
        guard let index = torrents.indices.first(where: { torrents[$0].id == id }) else { return nil }
        return torrents[index]
    }

    func entries(_ ids: Set<Int>, in torrents: [Torrent]) -> [Torrent] {
        guard !ids.isEmpty else { return [] }
        if Self.sharesStorage(previous, torrents), offsets.count == torrents.count, ids.count <= 64 {
            return ids.compactMap { offsets[$0] }.sorted().map { torrents[$0] }
        }
        return torrents.indices.compactMap { ids.contains(torrents[$0].id) ? torrents[$0] : nil }
    }

    func ids(for torrents: [Torrent]) -> Set<Int> {
        Self.sharesStorage(previous, torrents) ? torrentIDs : Set(torrents.lazy.map(\.id))
    }

    /// Editing a collection must not replace the live table's cached offsets.
    func matchingCount(_ collection: SmartCollection) -> Int {
        let now = Date.now.timeIntervalSince1970
        var matches = 0, folders: [String: Bool] = [:]
        for offset in previous.indices where collection.matches(previous[offset], now: now, folders: &folders) {
            matches += 1
        }
        return matches
    }

    static func matches(_ torrent: Torrent, tags: [String], term: String) -> Bool {
        term.isEmpty || torrent.name.localizedCaseInsensitiveContains(term) ||
            torrent.infoHash.localizedCaseInsensitiveContains(term) ||
            tags.contains { $0.localizedCaseInsensitiveContains(term) }
    }

    private mutating func updateCounts(_ item: Torrent, by amount: Int) {
        stateCounts[item.state, default: 0] += amount
        if stateCounts[item.state] == 0 { stateCounts.removeValue(forKey: item.state) }
        if item.canPause { pauseCandidates += amount }
        if item.state == "paused" && !item.transitionPending { resumeCandidates += amount }
    }

    private mutating func scheduleNext(_ torrents: [Torrent], interval: TimeInterval, now: TimeInterval) {
        var next = TimeInterval.infinity
        for offset in torrents.indices {
            let timestamp = torrents[offset].lastActivityAt
            let change = timestamp + interval
            if timestamp > 0 && change > now && change < next { next = change }
        }
        nextCollectionChange = next.isFinite ? next : nil
    }

    private func position(_ row: Row, in torrents: [Torrent], criteria: Criteria) -> Int {
        var low = 0, high = cached.count
        while low < high {
            let mid = low + (high - low) / 2
            if criteria.precedes(cached[mid], row, in: torrents) { low = mid + 1 }
            else { high = mid }
        }
        return low
    }

    /// Resolve a live table highlight in the same order used for insertion.
    /// A table displaying an older snapshot must use its own positions.
    func visiblePosition(_ id: Int, in rows: [Row]) -> Int? {
        if Self.sharesStorage(cached, rows), let key = criteria, let offset = offsets[id],
           key.order != .tags, matchingIDs.contains(id) {
            let row = Row(id: id, offset: offset, groups: "")
            let index = position(row, in: previous, criteria: key)
            if rows.indices.contains(index), rows[index].id == id { return index }
        }
        return rows.firstIndex { $0.id == id }
    }

    /// The bridge has validated both arrays and every changed offset. Avoid
    /// visiting unrelated rows, including when a speed change moves a result
    /// or a threshold is crossed. Larger batches and edits affecting global
    /// tag counts take the regular comparison path.
    private mutating func apply(_ changed: [Int], in torrents: [Torrent], criteria key: Criteria,
                                now: TimeInterval) -> Bool {
        guard changed.count <= 64, offsets.count == torrents.count else { return false }
        let state = key.filter.state
        var removed: [Int] = [], inserted: [Row] = []
        var folders: [String: Bool] = [:]
        var earliest = nextCollectionChange ?? .infinity
        var movedDeadline = false
        for offset in changed {
            let old = previous[offset], new = torrents[offset]
            guard key.sameGroupInputs(old, new) else { return false }
            if let interval = key.collection?.timeLimit, old.lastActivityAt != new.lastActivityAt {
                if old.lastActivityAt + interval == earliest { movedDeadline = true }
                let change = new.lastActivityAt + interval
                if new.lastActivityAt > 0 && change > now && change < earliest { earliest = change }
            }
            let visible = matchingIDs.contains(old.id)
            let sameMembers = key.sameMembership(old, new, state: state, now: now)
            if sameMembers && (!visible || key.sameSortValue(old, new)) { continue }
            let tags = LibraryGroup.labels(new, rules: key.rules)
            let include = sameMembers ? visible : key.includes(new, tags: tags, state: state, now: now, folders: &folders)
            if include == visible && (!visible || key.sameSortValue(old, new)) { continue }
            let row = Row(id: new.id, offset: offset, groups: tags.joined(separator: ", "))
            if visible {
                let index = position(row, in: previous, criteria: key)
                guard cached.indices.contains(index), cached[index].id == row.id else { return false }
                if include && changed.count == 1 &&
                    (index == 0 || key.precedes(cached[index - 1], row, in: torrents)) &&
                    (index + 1 == cached.count || key.precedes(row, cached[index + 1], in: torrents)) {
                    continue // A sort value changed but this row still fits.
                }
                removed.append(index)
            }
            if include { inserted.append(row) }
        }
        // All guards above precede mutation. Remove old positions together
        // before binary searching against the new ordering.
        for offset in changed where previous[offset].state != torrents[offset].state ||
            previous[offset].pendingAction != torrents[offset].pendingAction {
            updateCounts(previous[offset], by: -1)
            updateCounts(torrents[offset], by: 1)
        }
        for index in removed.sorted(by: >) {
            let prior = cached.remove(at: index)
            if !inserted.contains(where: { $0.id == prior.id }) { matchingIDs.remove(prior.id) }
        }
        for row in inserted {
            let index = position(row, in: torrents, criteria: key)
            cached.insert(row, at: index)
            if !matchingIDs.contains(row.id) { matchingIDs.insert(row.id) }
        }
        if let interval = key.collection?.timeLimit {
            collectionTime = now
            if movedDeadline && earliest == nextCollectionChange { scheduleNext(torrents, interval: interval, now: now) }
            else { nextCollectionChange = earliest.isFinite ? earliest : nil }
        }
        return true
    }

    mutating func rows(_ torrents: [Torrent], order: LibraryOrder, query: String, filter: LibraryFilter,
                       group: LibraryGroup = .all, rules: [LibraryRule] = [], reversed: Bool = false,
                       collection: SmartCollection? = nil, now: TimeInterval = Date.now.timeIntervalSince1970) -> [Row] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let locale = order == .name || order == .tags || order == .status || !term.isEmpty || !rules.isEmpty ? Locale.current.identifier : ""
        let key = Criteria(order: order, reversed: reversed, term: term, filter: filter, group: group, rules: rules,
                           collection: collection, locale: locale)
        // Graphs, selections and detail updates also invalidate this view.
        // Identical query inputs and array storage need no row comparisons.
        let interval = collection?.timeLimit
        let sameCriteria = criteria == key && (interval == nil ||
            (now >= collectionTime && now < (nextCollectionChange ?? .infinity)))
        let sameInput = Self.sharesStorage(previous, torrents)
        if sameCriteria && sameInput { return cached }
        let changes = sameInput ? nil : LibraryRowTransition.changedOffsets(from: previous, to: torrents)
        if !sameInput, let batch = menuBatch, !batch.accepts(changes, from: previous, to: torrents) {
            menuBatch = nil
        }
        if sameCriteria, let changes,
           apply(changes, in: torrents, criteria: key, now: now) {
            previous = torrents
            return cached
        }
        // A paused library can cross an inactivity threshold without any
        // bridge publications. Schedule the earliest change, including rows
        // excluded right now. A backwards clock adjustment also invalidates it.
        nextCollectionChange = nil
        if let interval {
            collectionTime = now
            scheduleNext(torrents, interval: interval, now: now)
        }
        // The global commands apply to the entire library, including filtered
        // rows. Never rescan for these while switching between transfers.
        if !sameInput && (previous.count != torrents.count ||
            torrents.indices.contains(where: { previous[$0].state != torrents[$0].state ||
                                              previous[$0].pendingAction != torrents[$0].pendingAction })) {
            stateCounts.removeAll(keepingCapacity: true)
            pauseCandidates = 0
            resumeCandidates = 0
            for item in torrents { updateCounts(item, by: 1) }
        }
        let state = filter.state
        // A speed or progress change can reorder matches without changing
        // which rows pass the filter. Reuse those offsets and compare sort
        // values only for visible matches, avoiding thousands of text searches.
        let sameMembers = sameCriteria && previous.count == torrents.count &&
            torrents.indices.allSatisfy { key.sameMembership(previous[$0], torrents[$0], state: state, now: now) }
        defer { previous = torrents } // Share the current array's copy-on-write storage.
        if sameMembers {
            if order == .added || cached.allSatisfy({ key.sameSortValue(previous[$0.offset], torrents[$0.offset]) }) {
                return cached
            }
        } else {
            if !sameInput && (previous.count != torrents.count ||
                torrents.indices.contains(where: { previous[$0].id != torrents[$0].id })) {
                offsets.removeAll(keepingCapacity: true)
                offsets.reserveCapacity(torrents.count)
                for position in torrents.indices { offsets[torrents[position].id] = position }
                torrentIDs = Set(offsets.keys)
            }
            cached.removeAll(keepingCapacity: true)
            cached.reserveCapacity(torrents.count)
            var allLabels: [String: String] = [:]
            var totals: [String: Int] = [:]
            var folders: [String: Bool] = [:]
            var untagged = 0
            for rule in rules { allLabels[rule.label.lowercased()] = rule.label }
            // The input is in insertion order. Reverse only the offsets.
            for offset in torrents.indices.reversed() {
                let tags = LibraryGroup.labels(torrents[offset], rules: rules)
                if tags.isEmpty { untagged += 1 }
                for tag in tags {
                    let key = tag.lowercased()
                    allLabels[key] = tag
                    totals[key, default: 0] += 1
                }
                guard key.includes(torrents[offset], tags: tags, state: state, now: now, folders: &folders) else { continue }
                cached.append(Row(id: torrents[offset].id, offset: offset, groups: tags.joined(separator: ", ")))
            }
            groupCounts = [.all: torrents.count, .untagged: untagged]
            for (key, label) in allLabels { groupCounts[.tag(label)] = totals[key] ?? 0 }
            labels = allLabels.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            matchingIDs = cached.count == torrents.count ? torrentIDs : Set(cached.lazy.map(\.id))
        }
        if order == .added {
            if reversed { cached.reverse() }
        } else {
            cached.sort { key.precedes($0, $1, in: torrents) }
        }
        criteria = key
        return cached
    }
}

/// A library ID may be reused after a restore. Pin reviewed commands to the
/// transfer that was present when the menu, panel or confirmation opened.
struct LibraryTransferIdentity: Hashable {
    let id: Int
    let infoHash, addedDate: String

    init(_ item: Torrent) {
        id = item.id
        infoHash = item.infoHash
        addedDate = item.addedDate
    }

    func matches(_ item: Torrent) -> Bool {
        id == item.id && infoHash == item.infoHash && addedDate == item.addedDate
    }
}

struct LibraryTargets: Equatable {
    private let identities: [Int: LibraryTransferIdentity]

    init(_ items: [Torrent]) {
        var result: [Int: LibraryTransferIdentity] = [:]
        for item in items { result[item.id] = LibraryTransferIdentity(item) }
        identities = result.count == items.count ? result : [:]
    }

    func resolve(in torrents: [Torrent]) -> [Torrent]? {
        guard !identities.isEmpty else { return nil }
        var rows: [Torrent] = []
        for offset in torrents.indices {
            guard let target = identities[torrents[offset].id] else { continue }
            let item = torrents[offset]
            guard target.matches(item) else { return nil }
            rows.append(item)
        }
        guard rows.count == identities.count, Set(rows.map(\.id)).count == identities.count else { return nil }
        return rows
    }

    /// Limit panels care about identity and editability only. An indexed
    /// publication can leave the prior answer intact even for a target row.
    func sameAvailability(from old: [Torrent], to new: [Torrent]) -> Bool {
        if LibraryIndex.sharesStorage(old, new) { return true }
        guard let changes = LibraryRowTransition.changedOffsets(from: old, to: new) else { return false }
        return changes.allSatisfy { offset in
            guard let target = identities[old[offset].id] else { return true }
            return target.matches(old[offset]) == target.matches(new[offset]) &&
                old[offset].canRevise == new[offset].canRevise
        }
    }
}

struct TransferRemovalReview: Identifiable {
    let id = UUID()
    let target: LibraryTransferIdentity
    let prompt: String
    private let offset: Int

    init?(_ state: GUIState) {
        guard state.showRemoveConfirm, let position = state.torrents.indices.first(where: {
            state.torrents[$0].id == state.removalTargetId
        }), state.torrents[position].canRevise else { return nil }
        offset = position
        let item = state.torrents[position]
        target = LibraryTransferIdentity(item)
        prompt = removalPrompt([item], item.id, true)
    }

    func available(in state: GUIState) -> Bool {
        guard state.showRemoveConfirm, !state.showAddTorrent, state.removalTargetId == target.id else { return false }
        if state.torrents.indices.contains(offset), state.torrents[offset].id == target.id {
            return target.matches(state.torrents[offset]) && state.torrents[offset].canRevise
        }
        return state.torrents.indices.contains {
            target.matches(state.torrents[$0]) && state.torrents[$0].canRevise
        }
    }

    @MainActor func finish(_ store: GUIStore, confirmed: Bool) {
        guard SwellStoreLifetime.active(store), store.state.showRemoveConfirm, store.state.removalTargetId == target.id
        else { return }
        store.send(confirmed && available(in: store.state) ? .confirmRemove : .hideRemoveConfirm)
    }
}

/// An interrupted SwiftUI alert can disappear without invoking either
/// button. An AppKit sheet reports dismissal even on abort, so the library
/// cannot stay locked behind a confirmation that is no longer visible.
@MainActor final class TransferRemovalPresentation: ObservableObject {
    private(set) var review: TransferRemovalReview?
    private var alert: NSAlert?

    func dismiss() {
        let sheet = alert?.window
        review = nil
        alert = nil
        if let sheet { sheet.sheetParent?.endSheet(sheet, returnCode: .abort) }
    }

    func present(_ store: GUIStore, on window: NSWindow?) {
        dismiss()
        guard SwellStoreLifetime.active(store), store.state.showRemoveConfirm else { return }
        guard let pending = TransferRemovalReview(store.state), pending.available(in: store.state),
              let window, window.attachedSheet == nil else {
            store.send(.hideRemoveConfirm)
            return
        }
        let panel = NSAlert()
        panel.messageText = pending.prompt
        panel.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        panel.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert = panel
        review = pending
        panel.beginSheetModal(for: window) { [weak self, weak store] response in
            guard let self, self.review?.id == pending.id else { return }
            self.review = nil
            self.alert = nil
            if let store { pending.finish(store, confirmed: response == .alertSecondButtonReturn) }
        }
    }
}

/// Retain the identity of an Add sheet across edits. AppKit can deliver a
/// dismissal after the next Finder open has already started another review.
@MainActor final class TorrentAddPresentation: ObservableObject {
    private weak var owner: GUIStore?
    @Published private var token: UUID?

    func update(_ store: GUIStore, visible: Bool) {
        guard owner !== store || (token != nil) != visible else { return }
        owner = store
        token = visible ? UUID() : nil
    }

    func binding(for store: GUIStore, adding: Bool) -> Binding<Bool> {
        let expected = token
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak store] in
            guard let store else { return false }
            return adding && expected != nil && self?.token == expected && self?.owner === store &&
                store.state.showAddTorrent && SwellStoreLifetime.active(store)
        }
        return Binding(get: { current() }, set: { [weak store] visible in
            guard !visible, current() else { return }
            store?.send(.hideAddTorrent)
        })
    }
}

/// The root window only needs presentation state. Rate, peer and piece
/// publications should not rebuild the window or any of its presentations.
struct TorrentDialogs: ViewModifier {
    let store: GUIStore
    let isDark, adding, removing: Bool
    let removalID: Int
    @StateObject private var addPresentation = TorrentAddPresentation()
    @EnvironmentObject private var location: TorrentLocationFlow
    @StateObject private var removal = TransferRemovalPresentation()

    func body(content: Content) -> some View {
        let add = addPresentation.binding(for: store, adding: adding)
        content
            .onReceive(store.$state.map(\.showAddTorrent).removeDuplicates()) { visible in
                addPresentation.update(store, visible: visible)
            }
            .sheet(isPresented: add) { Component_AddTorrentSheet(store: store, isDark: isDark) }
            .onChange(of: removing ? removalID : nil, initial: true) { _, target in
                removal.dismiss()
                guard let target else { return }
                // Allow menu tracking to end and the library's anchor to attach.
                DispatchQueue.main.async {
                    guard store.state.removalTargetId == target, removal.review == nil else { return }
                    removal.present(store, on: location.anchor?.window)
                }
            }
            .onReceive(store.$state.map { [removal] state -> UUID? in
                guard let pending = removal.review, !pending.available(in: state) else { return nil }
                return pending.id
            }.removeDuplicates()) { unavailable in
                guard let unavailable else { return }
                // @Published delivers before GUIStore installs the new rows.
                DispatchQueue.main.async {
                    guard let pending = removal.review, pending.id == unavailable,
                          !pending.available(in: store.state) else { return }
                    removal.dismiss()
                    pending.finish(store, confirmed: false)
                }
            }
            .onDisappear {
                guard let pending = removal.review else { return }
                removal.dismiss()
                pending.finish(store, confirmed: false)
            }
    }
}

/// Keep search and sort controls alive when the sidebar is hidden.
struct TorrentLibraryScope: ViewModifier {
    @StateObject private var controls = TorrentLibraryControls(defaults: .standard)

    func body(content: Content) -> some View {
        content.environmentObject(controls)
            .neutralInitialFocus()
    }
}

struct LibrarySelection: Equatable {
    let id: Int
    let hidden: Bool
    let visible: Set<Int>
    let replacement: Int
    let tracksLibrary: Bool

    init(id: Int, rows: [LibraryIndex.Row], total: Int, selected: Set<Int> = [],
         libraryIDs: Set<Int>? = nil, matchingIDs: Set<Int>? = nil) {
        self.id = id
        tracksLibrary = libraryIDs != nil
        let members = matchingIDs ?? (rows.count == total ? libraryIDs : nil)
        if selected.count > 1 && selected.contains(id) {
            let surviving = members.map { selected == $0 ? selected : selected.intersection($0) }
                ?? Set(rows.lazy.map(\.id).filter { selected.contains($0) })
            visible = surviving
            hidden = !surviving.contains(id)
            replacement = hidden ? rows.first(where: { surviving.contains($0.id) })?.id ?? -1 : id
        } else {
            if let members {
                hidden = id >= 0 && !members.contains(id)
            } else {
                hidden = id >= 0 && !rows.contains { $0.id == id }
            }
            visible = hidden || id < 0 ? [] : [id]
            replacement = hidden ? -1 : id
        }
    }
}

@MainActor
final class TorrentLibraryControls: ObservableObject {
    var history = TransferHistory() {
        didSet {
            let next = history.directions
            if directions != next { directions = next }
        }
    }
    @Published private(set) var directions: Set<HistoryDirection> = []
    @Published var query = ""
    @Published var filter = LibraryFilter.all
    @Published var order: LibraryOrder { didSet { saveOrder() } }
    @Published var reversed: Bool { didSet { saveOrder() } }
    @Published var showSearch = false
    @Published var presentation = LibraryPresentation.split
    @Published var searchFocus = false
    @Published var tableLayout: Bool {
        didSet {
            defaults?.set(tableLayout, forKey: "library.tableLayout")
            presentation = .split
        }
    }
    @Published var compactRows: Bool {
        didSet { defaults?.set(compactRows, forKey: "library.compactRows") }
    }

    private func saveOrder() {
        defaults?.set(["order": order.rawValue, "reversed": reversed], forKey: "library.sort")
    }

    func sort(by order: LibraryOrder, reversed: Bool = false) {
        if self.order != order { self.order = order }
        if self.reversed != reversed { self.reversed = reversed }
    }
    @Published var group = LibraryGroup.all
    @Published private(set) var rules: [LibraryRule]
    @Published private(set) var smartCollections: [SmartCollection]
    @Published var collectionID: UUID?
    @Published var collectionEditor: SmartCollection?
    @Published var paletteSession = CommandPaletteSession.idle
    var commandPalette: CommandPaletteCatalog? { paletteSession.catalog }
    var showCommandPalette: Bool { paletteSession.id != nil }
    @Published var editor: LibraryEditor? {
        didSet { if editor == nil { tagTargets = nil } }
    }
    private var tagTargets: LibraryTargets?
    // Modeless panels own their own drafts. Opening or closing one does
    // not require a redraw of the sidebar and every command.
    var limitPanels: [Set<Int>: TransferLimitsPanel] = [:]
    // A changed primary ID already invalidates the sidebar through GUIStore.
    // Reconciliation mirrors that rendered selection without publishing a
    // second update to every control and menu in the library.
    private(set) var selected: Set<Int> = []
    private let defaults: UserDefaults?
    var index = LibraryIndex()
    private var lastSelection: Int?

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        let saved = defaults?.dictionary(forKey: "library.sort")
        let savedOrder = (saved?["order"] as? String).flatMap(LibraryOrder.init(rawValue:))
        order = savedOrder ?? .queue
        reversed = savedOrder != nil && saved?["reversed"] as? Bool == true
        tableLayout = defaults?.bool(forKey: "library.tableLayout") ?? false
        compactRows = defaults?.bool(forKey: "library.compactRows") ?? false
        rules = LibraryRule.load(defaults)
        smartCollections = SmartCollection.load(defaults)
    }

    func setRules(_ newRules: [LibraryRule]) {
        rules = newRules
        defaults?.set(try? JSONEncoder().encode(newRules), forKey: LibraryRule.storageKey)
    }

    func editTags(_ rows: [Torrent]) {
        guard !rows.isEmpty else { return }
        tagTargets = LibraryTargets(rows)
        editor = .tag(rows.map(\.id))
    }

    func applyTag(_ value: String, to ids: [Int], store: GUIStore) -> Bool {
        guard SwellStoreLifetime.active(store), case .tag(let current) = editor, current == ids,
              let label = LibraryGroup.cleanLabel(value),
              let targets = tagTargets?.resolve(in: store.state.torrents),
              targets.allSatisfy(\.canRevise), !store.state.showRemoveConfirm && !store.state.showAddTorrent
        else { return false }
        tagTargets = nil
        store.send(.library(ids, "addTag", label))
        return true
    }

    var activeCollection: SmartCollection? {
        guard let collectionID else { return nil }
        return smartCollections.first { $0.id == collectionID }
    }

    @discardableResult
    func setSmartCollections(_ value: [SmartCollection]) -> Bool {
        guard let items = SmartCollection.validated(value), let data = try? JSONEncoder().encode(items) else { return false }
        if let collectionID, !items.contains(where: { $0.id == collectionID }) { self.collectionID = nil }
        smartCollections = items
        defaults?.set(data, forKey: SmartCollection.storageKey)
        return true
    }

    func showCollection(_ id: UUID) {
        guard smartCollections.contains(where: { $0.id == id }) else { return }
        if presentation == .detail { presentation = .split }
        group = .all
        filter = .all
        collectionID = id
    }

    func visibleRows(_ torrents: [Torrent]) -> [LibraryIndex.Row] {
        index.rows(torrents, order: order, query: query, filter: filter, group: group,
                   rules: rules, reversed: reversed, collection: activeCollection)
    }

    /// The detail view has one owner. A native range selection can have many.
    func select(_ ids: Set<Int>, rows: [LibraryIndex.Row], store: GUIStore) {
        guard ids != selected, SwellStoreLifetime.active(store) else { return }
        if !ids.isEmpty {
            // A native selection callback may arrive after a filter change or
            // deletion. Keep its clicked order, but never target missing IDs.
            let current = visibleRows(store.state.torrents)
            guard ids.isSubset(of: index.torrentIDs) else { return }
            if !LibraryIndex.sharesStorage(rows, current) {
                guard ids.isSubset(of: Set(rows.lazy.map(\.id))),
                      ids.isSubset(of: Set(current.lazy.map(\.id))) else { return }
            }
        }
        let added = ids.subtracting(selected)
        let primary = store.state.selectedTorrentId
        // Batch membership can change without switching the detail view.
        if selected.count > 1 || ids.count > 1 { objectWillChange.send() }
        selected = ids == index.matchingIDs ? index.matchingIDs : ids
        if added.isEmpty && ids.contains(primary) { return }
        let options = added.isEmpty ? ids : added
        store.selectLibraryRow(rows.first(where: { options.contains($0.id) })?.id ?? -1)
    }

    func clearFilters() {
        query = ""
        filter = .all
        group = .all
        collectionID = nil
    }

    func restorePrimary(_ id: Int, tab: TransferTab, store: GUIStore) {
        guard SwellStoreLifetime.active(store) else { return }
        if selected.count > 1 { objectWillChange.send() }
        selected = id < 0 ? [] : [id]
        lastSelection = id
        let nextTab = id < 0 ? 0 : tab.rawValue
        if id != store.state.selectedTorrentId || nextTab != store.state.detailTab {
            store.send(.navigateTransfer(torrentId: id, tab: nextTab))
        }
    }

    func reconcile(_ selection: LibrarySelection, store: GUIStore) {
        guard selection.id == store.state.selectedTorrentId, SwellStoreLifetime.active(store) else { return }
        if selection.tracksLibrary {
            // A second filter edit may supersede this callback without
            // changing the detail owner. Only reconcile the current rows.
            let torrents = store.state.torrents
            let current = visibleRows(torrents)
            guard selection == LibrarySelection(id: selection.id, rows: current, total: torrents.count,
                                                selected: selected, libraryIDs: index.torrentIDs,
                                                matchingIDs: index.matchingIDs) else { return }
        }
        defer { lastSelection = store.state.selectedTorrentId }
        if selection.hidden && selection.id != lastSelection && !selected.contains(selection.id) &&
            index.ids(for: store.state.torrents).contains(selection.id) {
            // Add and drop select their result even if the old filter excludes it.
            selected = [selection.id]
            clearFilters()
            return
        }
        if selected != selection.visible { selected = selection.visible }
        if selection.visible.isEmpty && presentation == .detail { presentation = .split }
        if selection.hidden {
            // A status or filter change can hide only the detail owner. Keep
            // the rest of the batch and show the next visible selected row.
            history.willHide(TransferVisit(store: store, controls: self))
            store.selectLibraryRow(selection.replacement)
        }
    }
}

extension GUIStore {
    func selectLibraryRow(_ id: Int) {
        guard id != state.selectedTorrentId, SwellStoreLifetime.active(self) else { return }
        if id < 0 { state.detailTab = 0 }
        send(.selectTorrent(torrentId: id))
    }
}

func removalPrompt(_ torrents: [Torrent], _ id: Int, _ presented: Bool) -> String {
    guard presented, let target = torrents.first(where: { $0.id == id }), !target.name.isEmpty else {
        return "Remove from the library and keep downloaded files?"
    }
    return "Remove “\(target.name)” from the library and keep downloaded files?"
}
