import AppKit
import Combine
import SwiftUI

/// Keep presentation separate from the library view's observation of live
/// transfers. A bridge-initiated Settings action also uses this window.
struct TorrentSettingsHosting: ViewModifier {
    let store: GUIStore

    func body(content: Content) -> some View {
        content.onChange(of: store.fieldChanges.changed_showSettings, initial: true) {
            guard store.state.showSettings, !TorrentSettingsWindow.isPresented else { return }
            DispatchQueue.main.async { TorrentSettingsWindow.presentIfNeeded(store) }
        }
    }
}

/// Raw values survive upgrades and are shared with the bridge, the toolbar
/// menu and the command palette. Do not assign new values by position.
enum SettingsPane: Int, CaseIterable {
    case general = 0, library = 6, search = 7
    case downloads = 4, bandwidth = 5, seeding = 8
    case network = 1, nat = 2, bitTorrent = 3

    enum Section: String, CaseIterable {
        case app = "Swell", transfers = "Transfers", connections = "Connections"
    }

    var section: Section {
        switch self {
        case .general, .library, .search: .app
        case .downloads, .bandwidth, .seeding: .transfers
        case .network, .nat, .bitTorrent: .connections
        }
    }

    var title: String {
        switch self {
        case .general: "General"
        case .library: "Library"
        case .search: "Search"
        case .downloads: "Downloads"
        case .bandwidth: "Bandwidth"
        case .seeding: "Seeding"
        case .network: "Network"
        case .nat: "NAT"
        case .bitTorrent: "BitTorrent"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .library: "books.vertical"
        case .search: "magnifyingglass"
        case .downloads: "arrow.down.circle"
        case .bandwidth: "speedometer"
        case .seeding: "arrow.up.circle"
        case .network: "network"
        case .nat: "wifi.router"
        case .bitTorrent: "point.3.connected.trianglepath.dotted"
        }
    }

    var tint: Color {
        switch self {
        case .general: .gray
        case .library, .downloads, .network: .blue
        case .search, .bitTorrent: .indigo
        case .bandwidth: .orange
        case .seeding: .green
        case .nat: .teal
        }
    }

    var help: String {
        switch self {
        case .general: "Menu bar, background transfers, notifications, activity history, feeds, updates and remote control"
        case .library: "Layout, sorting, smart collections, backup and restore"
        case .search: "DHT index, background availability checks and saved search alerts"
        case .downloads: "Download folders, drive management, queue and completion behavior"
        case .bandwidth: "Profiles, speed limits, temporary controls and schedules"
        case .seeding: "Default ratio, time, healthy swarm goals and last-seed protection"
        case .network: "Listen port, peer limits, encryption, proxy, disk and upload slots"
        case .nat: "Incoming connections and router port mappings"
        case .bitTorrent: "Peer discovery, WebTorrent, trackers, web seeds, sharing and verification"
        }
    }

    var keywords: String {
        let terms: String = switch self {
        case .general: "record recording local measurements performance charts statistics history web ui api rss watch folder automatic imports"
        case .library: "compact rows reverse order table sidebar tags filters back up portable"
        case .search: "catalog indexing refresh budget scrape discovery group related file names notifications crawler"
        case .downloads: "external ssd disk eject relink integrity default incomplete completed concurrent automatic stalled yield pause after"
        case .bandwidth: "custom balanced unlimited background percentage download upload rate temporary pause weekly schedule"
        case .seeding: "share upload seed until healthy copies protect last seed active minutes"
        case .network: "ip blocklist block list filters interface socks cache workers peer policy mse rc4 connections route"
        case .nat: "automatic port mapping auto nat autonat firewall upnp pcp nat-pmp ipv6 tcp udp forwarding"
        case .bitTorrent: ProtocolSettings.Group.allCases.map(\.keywords).joined(separator: " ")
        }
        return help + " " + terms
    }

    static func matches(_ text: String) -> [Self] {
        let terms = searchTerms(text)
        guard !terms.isEmpty else { return allCases }
        return allCases.filter { pane in
            let index = pane.title + " " + pane.keywords
            return terms.allSatisfy { index.localizedStandardContains($0) }
        }
    }

