import AppKit
import Combine
import SwiftUI
import UserNotifications

/// A window can be fully occluded while the transfer reactor still has
/// peer deadlines. Keep a single activity for the library across window
/// closures, without preventing either display or system sleep.
@MainActor
final class TransferActivityLease {
    private(set) var token: NSObjectProtocol?
    private var activePosition = -1

    private func needsActivity(_ row: Torrent) -> Bool {
        switch row.state {
        case "checking", "moving", "downloading":
            return true
        case "seeding", "selected", "idle":
            // A partial selection can still upload verified pieces.
            return row.peerCount > 0 || row.uploadRate > 0
        default:
            return false
        }
    }

    func update(_ transfers: [Torrent]) {
        // This subscription intentionally survives closing the window.
        // A single still-active row is enough to renew the existing lease.
        if token != nil, transfers.indices.contains(activePosition), needsActivity(transfers[activePosition]) {
            return
        }
        activePosition = transfers.firstIndex(where: { needsActivity($0) }) ?? -1
        if activePosition >= 0 && token == nil {
            token = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Transferring or checking torrent files")
        } else if activePosition < 0 {
            end()
        }
    }

    func end() {
        guard let token else { return }
        ProcessInfo.processInfo.endActivity(token)
        self.token = nil
        activePosition = -1
    }
}

/// Keep notification transitions independent of transient UI selection, search,
/// and initial library restoration. Coalesce one disconnect across all rows.
struct TransferAlerts {
    struct Alert: Equatable {
        let title, message: String
        let type: SwellNotice
        var target: String? = nil
    }
    private struct Prior {
        let identity: LibraryTransferIdentity
        let state: String
        let complete: Bool
        let pendingCompletion: Bool
    }
    private var rows = [Int: Prior]()
    private var drives = Set<String>()
    private var previous = [Torrent]()

    mutating func update(_ transfers: [Torrent]) -> [Alert] {
        var changes = LibraryRowTransition.changedOffsets(from: previous, to: transfers)
        // A drive can have several waiting rows. If one leaves or moves,
        // recompute which drives are still waiting before the next notice.
        if !drives.isEmpty, let indices = changes, indices.contains(where: { i in
            previous[i].state == "waiting" &&
                (transfers[i].state != "waiting" || previous[i].downloadDir != transfers[i].downloadDir)
        }) {
            changes = nil
        }
        previous = transfers
        var notices = [Alert]()
        if rows.isEmpty { rows.reserveCapacity(transfers.count) }
        var waiting = changes == nil ? Set<String>() : drives
        var notified = drives
        for offset in 0..<(changes?.count ?? transfers.count) {
            let item = transfers[changes?[offset] ?? offset]
            // A completed selection may still be opening, checking or
            // waiting for its drive when it first appears after a restart.
            let selected = item.wantedBytes > 0 && item.wantedRemaining == 0 &&
                (item.wantedProgress >= 1 || item.state == "paused")
            let complete = item.progress >= 1 || item.state == "selected" || item.state == "seeding" || selected
            let prior = rows[item.id].flatMap { $0.identity.matches(item) ? $0 : nil }
            // Keep a pending completion across an automatic move. Neither
            // a restored complete row nor a manual move creates this edge.
            let active = item.state == "checking" || item.state == "downloading" ||
                (item.state == "moving" && prior?.pendingCompletion == true)
            let settled = complete && (!active || prior?.complete != false)
            let pending = active && !settled
            if prior?.state != item.state || prior?.complete != settled || prior?.pendingCompletion != pending {
                rows[item.id] = Prior(identity: LibraryTransferIdentity(item), state: item.state,
                                      complete: settled, pendingCompletion: pending)
            } else if item.state != "waiting" {
                continue
            }
            if item.state == "waiting" {
                let path = TorrentDrive.root(item.downloadDir)
                waiting.insert(path)
                guard prior != nil, notified.insert(path).inserted else { continue }
                notices.append(Alert(title: "Drive unavailable",
                    message: "Reconnect \(URL(fileURLWithPath: path, isDirectory: true).lastPathComponent) to resume transfers.",
                    type: .waiting))
                continue
            }
            guard let prior else { continue }
            if item.state == "error" && prior.state != "error" {
                notices.append(Alert(title: "Transfer stopped",
                                     message: "\(item.name) · Open Swell for details.",
                                     type: .stopped, target: SwellNotice.identity(item)))
            } else if item.seedSource.isEmpty && settled && prior.pendingCompletion &&
                        ["selected", "seeding", "paused"].contains(item.state) {
                notices.append(Alert(title: item.progress >= 1 ? "Download complete" : "Selected files complete",
                                     message: item.name, type: .complete, target: SwellNotice.identity(item)))
            }
        }
        // Even a single progress tick can publish a large library. Only
        // rebuild the dictionary if an ID actually disappeared. Inserting
        // all incoming IDs above also detects same-count replacements.
        if rows.count != transfers.count {
            let present = Set(transfers.lazy.map(\.id))
            rows = rows.filter { present.contains($0.key) }
        }
        drives = waiting
        return notices
    }
}

