import Combine
import Foundation
import SwiftUI

/// The bridge supplies this small snapshot on open and relevant option changes.
/// Active profile timers and transfer counters stay on their existing channels.
struct SettingsOptions: Codable, Equatable {
    struct Seeding: Codable, Equatable {
        var protectLastSeed = true
        var seedRatio = 0.0
        var seedMinutes = 0
        var seedHealthyCopies = 0
    }

    var seedingDefaults = Seeding()
    var indexEnabled = false
    var indexChecks = 0
    var proxyActive = false

    static func decode(_ text: String) -> Self? {
        try? JSONDecoder().decode(Self.self, from: Data(text.utf8))
    }
}

/// A Save is one transaction, even if a changed folder first needs to be
/// checked by a worker. Omit untouched options that may have changed elsewhere.
struct SettingsEdits: Encodable, Equatable {
    struct Rates: Encodable, Equatable {
        let download, upload: Int
    }
    var seedingDefaults: SettingsOptions.Seeding?
    var automaticQueue: Bool?
    var indexEnabled: Bool?
    var indexChecks: Int?
    var profile: String?
    var custom: Rates?

    func encoded() throws -> String {
        if self == SettingsEdits() { return "" }
        return String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}

struct SeedingDraft: Equatable {
    var protect: Bool
    var ratio, minutes: String
    var copies: Int

    init(_ defaults: SettingsOptions.Seeding) {
        protect = defaults.protectLastSeed
        ratio = defaults.seedRatio == 0 ? "0" : String(defaults.seedRatio)
        minutes = String(defaults.seedMinutes)
        copies = defaults.seedHealthyCopies
    }

    var validated: SettingsOptions.Seeding? {
        guard let ratio = Double(ratio.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")),
              ratio.isFinite, (0...10_000).contains(ratio),
              let minutes = Int(minutes.trimmingCharacters(in: .whitespaces)), (0...5_256_000).contains(minutes),
              (0...16).contains(copies) else { return nil }
        return .init(protectLastSeed: protect, seedRatio: ratio, seedMinutes: minutes, seedHealthyCopies: copies)
    }
}

struct SettingsValues: Equatable {
    var seeding: SeedingDraft
    var queue: Bool
    var indexing: Bool
    var checks: Int
    var profile: String
    var download, upload: String

    init(_ options: SettingsOptions, queue: Bool, bandwidth: SwellBandwidth) {
        seeding = SeedingDraft(options.seedingDefaults)
        self.queue = queue
        indexing = options.indexEnabled
        checks = options.indexChecks
        profile = bandwidth.selected
        download = bandwidth.choice("custom").map { String($0.download) } ?? ""
        upload = bandwidth.choice("custom").map { String($0.upload) } ?? ""
    }

    var custom: SettingsEdits.Rates? {
        guard let limits = SwellProfileDraft(download: download, upload: upload).limits else { return nil }
        return .init(download: limits.download, upload: limits.upload)
    }
}

/// Display preferences are local to the Mac. Stage them alongside the bridge
/// draft so a failed (or cancelled) save never changes the next search.
struct SearchDefaults: Equatable, Codable {
    static let filesKey = "Swell.search.includeFiles"
    static let groupKey = "Swell.search.grouped"
    var includeFiles: Bool
    var grouped: Bool

    init(_ defaults: UserDefaults = .standard) {
        includeFiles = defaults.bool(forKey: Self.filesKey)
        grouped = defaults.object(forKey: Self.groupKey) as? Bool ?? true
    }

    func apply(changesFrom original: Self, to defaults: UserDefaults = .standard) {
        if includeFiles != original.includeFiles { defaults.set(includeFiles, forKey: Self.filesKey) }
        if grouped != original.grouped { defaults.set(grouped, forKey: Self.groupKey) }
    }
}

/// No rows, piece maps or peer arrays are retained while a draft is open.
struct SettingsBase: Equatable {
    let folders, speeds, network: [String]
    let queue, shareTarget: String
    let pauseAfterDownload, mapping, incoming: Bool
    let flags: [Bool]

