import SwiftUI

/// The help window is independent of the transfer store. It can stay open
/// alongside the library or Settings without subscribing to progress updates.
@MainActor
enum TorrentHelpWindow {
    private static let window: NSWindow = {
        let w = NSWindow(contentViewController: NSHostingController(rootView: TorrentHelp()))
        w.title = "Swell Help"
        w.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        w.isReleasedWhenClosed = false
        w.tabbingMode = .disallowed
        w.setContentSize(NSSize(width: 732, height: 472))
        w.center()
        w.setFrameAutosaveName("CpsTorrent.Help")
        return w
    }()

    static func show() {
        window.makeKeyAndOrderFront(nil)
    }
}

struct TorrentHelp: View {
    enum Topic: String, CaseIterable {
        case start = "Add and find torrents"
        case organize = "Manage transfers"
        case storage = "Files and storage"
        case pieces = "Piece map"
        case peers = "Peers and trackers"
        case settings = "Settings and access"
        case shortcuts = "Keyboard shortcuts"

        var symbol: String {
            switch self {
            case .start: "plus.circle"
            case .organize: "list.bullet"
            case .storage: "externaldrive"
            case .pieces: "square.grid.3x3"
            case .peers: "network"
            case .settings: "gearshape"
            case .shortcuts: "keyboard"
            }
        }

        // Each entry answers one task. The shortcut topic uses key equivalents
        // in the second column, which keeps the action names searchable too.
        var entries: [(String, String)] {
            switch self {
            case .start: [
                ("Add a download", "Choose File → Add Torrent. Open a .torrent file or paste a magnet link. Review the files and download folder, then choose Add Torrent. Select Start paused to wait before downloading."),
                ("Search for a torrent", "Choose File → Search Torrents and select a source. The DHT index grows as this Mac contacts public peers and verifies names. Peers can see your network address. Choose a result to review it before adding it."),
                ("Find a transfer you already added", "Choose View → Filter Torrents. If a transfer is missing, choose View → Filter and Sort → Clear Filters."),
                ("Create a torrent", "In Add Torrent, choose Create. Select the file or folder to share and review the format and trackers. Saving a .torrent file and starting to seed it are separate steps.")
            ]
            case .organize: [
                ("View a collection", "Choose a status or tag above the torrent list. Use View → Layout → Transfer Table to compare columns. Click a column heading to sort and click again to reverse the order."),
                ("Adjust row height", "Choose View → Filter and Sort → Compact Rows to see more transfers. Turn it off to see transfer speeds and tags in the sidebar."),
                ("Change multiple transfers", "Command-click individual rows or Shift-click a range. Open Actions using the ellipsis in the toolbar, or use the Transfer menu. In Tags, a dash means only some selected transfers have that tag. Choose it to add the tag to the rest."),
                ("Reorder the queue", "Clear filters and choose Queue Order with Reverse Order off. Drag rows into place. Queue Priority lets you give selected downloads more or less of the available bandwidth."),
                ("Inspect one transfer", "Select a row and drag the divider to resize the details pane. Press ⌃⌘S to toggle the sidebar. In Transfer Table, double-click a row to expand its details."),
                ("Remove a transfer", "Select one transfer and choose Transfer → Remove. Removing it from the library keeps its downloaded files.")
            ]
            case .storage: [
                ("Choose the default folder", "In Settings → Downloads, choose the default folder for new torrents. You can also set separate folders for incomplete and completed downloads."),
                ("Move an existing download", "Select the transfer and choose Actions → Change Download Folder. Choose the parent folder and check the proposed location. Choose Move Data to copy and verify the data before removing the old copy."),
                ("Reconnect files you already moved", "Choose Use Existing Folder in the location review. For a read-only seed, choose Locate Existing Files. If a drive went offline, reconnect the original volume first."),
                ("Choose individual files", "In Files, use the Priority column. Skip leaves a file out. Download Only This File changes the rest of the selection too. All Files applies even to rows hidden by a search."),
                ("Stream a file", "Choose Stream to give upcoming pieces deadlines. Sequential requests pieces in file order. For supported media, click Play to watch verified data as it arrives. Seeking moves the priority window. Closing the player restores the saved priority."),
                ("Check free space", "Open the drive summary in the status bar to compare the remaining downloads with the space available on each drive.")
            ]
            case .pieces: [
                ("Read progress", "The percentage in the transfer table follows the selected files. The strip represents pieces across the whole torrent, including files you skipped."),
                ("Choose a layer", "In Pieces, choose State for local progress, Availability for how many peers have each piece, or Requests for outstanding blocks. In a short pane, open Piece Summary for counts and the color key."),
                ("Find rare pieces", "Availability counts connected peers. Gray means none reports a copy. The strongest blue marks the rarest pieces. One shade means all available pieces have the same count. Hover for an exact count. Normal downloads favor rare pieces and work already in progress."),
                ("Inspect a piece", "Click the grid to pin a piece. Use the arrow keys to move the selection or enter a piece number. Open Details to see file ranges, blocks and sources."),
                ("Understand amber checks", "Optimistic checks can begin when independent peers agree on sampled blocks. Amber marks a pending check. The client still verifies the full piece before counting it as complete.")
            ]
            case .peers: [
                ("Inspect a connection", "Double-click a peer to see connection details, requests, capabilities and history. Open Legend for the symbols. An advertised capability shows what a peer supports."),
                ("Read connection origins", "Incoming IPv4 or IPv6 means this Mac accepted the connection. Holepunch identifies a direct uTP connection established through an introduction. Double-click a peer to see its introduction history."),
                ("Connect to WebTorrent peers", "Public v1 and hybrid torrents with ws:// or wss:// trackers can connect to WebRTC peers, including browsers. WebRTC uses DTLS encryption. Peers, trackers and Google’s STUN service can see your public IP. Turn it off in Settings → BitTorrent → Peers and transport. A proxy, network binding, IP blocklist or Force RC4 also disables it."),
                ("Understand a relay refusal", "NotConnected means the introducer had no connection to that peer. The client can still connect directly or use a different introducer. History shows whether the request came from peer exchange or a DHT lookup."),
                ("Check tracker exchange", "TEX means a peer advertised tracker exchange. Check Trackers for actual messages, accepted URLs and successful announces. History explains rejected suggestions."),
                ("Troubleshoot a quiet transfer", "Check the queue, selected files and destination drive first. Review Overview for network events, then inspect the trackers and peer history. A trackerless public torrent can use the DHT. Private torrents have stricter discovery rules.")
            ]
            case .settings: [
                ("Update Swell", SwellBuild.current.supportsUpdates
                    ? "Choose Swell → Check for Updates. In Settings → General, turn on automatic downloads to install updates when you quit."
                    : "Choose Swell → View GitHub Releases to download a new build. Find your version in Settings → General."),
                ("Limit speed or concurrency", "In Settings → Bandwidth, set upload and download limits, the maximum number of simultaneous downloads and a schedule. Use Actions → Transfer Limits for the selected transfers."),
                ("Adjust upload slots", "In Settings → Network → Connections → Peers, Automatic adjusts the number of recipients for each torrent. Choose Fixed to set a limit. This controls uploads only."),
                ("Control discovery and incoming peers", "Review discovery defaults in Settings → BitTorrent. Network contains connection settings. NAT controls port mapping, incoming TCP connections and incoming WebRTC offers. Turning off automatic mapping alone doesn’t block directly reachable IPv6 connections."),
                ("Import automatically", "In Settings → General, open Feeds and Watch Folders. Review the source, filters and destination. New imports start paused by default."),
                ("Use the local Web UI", "In Settings → General, turn on remote control. Open the displayed address on this Mac and paste the session key. Keep the key private. Turning off remote control or quitting the app ends access.")
            ]
            case .shortcuts: [
                ("Add a torrent", "⌘N"), ("Filter the library", "⌘F"), ("Search for torrents", "⇧⌘F"),
                ("Go back", "⌘["), ("Go forward", "⌘]"),
                ("Overview, Files, Peers, Trackers, Pieces", "⌘1 – ⌘5"),
                ("Toggle sidebar", "⌃⌘S"), ("Show or hide table details", "⌘I"), ("Expand or restore table details", "⇧⌘I"),
                ("Review removal of a transfer", "⌘⌫"), ("Open Settings", "⌘,"),
                ("Open Swell Help", "⌘?")
            ]
            }
        }