/// Remember what actually reached the status button. A hidden menu bar may
/// miss several rates and then reappear while the current rate stays flat.
@MainActor
final class SwellMenuRateLabel {
    private weak var rendered: NSButton?
    private var rates = (0.0, 0.0)

    func update(_ button: NSButton, down: Double, up: Double, visible: @autoclosure () -> Bool) {
        guard rendered !== button || rates != (down, up), visible() else { return }
        rendered = button
        rates = (down, up)
        let download = formatRate(down)
        let rate = down > 0 ? " " + download : ""
        if button.title != rate { button.title = rate }
        let tooltip = "Swell · ↓ \(download) · ↑ \(formatRate(up))"
        if button.toolTip != tooltip { button.toolTip = tooltip }
    }
}

/// A single owner for all window-independent tasks. Closing and reopening
/// the main window never attaches a second set of observers or feed jobs.
@MainActor
final class TorrentDesktop: NSObject, ObservableObject {
    static let shared = TorrentDesktop()
    static let menuKey = "TorrentMenuBar"
    static let notificationsKey = "TorrentNotifications"
    @Published private(set) var menuEnabled: Bool
    @Published private(set) var notificationsEnabled: Bool
    @Published private(set) var requesting = false
    @Published private(set) var problem = ""
    private weak var store: GUIStore?
    private var showWindow: (() -> Void)?
    private var subscriptions = Set<AnyCancellable>()
    private var item: NSStatusItem?
    private var menuVisibility: AnyCancellable?
    private var popover: NSPopover?
    private var menuModel: SwellMenuModel?
    private let menuRates = SwellMenuRates()
    private let menuRateLabel = SwellMenuRateLabel()
    private var alerts = TransferAlerts()
    private let activity = TransferActivityLease()
    private let defaults: UserDefaults
    private let authorize: @MainActor () async throws -> Bool
    private var authorization: Task<Void, Never>?
    private var closing = false

    init(defaults: UserDefaults = .standard, authorize: @escaping @MainActor () async throws -> Bool = {
        guard SwellNativeActions.bundled else { return false }
        return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }) {
        self.defaults = defaults
        self.authorize = authorize
        menuEnabled = defaults.bool(forKey: Self.menuKey)
        notificationsEnabled = defaults.bool(forKey: Self.notificationsKey)
    }

