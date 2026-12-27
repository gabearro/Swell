import SwiftUI

/// A visit belongs to one window. Never retain torrents, peer lists or piece
/// maps here. A row can move every second without changing its ID.
struct TransferVisit: Equatable {
    let id: Int
    private var owner: LibraryTransferIdentity?
    let tab: TransferTab
    private(set) var filter: LibraryFilter
    private(set) var group: LibraryGroup
    private(set) var collectionID: UUID?
    private(set) var query: String
    private(set) var presentation: LibraryPresentation?

    @MainActor init(store: GUIStore, controls: TorrentLibraryControls, targetID: Int? = nil,
                    primary: Torrent? = nil) {
        let destination = targetID ?? store.state.selectedTorrentId
        id = destination
        if destination < 0 { owner = nil }
        else if let primary, primary.id == destination { owner = LibraryTransferIdentity(primary) }
        else { owner = controls.index.torrent(destination, in: store.state.torrents).map(LibraryTransferIdentity.init) }
        tab = id < 0 ? .overview : TransferTab(rawValue: store.state.detailTab) ?? .overview
        filter = controls.filter
        group = controls.group
        collectionID = controls.collectionID
        query = controls.query
        presentation = controls.tableLayout ? controls.presentation : nil
    }

    func samePlace(as other: Self) -> Bool {
        id == other.id && owner?.addedDate == other.owner?.addedDate &&
            tab == other.tab && filter == other.filter && group == other.group &&
            collectionID == other.collectionID &&
            (presentation == other.presentation || presentation == nil || other.presentation == nil)
    }

    /// The transfer may have finished, been renamed, or lost its tag. Relax
    /// only the criteria hiding it. Keep the user's current layout preference.
    @MainActor func resolved(in torrents: [Torrent], controls: TorrentLibraryControls) -> Self? {
        var next = self
        let collection = collectionID.flatMap { id in controls.smartCollections.first { $0.id == id } }
        next.collectionID = collection?.id
        if let item = controls.index.torrent(id, in: torrents) {
            // Metadata can supply a previously unknown hash. A different
            // established hash or admission date belongs to a new transfer.
            if let owner, owner.addedDate != item.addedDate ||
                (!owner.infoHash.isEmpty && owner.infoHash != item.infoHash) { return nil }
            next.owner = LibraryTransferIdentity(item)
            if let collection, !collection.matches(item) { next.collectionID = nil }
            if filter != .all && item.state != filter.state { next.filter = .all }
            let labels = LibraryGroup.labels(item, rules: controls.rules)
            next.group = group.includes(labels) ? group.available(in: labels) : .all
            if !LibraryIndex.matches(item, tags: labels, term: query.trimmingCharacters(in: .whitespacesAndNewlines)) {
                next.query = ""
            }
        } else if id < 0 {
            next.group = group.available(in: controls.index.labels)
        } else {
            return nil
        }
        next.presentation = controls.tableLayout ? (presentation ?? .split) : nil
        if id < 0 && next.presentation == .detail { next.presentation = .split }
        return next
    }
}

enum HistoryDirection: Hashable { case back, forward }

/// Each stack is nearest-last. If the current torrent is deleted, leave its
/// slot vacant until the library supplies its replacement. Automatic selection
/// must preserve both paths. Only an explicit new destination forks the path.
struct TransferHistory {
    static let limit = 100
    private var earlier: [TransferVisit] = []
    private var later: [TransferVisit] = []
    private(set) var current: TransferVisit?
    var count: Int { earlier.count + later.count + (current == nil ? 0 : 1) }
    var directions: Set<HistoryDirection> {
        var result: Set<HistoryDirection> = []
        if !earlier.isEmpty { result.insert(.back) }
        if !later.isEmpty { result.insert(.forward) }
        return result
    }

    mutating func record(_ visit: TransferVisit) {
        guard current != visit, visit.id >= 0 || count > 0 else { return }
        if let current, !current.samePlace(as: visit) {
            earlier.append(current)
            later.removeAll(keepingCapacity: true)
            if earlier.count >= Self.limit { earlier.removeFirst() }
        }
        // Editing a search or changing layouts updates the current stop.
        replaceCurrent(visit)
    }