    static func searchTerms(_ text: String) -> [String] {
        text.split { $0.isWhitespace || $0 == "-" || $0 == "‑" }.map(String.init)
    }

    var height: CGFloat { 684 }
}

extension EnvironmentValues {
    @Entry var settingsQuery: String = ""
}

@MainActor
private final class SettingsNavigation: ObservableObject {
    @Published var pane: SettingsPane
    @Published var query = ""
    @Published var find = false
    @Published var edited: Set<SettingsPane> = []

    init(_ pane: SettingsPane) { self.pane = pane }
}

/// This list observes only navigation. Live peer and transfer updates must
/// not disturb the search field, keyboard selection or the scroll position.
private struct SettingsSidebar: View {
    @ObservedObject var navigation: SettingsNavigation
    let choose: (SettingsPane) -> Void
    @FocusState private var searching: Bool
    @SwiftUI.State private var compact = false

    private func entry(_ pane: SettingsPane) -> some View {
        HStack(spacing: 8) {
            Image(systemName: pane.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 21, height: 21)
                .background(pane.tint.gradient, in: RoundedRectangle(cornerRadius: 5))
                .accessibilityHidden(true)
            Text(pane.title)
            if navigation.edited.contains(pane) {
                Spacer(minLength: 0)
                Circle().fill(.primary.opacity(0.65)).frame(width: 6, height: 6)
                    .accessibilityLabel("Unsaved changes")
            }
        }
        .tag(pane).help(pane.help)
    }

    private func step(_ delta: Int) -> Bool {
        let rows = SettingsPane.matches(navigation.query)
        guard !rows.isEmpty else { return false }
        let current = rows.firstIndex(of: navigation.pane) ?? (delta > 0 ? -1 : rows.count)
        choose(rows[min(max(current + delta, 0), rows.count - 1)])
        return true
    }

    var body: some View {
        let matches = SettingsPane.matches(navigation.query)
        let query = Binding(get: { navigation.query }, set: { text in
            // Change the selection and the filtered rows together. Changing it
            // from List.onChange would reenter AppKit's table delegate.
            navigation.query = text
            let rows = SettingsPane.matches(text)
            if let first = rows.first, !rows.contains(navigation.pane) { choose(first) }
        })
        VStack(spacing: 0) {
            TorrentQueryField(prompt: "Search Settings", text: query, takesFocus: false, submit: {
                let rows = SettingsPane.matches(navigation.query)
                if let target = rows.first {
                    if !rows.contains(navigation.pane) { choose(target) }
                    navigation.query = ""
                    searching = false
                }
            }, focusResults: { step(1) }, moveUp: { step(-1) }, cancelQuery: {
                guard !navigation.query.isEmpty else { return false }
                navigation.query = ""
                return true
            })
            .focused($searching)
            .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 4)
            .onChange(of: navigation.find) { searching = true }
            List(selection: Binding<SettingsPane?>(get: { navigation.pane }, set: {
                if let pane = $0, pane != navigation.pane, matches.contains(pane) { choose(pane) }
            })) {
                if compact {
                    ForEach(matches, id: \.self) { pane in entry(pane) }
                } else {
                    ForEach(SettingsPane.Section.allCases, id: \.self) { section in
                        let panes = matches.filter { $0.section == section }
                        if !panes.isEmpty {
                            Section(section.rawValue) {
                                ForEach(panes, id: \.self) { pane in entry(pane) }
                            }
                        }
                    }
                }
            }
            // A filtered section can disappear with its selected row. Give a
            // different set of rows its own native table, leaving the field
            // and its editor mounted. Live updates never change this identity.
            .id(matches)
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 32)
            .overlay(alignment: .top) {
                if matches.isEmpty {
                    VStack(spacing: 7) {
                        Text("No settings found").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                        Button("Clear Search") { navigation.query = "" }.buttonStyle(.link)
                    }.padding(.top, 22)
                }
            }
        }
        .frame(width: 192)
        .background(.regularMaterial)
        .onGeometryChange(for: Bool.self) { $0.size.height < 456 } action: { compact = $0 }
    }
}