    func start(_ store: GUIStore, openWindow: @escaping () -> Void) {
        guard SwellStoreLifetime.active(store) else { return }
        showWindow = openWindow
        guard self.store !== store else { return }
        if let prior = self.store {
            DiscoverySearches.shared.stop(prior)
            TorrentSources.shared.stop(store: prior)
            closePopover()
            menuRates.clear()
        }
        self.store = store
        closing = false
        #if canImport(Sparkle)
        SwellUpdates.shared.start()
        #endif
        subscriptions.removeAll()
        alerts = TransferAlerts()
        updateMenuBar()
        store.$state
            .map(\.torrents)
            .removeDuplicates(by: LibraryIndex.sharesStorage)
            .sink { [weak self] torrents in
                guard let self else { return }
                activity.update(torrents)
                guard notificationsEnabled else { return }
                for notice in alerts.update(torrents) {
                    post(notice.title, notice.message, type: notice.type, target: notice.target)
                }
            }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self, weak store] _ in
                if let store { SwellStoreLifetime.close(store) }
                self?.stop()
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .swellStoreClosing)
            .sink { [weak self, weak store] note in
                guard let store, note.object as? GUIStore === store else { return }
                self?.stop()
            }
            .store(in: &subscriptions)
        store.$state
            .map { ($0.statusDownRate, $0.statusUpRate) }
            .sink { [weak self] rates in
                guard let self, item != nil else { return }
                menuRates.record(down: rates.0, up: rates.1)
                refreshRates(rates.0, rates.1)
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .torrentDriveWarning)
            .sink { [weak self] event in
                guard let title = event.userInfo?["title"] as? String,
                      let text = event.userInfo?["message"] as? String else { return }
                self?.post(title, text)
            }.store(in: &subscriptions)
        TorrentDriveMonitor.shared.start(store)
        TorrentSources.shared.start(store: store)
        DiscoverySearches.shared.start(store)
    }

    func stop() {
        guard !closing else { return }
        closing = true
        showWindow = nil
        if let store {
            DiscoverySearches.shared.stop(store)
            TorrentSources.shared.stop(store: store)
        }
        store = nil
        subscriptions.removeAll()
        alerts = TransferAlerts()
        cancelAuthorization()
        activity.end()
        closePopover()
        menuRates.clear()
        menuVisibility = nil
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
    }

    private func cancelAuthorization() {
        authorization?.cancel()
        authorization = nil
        requesting = false
    }

    func setMenuEnabled(_ value: Bool) {
        guard !closing else { return }
        defaults.set(value, forKey: Self.menuKey)
        menuEnabled = value
        updateMenuBar()
    }

    func setNotificationsEnabled(_ value: Bool) {
        guard !closing else { return }
        problem = ""
        guard value else {
            cancelAuthorization()
            notificationsEnabled = false
            defaults.set(false, forKey: Self.notificationsKey)
            alerts = TransferAlerts()
            return
        }
        guard !requesting && !notificationsEnabled else { return }
        requesting = true
        authorization = Task { [weak self, authorize] in
            defer {
                if !Task.isCancelled {
                    self?.authorization = nil
                    self?.requesting = false
                }
            }
            do {
                try Task.checkCancellation()
                let allowed = try await authorize()
                guard let self, !Task.isCancelled, !closing else { return }
                if allowed {
                    _ = alerts.update(store?.state.torrents ?? [])
                    notificationsEnabled = true
                    defaults.set(true, forKey: Self.notificationsKey)
                } else {
                    problem = "Allow notifications for Swell in System Settings, then try again."
                }
            } catch {
                if !Task.isCancelled { self?.problem = error.localizedDescription }
            }
        }
    }

    func notify(title: String, body: String, savedSearches: Bool = false) {
        post(title, body, type: savedSearches ? .matches : .drive)
    }

    private func post(_ title: String, _ text: String, type: SwellNotice = .drive, target: String? = nil) {
        guard !closing, notificationsEnabled, SwellNativeActions.bundled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        content.sound = .default
        content.categoryIdentifier = type.rawValue
        if let target { content.userInfo = [SwellNotice.target: target] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    private func refreshRates(_ down: Double, _ up: Double) {
        guard let item, let button = item.button else { return }
        menuRateLabel.update(button, down: down, up: up,
            visible: item.isVisible && !button.isHiddenOrHasHiddenAncestor &&
                button.window?.occlusionState.contains(.visible) == true)
    }

    private func updateMenuBar() {
        guard menuEnabled else {
            closePopover()
            menuRates.clear()
            menuVisibility = nil
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        guard item == nil else { return }
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = SwellMenuIcon.image
        status.button?.setAccessibilityLabel("Swell")
        status.button?.imagePosition = .imageLeading
        status.button?.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        status.button?.target = self
        status.button?.action = #selector(togglePopover)
        item = status
        menuVisibility = NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)
            .sink { [weak self] event in
                guard let self, let window = event.object as? NSWindow, window === item?.button?.window,
                      window.occlusionState.contains(.visible), let store else { return }
                refreshRates(store.state.statusDownRate, store.state.statusUpRate)
            }
        if let store {
            menuRates.record(down: store.state.statusDownRate, up: store.state.statusUpRate)
            refreshRates(store.state.statusDownRate, store.state.statusUpRate)
        }
    }

    private func closePopover() {
        menuModel?.stop()
        menuModel = nil
        popover?.performClose(nil)
    }

    @objc private func togglePopover() {
        guard !closing, let button = item?.button, let store, SwellStoreLifetime.active(store) else { return }
        if let popover, popover.isShown { closePopover(); return }
        if store.libraryWindow.covered && store.state.pollActive { store.send(.poll) }
        let panel = NSPopover()
        panel.behavior = .transient
        panel.delegate = self
        menuRates.record(down: store.state.statusDownRate, up: store.state.statusUpRate)
        let model = SwellMenuModel(store)
        menuModel = model
        let view = SwellStatusPopover(store: store, model: model, rates: menuRates)
        panel.contentViewController = NSHostingController(rootView: view)
        popover = panel
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if !panel.isShown {
            model.stop()
            if popover === panel { popover = nil; menuModel = nil }
        }
    }

    func owns(_ candidate: GUIStore) -> Bool {
        !closing && store === candidate && SwellStoreLifetime.active(candidate)
    }

    func openMain() {
        guard !closing else { return }
        closePopover()
        showWindow?()
        NSApp?.activate()
    }

    func showActivity(_ store: GUIStore) {
        guard owns(store) else { return }
        closePopover()
        NSApp.activate()
        ActivityWindow.show(store)
    }

    func showSettings(_ store: GUIStore) {
        guard owns(store) else { return }
        closePopover()
        NSApp.activate()
        TorrentSettingsWindow.open(store)
    }
}

extension TorrentDesktop: NSPopoverDelegate {
    func popoverWillClose(_ notification: Notification) {
        // A transient popover can dismiss on its own. Stop queued work
        // before the animation finishes, including a click outside it.
        guard (notification.object as? NSPopover) === popover else { return }
        menuModel?.stop()
        menuModel = nil
    }

    func popoverDidClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPopover else { return }
        panel.contentViewController = nil
        if panel === popover {
            menuModel?.stop()
            menuModel = nil
            popover = nil
        }
    }
}