    init(_ state: GUIState) {
        folders = [state.downloadDir, state.incompleteDir, state.completedDir]
        speeds = [state.maxDownloadRate, state.maxUploadRate, state.downloadBandwidthUnit,
                  state.uploadBandwidthUnit, state.bandwidthPercent, state.scheduleRules]
        network = [state.listenPort, state.maxPeers, state.encryptionMode]
        shareTarget = state.shareTargetDefault
        queue = state.maxConcurrent
        pauseAfterDownload = state.pauseAfterDownload
        mapping = state.portMappingEnabled
        incoming = state.incomingPeersEnabled
        flags = [state.dhtEnabled, state.pexEnabled, state.lsdEnabled, state.utpEnabled, state.webSeedEnabled,
                 state.trackerScrapeEnabled, state.holepunchEnabled, state.superSeedingDefault,
                 state.shareModeDefault, state.trackerExchangeDefault, state.magnetPeersEnabled,
                 state.httpSeedsEnabled, state.urlSeedsEnabled, state.trackerIpHintsEnabled,
                 state.trackerUrlDataEnabled, state.dhtScrapeEnabled, state.dhtItemsEnabled,
                 state.dhtSampleRepliesEnabled, state.optimisticVerificationEnabled,
                 state.blockRacingEnabled, state.webTorrentEnabled]
    }
}

/// Only Seeding needs the selected transfer. The library's index can be
/// suspended while Settings stays visible, so validate the last offset here.
private struct SettingsSelection: Equatable {
    let identity: LibraryTransferIdentity
    let name: String
    let canRevise: Bool

    init?(_ state: GUIState, offset: inout Int) {
        guard state.settingsTab == SettingsPane.seeding.rawValue, state.hasSelection else { return nil }
        let rows = state.torrents, id = state.selectedTorrentId
        if !rows.indices.contains(offset) || rows[offset].id != id {
            guard let found = rows.indices.first(where: { rows[$0].id == id }) else { return nil }
            offset = found
        }
        let row = rows[offset]
        identity = LibraryTransferIdentity(row)
        name = row.name
        canRevise = row.canRevise
    }
}

/// All form sections share this subscription. Include live diagnostics
/// only for the pane that displays them, never rates, peers or piece maps.
private struct SettingsPresentation: Equatable {
    let fields: SettingsBase
    let tab: Int
    let error, bandwidth, schedule, options: String
    let queue, webTorrentAvailable: Bool
    let router: RouterSettingsSnapshot?
    let selection: SettingsSelection?

    init(_ state: GUIState, selectionOffset: inout Int) {
        fields = SettingsBase(state)
        tab = state.settingsTab
        error = state.settingsError
        bandwidth = state.bandwidthState
        schedule = tab == SettingsPane.bandwidth.rawValue ? state.activeSchedule : ""
        options = state.settingsOptions
        queue = state.automaticQueue
        webTorrentAvailable = (tab == SettingsPane.network.rawValue || tab == SettingsPane.bitTorrent.rawValue)
            && state.webTorrentAvailable
        router = tab == SettingsPane.nat.rawValue ? RouterSettingsSnapshot(state) : nil
        selection = SettingsSelection(state, offset: &selectionOffset)
    }
}

extension GUIStore {
    /// Resolve both sides against the current store. A binding captured
    /// before a bridge patch must never write an old GUIState back over it.
    func setting<Value>(_ key: WritableKeyPath<GUIState, Value>) -> Binding<Value> {
        Binding(get: { self.state[keyPath: key] }, set: { self.state[keyPath: key] = $0 })
    }
}

@MainActor
final class SettingsDraft: ObservableObject {
    private var updates: AnyCancellable?
    private var selectionOffset = -1
    private var presentation: SettingsPresentation?
    @Published private(set) var options: SettingsOptions
    @Published private(set) var available: Bool
    private let baseline: SettingsBase
    private let originalSearch: SearchDefaults
    @Published var search: SearchDefaults
    @Published private(set) var original: SettingsValues
    @Published var value: SettingsValues
    @Published private(set) var bandwidth: SwellBandwidth
    @Published var issue: String?