        func matches(_ text: String) -> Bool {
            text.isEmpty || rawValue.localizedStandardContains(text) ||
                entries.contains { $0.0.localizedStandardContains(text) || $0.1.localizedStandardContains(text) }
        }
    }

    @LibraryState private var topic: Topic
    @LibraryState private var query: String

    init(topic: Topic = .start, query: String = "") {
        _topic = LibraryState(initialValue: topic)
        _query = LibraryState(initialValue: query)
    }

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let topics = Topic.allCases.filter { $0.matches(term) }
        let current = topics.contains(topic) ? topic : topics.first
        NavigationSplitView {
            List(topics, id: \.self, selection: Binding<Topic?>(
                get: { current }, set: { if let value = $0 { topic = value } }
            )) { page in
                Label(page.rawValue, systemImage: page.symbol).tag(page)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 190, ideal: 214, max: 272)
            .accessibilityLabel("Help topics")
        } detail: {
            if let current { article(current).id(current) }
            else { ContentUnavailableView.search(text: term) }
        }
        .searchable(text: $query, placement: .toolbar, prompt: "Search Help")
        .frame(minWidth: 580, idealWidth: 732, minHeight: 340, idealHeight: 472)
    }

    private func article(_ page: Topic) -> some View {
        let items = page.entries
        return ScrollView {
            VStack(alignment: .leading, spacing: page == .shortcuts ? 8 : 19) {
                Text(page.rawValue).font(.title.weight(.semibold)).accessibilityAddTraits(.isHeader)
                ForEach(items.indices, id: \.self) { i in
                    let (name, value) = items[i]
                    if page == .shortcuts {
                        HStack(alignment: .firstTextBaseline, spacing: 16) {
                            Text(name)
                            Spacer(minLength: 0)
                            Text(value).monospacedDigit().fixedSize()
                        }
                        .accessibilityElement(children: .combine)
                        if i + 1 != items.count { Divider() }
                    } else {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(name).font(.headline).accessibilityAddTraits(.isHeader)
                            Text(value).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(24)
            .textSelection(.enabled)
        }
    }
}