struct TorrentDesktopHosting: ViewModifier {
    let store: GUIStore
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var controls: TorrentLibraryControls
    @EnvironmentObject private var location: TorrentLocationFlow
    @EnvironmentObject private var opens: TorrentOpenQueue
    @ObservedObject private var actions = SwellNativeActions.shared

    func body(content: Content) -> some View {
        content.onAppear {
            let open = openWindow
            actions.connect(store, controls: controls, location: location, opens: opens)
            TorrentDesktop.shared.start(store) { open(id: "main") }
            ActivityWindow.start(store)
        }
        .alert(item: $actions.issue) { issue in
            Alert(title: Text("Swell"), message: Text(issue.message))
        }
    }
}

struct TorrentDesktopSettings: View {
    let store: GUIStore
    @ObservedObject private var desktop = TorrentDesktop.shared

    var body: some View {
        Section {
            // Swift 6.3.3 crashes in IRGen when converting the main-actor
            // methods directly to Binding<Bool> setters. Keep them inline.
            Toggle("Show Swell in the menu bar",
                   isOn: Binding(get: { desktop.menuEnabled },
                                 set: { desktop.setMenuEnabled($0) }))
                .accessibilityHint("Keeps transfers running when you close the window.")
            Toggle("Show transfer, drive and saved search notifications",
                   isOn: Binding(get: { desktop.notificationsEnabled },
                                 set: { desktop.setNotificationsEnabled($0) }))
                .disabled(desktop.requesting)
            if !desktop.problem.isEmpty {
                Label(desktop.problem, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            LabeledContent("Automatic imports") {
                TorrentSourcesButton(store: store)
            }
        } header: {
            Text("Background and notifications")
        } footer: {
            Text("With the menu bar on, transfers continue when you close the window. Click the Swell icon to check rates, change limits or pause transfers.")
        }
        .toggleStyle(.switch)
    }
}