    init(_ state: GUIState, search: SearchDefaults = .init()) {
        originalSearch = search
        self.search = search
        let decoded = SettingsOptions.decode(state.settingsOptions)
        available = decoded != nil
        let options = decoded ?? SettingsOptions()
        self.options = options
        baseline = SettingsBase(state)
        let bandwidth = state.effectiveBandwidth
        self.bandwidth = bandwidth
        let initial = SettingsValues(options, queue: state.automaticQueue, bandwidth: bandwidth)
        original = initial
        value = initial
    }

    convenience init(observing store: GUIStore) {
        self.init(store.state)
        setCovered(false, in: store)
    }

    /// Settings has its own window. Disconnect while covered, then compare
    /// the first current value to the last visible one without losing edits.
    func setCovered(_ covered: Bool, in store: GUIStore) {
        if covered { updates = nil; return }
        guard updates == nil else { return }
        updates = store.$state.sink { [weak self] state in
            guard let self else { return }
            let next = SettingsPresentation(state, selectionOffset: &self.selectionOffset)
            guard next != self.presentation else { return }
            if self.presentation != nil { self.objectWillChange.send() }
            self.presentation = next
        }
    }

    func commitSearch(to defaults: UserDefaults = .standard) {
        search.apply(changesFrom: originalSearch, to: defaults)
    }

    func updateOptions(_ raw: String, queue: Bool) {
        guard let current = SettingsOptions.decode(raw) else { return }
        var next = value
        if next.queue == original.queue { next.queue = queue }
        if next.indexing == original.indexing { next.indexing = current.indexEnabled }
        if next.checks == original.checks { next.checks = current.indexChecks }
        if next.seeding == original.seeding { next.seeding = SeedingDraft(current.seedingDefaults) }
        var saved = original
        saved.queue = queue
        saved.indexing = current.indexEnabled
        saved.checks = current.indexChecks
        saved.seeding = SeedingDraft(current.seedingDefaults)
        if saved != original { original = saved }
        if !available { available = true }
        if current != options { options = current }
        if next != value { value = next }
    }

    func selectProfile(_ key: String) {
        guard key == "automatic" || bandwidth.choice(key) != nil else { return }
        var next = value
        // A partially typed number in the Custom form must never prevent a
        // save after the user goes back to one of the built-in profiles.
        if next.profile == "custom" && key != "custom" && next.custom == nil {
            next.download = original.download
            next.upload = original.upload
        }
        next.profile = key
        if next != value { value = next }
    }

    // A profile may change in the menu bar or a temporary limit may expire.
    // Follow live updates only in fields that the user hasn't edited.
    func updateBandwidth(_ limits: SwellBandwidth) {
        guard limits != bandwidth else { return }
        let current = SettingsValues(options, queue: original.queue, bandwidth: limits)
        var next = value
        if next.profile == original.profile { next.profile = current.profile }
        if next.download == original.download && next.upload == original.upload {
            next.download = current.download
            next.upload = current.upload
        }
        var saved = original
        saved.profile = current.profile
        saved.download = current.download
        saved.upload = current.upload
        if saved != original { original = saved }
        if next != value { value = next }
        bandwidth = limits
    }

    func changed(_ state: GUIState) -> Bool {
        search != originalSearch || bridgeChanged(state)
    }

    func editedPanes(_ state: GUIState) -> Set<SettingsPane> {
        let current = SettingsBase(state)
        var result: Set<SettingsPane> = []
        if current.folders != baseline.folders || current.queue != baseline.queue ||
            current.pauseAfterDownload != baseline.pauseAfterDownload || value.queue != original.queue {
            result.insert(.downloads)
        }
        if current.speeds != baseline.speeds || value.profile != original.profile ||
            value.download != original.download || value.upload != original.upload {
            result.insert(.bandwidth)
        }
        if search != originalSearch || value.indexing != original.indexing || value.checks != original.checks {
            result.insert(.search)
        }
        if value.seeding != original.seeding { result.insert(.seeding) }
        if current.network != baseline.network { result.insert(.network) }
        if current.mapping != baseline.mapping || current.incoming != baseline.incoming { result.insert(.nat) }
        if current.shareTarget != baseline.shareTarget || current.flags != baseline.flags { result.insert(.bitTorrent) }
        return result
    }