    mutating func willHide(_ visit: TransferVisit) {
        // A live update (completion, rename, tag change) can hide the row
        // without changing a single control. Give the automatic replacement
        // the current slot, just as when the selected torrent is deleted.
        // A deliberate edit to the filters no longer matches this visit.
        if current == visit { current = nil }
    }

    mutating func prune(keeping ids: Set<Int>) {
        guard !ids.isEmpty else { self = Self(); return }
        func keep(_ visit: TransferVisit) -> Bool { visit.id < 0 || ids.contains(visit.id) }
        func retained(_ visits: [TransferVisit]) -> [TransferVisit] {
            var result: [TransferVisit] = []
            for visit in visits where keep(visit) && visit != result.last { result.append(visit) }
            return result
        }
        earlier = retained(earlier)
        later = retained(later)
        if let current {
            if keep(current) { replaceCurrent(current) } else { self.current = nil }
        }
    }

    mutating func move(_ direction: HistoryDirection,
                       resolve: (TransferVisit) -> TransferVisit? = { $0 }) -> TransferVisit? {
        while let candidate = direction == .back ? earlier.popLast() : later.popLast() {
            guard let next = resolve(candidate), next != current else { continue }
            if let current {
                if direction == .back { later.append(current) } else { earlier.append(current) }
            }
            replaceCurrent(next)
            return next
        }
        return nil
    }

    private mutating func replaceCurrent(_ visit: TransferVisit) {
        current = visit
        // A removed entry or a relaxed filter can merge adjacent destinations.
        while earlier.last == visit { earlier.removeLast() }
        while later.last == visit { later.removeLast() }
    }
}

extension TorrentLibraryControls {
    /// Observe the committed selection. Ignore an onChange from a presentation
    /// that has already been superseded by a shortcut or a bridge update.
    func recordVisit(_ visit: TransferVisit, store: GUIStore) {
        guard visit == TransferVisit(store: store, controls: self) else { return }
        let torrents = store.state.torrents
        if visit.id >= 0 && index.torrent(visit.id, in: torrents) == nil { return }
        if let current = history.current, current.id >= 0 && index.torrent(current.id, in: torrents) == nil {
            pruneVisits(store: store)
        }
        history.record(visit)
    }

    func pruneVisits(store: GUIStore) {
        history.prune(keeping: index.ids(for: store.state.torrents))
    }

    func navigate(_ direction: HistoryDirection, store: GUIStore) {
        guard SwellStoreLifetime.active(store) else { return }
        // A shortcut can precede both onChange callbacks. Reconcile from the
        // current store, never from a retained menu's copy of the selection.
        pruneVisits(store: store)
        let torrents = store.state.torrents
        let live = TransferVisit(store: store, controls: self)
        if live.resolved(in: torrents, controls: self) == live {
            history.record(live)
        }
        guard let visit = history.move(direction, resolve: { $0.resolved(in: torrents, controls: self) }) else { return }
        apply(visit, store: store)
    }

    /// Palette jumps preserve compatible tags, search text and detail tabs.
    /// Resolve against live state since the destination might have moved.
    func revealTransfer(_ id: Int, store: GUIStore) {
        guard SwellStoreLifetime.active(store) else { return }
        let target = TransferVisit(store: store, controls: self, targetID: id)
        guard let visit = target.resolved(in: store.state.torrents, controls: self) else { return }
        let current = TransferVisit(store: store, controls: self)
        if current.resolved(in: store.state.torrents, controls: self) == current {
            recordVisit(current, store: store)
        }
        apply(visit, store: store)
        if presentation == .list { presentation = .split }
    }

    private func apply(_ visit: TransferVisit, store: GUIStore) {
        if filter != visit.filter { filter = visit.filter }
        if group != visit.group { group = visit.group }
        if collectionID != visit.collectionID { collectionID = visit.collectionID }
        if query != visit.query { query = visit.query }
        if let mode = visit.presentation, presentation != mode { presentation = mode }
        restorePrimary(visit.id, tab: visit.tab, store: store)
    }
}