@MainActor
final class TorrentSettingsWindow: NSObject, NSWindowDelegate {
    private final class SettingsPanel: NSWindow {
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if isKeyWindow && attachedSheet == nil && event.type == .keyDown &&
                event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command {
                if event.charactersIgnoringModifiers == "f" { return TorrentSettingsWindow.focusSearch() }
                // Preserve the original Command-Return action alongside Command-S.
                if (event.keyCode == 36 || event.keyCode == 76),
                   let owner = delegate as? TorrentSettingsWindow, let draft = owner.draft,
                   draft.changed(owner.store.state), !owner.store.state.checkingFolders {
                    TorrentSettingsWindow.finish(owner.store, saving: draft)
                    return true
                }
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    private static let paneKey = "CpsTorrent.lastSettingsPane"
    private static var current: TorrentSettingsWindow?
    fileprivate static var isPresented: Bool { current != nil }

    private let store: GUIStore
    let window: NSWindow
    private let navigation: SettingsNavigation
    private var visibility: AnyCancellable?
    private var shutdown: AnyCancellable?
    private var destination: LibraryWindowDestination?
    private var pendingSave: SettingsDraft?
    private weak var draft: SettingsDraft?
    // The form can subscribe while its host is still being attached.
    private var covered = true

    static func track(_ draft: SettingsDraft, changes: Set<SettingsPane>, for store: GUIStore) {
        guard let current, current.store === store, store.state.showSettings else { return }
        if current.draft !== draft {
            current.draft?.setCovered(true, in: store)
            current.draft = draft
            draft.setCovered(current.covered, in: store)
        }
        if current.navigation.edited != changes { current.navigation.edited = changes }
        current.window.isDocumentEdited = !changes.isEmpty
    }

    static func open(_ store: GUIStore, pane requested: SettingsPane? = nil) {
        guard SwellStoreLifetime.active(store), !store.state.showAddTorrent, !store.state.showRemoveConfirm,
              current != nil || !NSApp.windows.contains(where: { $0.attachedSheet != nil }) else { return }
        if let current {
            guard current.store === store else { return }
            if store.state.showSettings {
                if let requested, current.window.attachedSheet == nil {
                    current.navigation.query = ""
                    current.select(requested)
                }
                current.show()
                return
            }
            // Reopening on the same turn as a dismissal starts a fresh draft.
            current.window.close()
        }
        if !store.state.showSettings {
            let raw = UserDefaults.standard.object(forKey: paneKey) as? Int
            store.state.settingsTab = (requested ?? raw.flatMap(SettingsPane.init(rawValue:)) ?? .general).rawValue
            store.send(.showSettings)
        } else if let requested {
            store.state.settingsTab = requested.rawValue
        }
        presentIfNeeded(store)
    }

    fileprivate static func presentIfNeeded(_ store: GUIStore) {
        guard SwellStoreLifetime.active(store), store.state.showSettings, current == nil else { return }
        let controller = TorrentSettingsWindow(store: store)
        controller.show()
    }

    private func show() {
        window.makeKeyAndOrderFront(nil)
        updateVisibility()
    }

    static func focusSearch() -> Bool {
        guard let current, current.window.isKeyWindow, current.window.attachedSheet == nil else { return false }
        current.navigation.find.toggle()
        return true
    }

    static func finish(_ store: GUIStore, saving draft: SettingsDraft? = nil,
                       then destination: LibraryWindowDestination? = nil) {
        guard let current, current.store === store, store.state.showSettings,
              SwellStoreLifetime.active(store) else { return }
        if draft != nil && store.state.checkingFolders { return }
        current.destination = destination
        current.pendingSave = draft
        if let draft {
            draft.save(store)
            if store.state.showSettings && !store.state.checkingFolders {
                current.destination = nil
                current.pendingSave = nil
            }
        } else {
            store.send(.hideSettings)
        }
        if !store.state.showSettings { current.window.close() }
    }

    private struct Root: View {
        let store: GUIStore
        @ObservedObject var navigation: SettingsNavigation
        let choose: (SettingsPane) -> Void
        @Environment(\.colorScheme) var scheme
        var body: some View {
            HStack(spacing: 0) {
                SettingsSidebar(navigation: navigation, choose: choose)
                Divider()
                Component_SettingsSheet(store: store, isDark: scheme == .dark)
                    .environment(\.settingsQuery, navigation.query)
            }
            .neutralInitialFocus()
        }
    }

    private init(store: GUIStore) {
        self.store = store
        let pane = SettingsPane(rawValue: store.state.settingsTab) ?? .general
        navigation = SettingsNavigation(pane)
        let size = NSSize(width: 826, height: pane.height)
        window = SettingsPanel(contentRect: NSRect(origin: .zero, size: size),
                               styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        // AppKit can mount the form synchronously when assigning the host.
        // Its first draft registration must already have an owner.
        Self.current = self
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: 720, height: 408)
        let host = NSHostingController(rootView: Root(store: store, navigation: navigation) { [weak self] in
            self?.select($0)
        })
        host.sizingOptions = []
        window.contentViewController = host
        select(pane)
        window.setContentSize(size)
        window.center()
        // Keep the footer reachable on shorter displays.
        if let visible = window.screen?.visibleFrame {
            var frame = window.frame
            frame.size.height = min(frame.height, visible.height)
            frame.size.width = min(frame.width, visible.width)
            window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: false)
        }

        visibility = store.$state.map { ($0.showSettings, $0.settingsError) }
            .removeDuplicates { $0 == $1 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if !self.store.state.showSettings { self.window.close() }
                else if !self.store.state.checkingFolders {
                    self.destination = nil
                    self.pendingSave = nil
                }
            }
        shutdown = NotificationCenter.default.publisher(for: .swellStoreClosing)
            .sink { [weak self] notification in
                guard let self, notification.object as? GUIStore === self.store else { return }
                self.window.close()
            }
    }