    func bridgeChanged(_ state: GUIState) -> Bool {
        value != original || baseline != SettingsBase(state)
    }

    func editedSpeeds(_ state: GUIState) -> Bool {
        SettingsBase(state).speeds != baseline.speeds
    }

    func problem(_ state: GUIState) -> (SettingsPane, String)? {
        if state.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (.downloads, "Choose a default download folder.")
        }
        guard let count = Int(state.maxConcurrent), (0...100_000).contains(count) else {
            return (.downloads, "Enter 0 to 100,000 concurrent downloads. Use 0 for unlimited.")
        }
        guard let port = UInt16(state.listenPort), port > 0 else {
            return (.network, "Enter a listening port between 1 and 65535.")
        }
        guard let peers = Int32(state.maxPeers), peers > 0 else {
            return (.network, "Enter a positive number of peers.")
        }
        guard let target = Int(state.shareTargetDefault.trimmingCharacters(in: .whitespaces)),
              (2...10_000).contains(target) else {
            return (.bitTorrent, "Enter a share mode target from 2 to 10,000.")
        }
        guard let percent = Int(state.bandwidthPercent), (1...100).contains(percent) else {
            return (.bandwidth, "Use a bandwidth percentage between 1 and 100.")
        }
        for rate in [state.maxDownloadRate, state.maxUploadRate] {
            guard let number = Double(rate), number.isFinite, number >= 0 else {
                return (.bandwidth, "Enter a nonnegative transfer rate. Use 0 for unlimited.")
            }
        }
        if value.seeding.validated == nil {
            return (.seeding, "Use a ratio from 0 to 10,000 and 0 to 5,256,000 whole minutes.")
        }
        if (value.download != original.download || value.upload != original.upload) && value.custom == nil {
            return (.bandwidth, "Use 0 to 10,000,000 whole KiB/s for each custom speed.")
        }
        if value.indexing && !original.indexing && (!state.dhtEnabled || options.proxyActive) {
            return (.search, "Indexing needs DHT and a direct connection.")
        }
        return nil
    }

    func changes(_ state: GUIState) -> SettingsEdits {
        var edits = SettingsEdits()
        if value.seeding != original.seeding { edits.seedingDefaults = value.seeding.validated }
        if value.queue != original.queue { edits.automaticQueue = value.queue }
        if value.indexing != original.indexing { edits.indexEnabled = value.indexing }
        if value.checks != original.checks { edits.indexChecks = value.checks }
        if value.profile != original.profile ||
            (value.profile != "automatic" && editedSpeeds(state)) {
            edits.profile = value.profile
        }
        if value.download != original.download || value.upload != original.upload { edits.custom = value.custom }
        return edits
    }

    func save(_ store: GUIStore) {
        guard SwellStoreLifetime.active(store), store.state.showSettings,
              !store.state.checkingFolders else { return }
        if let (pane, message) = problem(store.state) {
            issue = message
            TorrentSettingsWindow.open(store, pane: pane)
            return
        }
        if !bridgeChanged(store.state) {
            store.send(.hideSettings)
            return
        }
        do {
            let payload = try changes(store.state).encoded()
            issue = nil
            if !payload.isEmpty { store.state.settingsEdits = payload }
            defer { if !payload.isEmpty { store.state.settingsEdits = "" } }
            store.send(.saveSettings)
        } catch {
            issue = "Couldn’t prepare these settings. Check the values and try again."
        }
    }
}

extension GUIState {
    var checkingFolders: Bool { settingsError == "Checking download folders…" }
}
