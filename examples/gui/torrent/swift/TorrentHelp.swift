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
                ("Run a command", "Press ⌘K and type a torrent name, a detail tab or an action. Use ↑ and ↓ to choose, Return to run and Escape to cancel. Searching here stays on this Mac. Selecting a torrent keeps any filters that still match it."),
                ("View a collection", "Choose a status or tag above the torrent list. Use View → Layout → Transfer Table to compare columns. Click a column heading to sort and click again to reverse the order."),
                ("Save a smart collection", "Choose View → Filter and Sort → Smart Collections → New Smart Collection. Match all or any conditions for status, current traffic, available copies, download folder, share ratio or time since data moved. The folder includes subfolders. Choose Unknown for missing copy counts and None recorded for missing activity times."),
                ("Change a smart collection", "Select the collection and press ⌘K, then choose Edit Smart Collection. You can rename it, change its rules or delete it. Your torrents and files stay in place."),
                ("Adjust row height", "Choose View → Filter and Sort → Compact Rows to see more transfers. Turn it off to see transfer speeds and tags in the sidebar."),
                ("Change multiple transfers", "Command-click individual rows or Shift-click a range. Open Actions using the ellipsis in the toolbar, or use the Transfer menu. In Tags, a dash means only some selected transfers have that tag. Choose it to add the tag to the rest."),
                ("Reorder the queue", "Clear filters and choose Queue Order with Reverse Order off. Drag rows into place. Queue Priority lets you give selected downloads more or less of the available bandwidth."),
                ("Let stalled downloads yield", "New libraries start with four download slots. In Settings → Downloads, change this limit or set it to zero for unlimited downloads. When another download is waiting, a download with no progress and no ready source for 90 seconds can yield its slot. Swell keeps up to two in standby to look for useful peers. Seeding doesn’t take a download slot."),
                ("Pause or limit speed temporarily", "For selected transfers, choose Actions → Temporary Controls. For all transfers, choose Transfer → Bandwidth. Pick a pause or a speed limit for 15 minutes, an hour or until tomorrow. Choose Keep Paused to cancel a selected transfer’s automatic restart."),
                ("Seed until healthy", "Choose Actions → Transfer Limits and enter the number of other complete copies you want Swell to observe. Automatic pausing requires that many independent copies for 30 seconds. Tracker estimates do not count. Protect the last seed is on by default and keeps sharing when Swell sees no other complete copy. You can still pause manually."),
                ("Inspect one transfer", "Select a row and drag the divider to resize the details pane. Press ⌃⌘S to toggle the sidebar. In Transfer Table, double-click a row to expand its details."),
                ("Remove a transfer", "Select one transfer and choose Transfer → Remove. Removing it from the library keeps its downloaded files.")
            ]
            case .storage: [
                ("Choose the default folder", "In Settings → Downloads, choose the default folder for new torrents. You can also set separate folders for incomplete and completed downloads."),
                ("Move an existing download", "Select the transfer and choose Actions → Change Download Folder. Choose the parent folder and check the proposed location. Choose Move Data to copy and verify the data before removing the old copy."),
                ("Reconnect files you already moved", "Choose Use Existing Folder in the location review. For a read-only seed, choose Locate Existing Files. If a drive went offline, reconnect the original volume first."),
                ("Preview a file", "In Files, type in Filter Files to find a path. Select a row and press Space for Quick Look. Completed files open directly. For supported text and media still downloading, Swell previews a temporary excerpt from the verified beginning. Some formats need the whole file."),
                ("Use Finder Services", "In Finder, select a .torrent file and choose Services → Add Torrents to Swell. To reconnect content, select the transfer folders or original seed files in one parent folder, then choose Locate Existing Files in Swell. Show Transfer Status in Swell also works on downloaded content."),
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
                ("Find a setting", "Open Settings with ⌘, and press ⌘F. Type a feature, like backup or proxy. Use the arrow keys to browse matches. You can edit several panes before you press ⌘S. General and Library preferences take effect immediately."),
                ("Organize the library", "In Settings → Library, change layout, row density or sorting and edit smart collections. You can also back up or restore the library here. For drive checks and safe ejection, open Settings → Downloads → Manage Drives."),
                ("Set search defaults", "Settings → Search controls DHT indexing, background availability checks, result grouping and file name matching. Saved search alerts use local matches and require notifications."),
                ("Set seeding goals", "In Settings → Seeding, choose defaults for new transfers. To change goals on existing transfers, select them in the library and choose Actions → Transfer Limits."),
                ("Record activity", "Settings → General → Activity history keeps up to 24 hours of measurements on this Mac. Open Activity to review or clear them. Turning recording off keeps past samples."),
                ("Update Swell", SwellBuild.current.supportsUpdates
                    ? "Choose Swell → Check for Updates. In Settings → General, turn on automatic downloads to install updates when you quit."
                    : "Choose Swell → View GitHub Releases to download a new build. Find your version in Settings → General."),
                ("Limit speed or concurrency", "Open Settings → Bandwidth to set speed limits and schedules. Use Settings → Downloads to limit simultaneous downloads. Choose Actions → Transfer Limits for selected transfers."),
                ("Switch bandwidth profiles", "In Settings → Bandwidth, choose Unlimited, Balanced, Background or Custom. Choose Settings and Schedule to return to your usual limits. Transfer → Bandwidth switches profiles immediately."),
                ("Adjust upload slots", "In Settings → Network → Peers, Automatic adjusts the number of recipients for each torrent. Choose Fixed to set a limit. This controls uploads only."),
                ("Control discovery and incoming peers", "Review discovery defaults in Settings → BitTorrent. Network contains connection settings. NAT controls port mapping, incoming TCP connections and incoming WebRTC offers. Turning off automatic mapping alone doesn’t block directly reachable IPv6 connections."),
                ("Import automatically", "In Settings → General, open Feeds and Watch Folders. Review the source, filters and destination. New imports start paused by default."),
                ("Use the menu bar", "In Settings → General, turn on Show Swell in the menu bar to keep transfers running when the window closes. Click the Swell icon to add a torrent, change bandwidth limits or filter transfers. Click a graph to open Activity. Click a transfer to inspect it, or right-click for Finder and temporary controls."),
                ("Act on a notification", "Enable notifications in Settings → General. Show a completed transfer in Finder, retry a failed transfer or check an unavailable drive. Saved search notifications open your saved searches."),
                ("Use the Shortcuts app", "Look for Swell in Shortcuts to get transfer status, pause or resume all transfers, change the bandwidth profile or review a magnet link. Shortcuts requires a build with App Intents metadata."),
                ("Use the local Web UI", "In Settings → General, turn on remote control. Open the displayed address on this Mac and paste the session key. Keep the key private. Turning off remote control or quitting the app ends access.")
            ]
            case .shortcuts: [
                ("Add a torrent", "⌘N"), ("Filter the library", "⌘F"), ("Search for torrents", "⇧⌘F"),
                ("Open Command Palette", "⌘K"), ("Quick Look in Files", "Space"),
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
        .neutralInitialFocus()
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