    private func select(_ pane: SettingsPane) {
        guard window.attachedSheet == nil, !store.state.checkingFolders else { return }
        if store.state.settingsTab != pane.rawValue {
            let editor = window.firstResponder as? NSTextView
            let inSearch = editor?.isFieldEditor == true && editor?.delegate is NSSearchField
            if !inSearch && !window.makeFirstResponder(nil) { return }
            store.state.settingsTab = pane.rawValue
        }
        if navigation.pane != pane { navigation.pane = pane }
        UserDefaults.standard.set(pane.rawValue, forKey: Self.paneKey)
        window.title = pane.title + " Settings"
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender.attachedSheet == nil else { return false }
        guard SwellStoreLifetime.active(store), store.state.showSettings,
              let draft, draft.changed(store.state) else { return true }
        let checking = store.state.checkingFolders
        let alert = NSAlert()
        alert.messageText = checking ? "Cancel the folder check?" : "Save your changes to Settings?"
        alert.informativeText = checking
            ? "Closing now discards the pending changes."
            : "Closing without saving discards changes marked with a dot."
        if !checking { alert.addButton(withTitle: "Save") }
        let cancel = alert.addButton(withTitle: "Keep Editing")
        cancel.keyEquivalent = "\u{1b}"
        let discard = alert.addButton(withTitle: "Discard Changes")
        discard.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, Self.current === self, self.store.state.showSettings else { return }
            if !checking && response == .alertFirstButtonReturn {
                Self.finish(self.store, saving: draft)
            } else if response == (checking ? .alertSecondButtonReturn : .alertThirdButtonReturn) {
                Self.finish(self.store)
            }
        }
        return false
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        updateVisibility()
    }

    private func updateVisibility() {
        guard Self.current === self else { return }
        let hidden = !window.isVisible || window.isMiniaturized || !window.occlusionState.contains(.visible)
        guard covered != hidden else { return }
        covered = hidden
        draft?.setCovered(covered, in: store)
    }

    func windowWillClose(_ notification: Notification) {
        draft?.setCovered(true, in: store)
        visibility = nil
        shutdown = nil
        guard Self.current === self else { return }
        Self.current = nil
        guard SwellStoreLifetime.active(store) else { return }
        if store.state.showSettings {
            store.send(.hideSettings)
        } else {
            pendingSave?.commitSearch()
            if let destination { SwellNativeActions.shared.openInLibrary(destination, store: store) }
        }
    }
}
