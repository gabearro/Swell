import SwiftUI

private typealias CatalogState = SwiftUI.State

/// A DHT sample identifies a swarm. Only metadata verified against that
/// identifier reaches this view. The catalog never supplies executable links,
/// peer addresses or alternate sources.
struct DhtSearchHit: Identifiable, Equatable {
    let id: String
    let name: String
    let size: Int64
    let files: Int
    let indexed: Date
    let magnet: URL

    init?(_ row: [String: Any]) {
        guard let hash = row["infoHash"] as? String, Self.valid(hash, bytes: 20),
              let name = row["name"] as? String, !name.isEmpty,
              let size = (row["size"] as? NSNumber)?.int64Value, size >= 0,
              let files = row["files"] as? Int, files > 0 else { return nil }
        let v2 = row["v2Hash"] as? String ?? ""
        guard v2.isEmpty || Self.valid(v2, bytes: 32) else { return nil }
        id = hash.lowercased()
        self.name = name
        self.size = size
        self.files = files
        indexed = Date(timeIntervalSince1970: (row["indexed"] as? NSNumber)?.doubleValue ?? 0)
        var topics = [String]()
        // A DHT routing key for a pure v2 swarm is a truncated SHA-256,
        // never a v1 exact topic. A verified hybrid can advertise both.
        if !v2.lowercased().hasPrefix(id) { topics.append("xt=urn:btih:" + id) }
        if !v2.isEmpty { topics.append("xt=urn:btmh:1220" + v2.lowercased()) }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        if let label = name.addingPercentEncoding(withAllowedCharacters: allowed) { topics.append("dn=" + label) }
        guard let link = URL(string: "magnet:?" + topics.joined(separator: "&")) else { return nil }
        self.magnet = link
    }

    private static func valid(_ text: String, bytes: Int) -> Bool {
        text.utf8.count == bytes * 2 && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    var description: String {
        let count = files == 1 ? "1 file" : "\(files.formatted()) files"
        return "\(formatBytes(Double(size))) · \(count) · \(id.prefix(12))…"
    }
}

private struct DhtIndexStatus {
    var enabled = false
    var running = false
    var count = 0
    var sampled = 0
    var pending = 0
    var nodes = 0
    var message = ""
    var unavailable = ""
    var revision = ""

    init(_ fields: [String: Any] = [:]) {
        enabled = fields["enabled"] as? Bool ?? false
        running = fields["running"] as? Bool ?? false
        count = fields["count"] as? Int ?? 0
        nodes = fields["nodes"] as? Int ?? 0
        sampled = fields["sampled"] as? Int ?? 0
        pending = fields["pending"] as? Int ?? 0
        message = fields["message"] as? String ?? ""
        unavailable = fields["unavailable"] as? String ?? ""
        revision = fields["revision"] as? String ?? ""
    }

    var title: String {
        if enabled && !running { return "Index waiting" }
        if running { return nodes == 0 ? "Connecting to DHT" : "Indexing" }
        return count == 0 ? "Index off" : "Index paused"
    }

    var detail: String {
        if !unavailable.isEmpty { return unavailable }
        if !message.isEmpty { return message }
        if !running { return "Searches stay on this Mac." }
        let contacts = nodes == 1 ? "1 node" : "\(nodes.formatted()) nodes"
        let hashes = sampled == 1 ? "1 hash sampled" : "\(sampled.formatted()) hashes sampled"
        return "\(contacts)  ·  \(hashes)  ·  \(pending.formatted()) pending"
    }
}

/// Separate commands from refreshes so a delayed result can never undo a
/// user action. A closed panel stops polling. The index lives on the worker.
struct DhtSearchPane: View {
    private enum Order: String, CaseIterable {
        case ranked = "Relevance", recent = "Newest Indexed", size = "Largest First", title = "Name"
    }
    let store: GUIStore
    let review: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @StateObject private var read = ConnectionSession()
    @StateObject private var command = ConnectionSession()
    @CatalogState private var query = ""
    @CatalogState private var lastQuery: String?
    @CatalogState private var status = DhtIndexStatus()
    @CatalogState private var hits: [DhtSearchHit] = []
    @CatalogState private var selection: String?
    @CatalogState private var order = Order.ranked
    @CatalogState private var clearing = false
    @CatalogState private var explaining = false

    private struct RefreshKey: Equatable {
        let term: String
        let enabled: Bool
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var current: DhtSearchHit? {
        guard lastQuery == term else { return nil }
        return hits.first { $0.id == selection }
    }
    private var visible: [DhtSearchHit] {
        switch order {
        case .ranked: return hits
        case .recent: return hits.sorted { $0.indexed > $1.indexed }
        case .size: return hits.sorted { $0.size > $1.size }
        case .title: return hits.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search indexed names or info hashes", text: $query)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit { refresh(force: true) }
                if !query.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { query = ""; focused = true }
                        .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                }
                Divider().frame(height: 16)
                Picker("Order", selection: $order) {
                    ForEach(Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize().controlSize(.small)
            }
            .padding(.horizontal, 10).frame(height: 36)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
            indexControls
            if hits.isEmpty || lastQuery != term {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                results
            }
            footer
        }
        .onAppear { focused = true }
        .task(id: RefreshKey(term: term, enabled: status.enabled)) {
            if lastQuery != nil && lastQuery != term {
                read.cancel()
                do { try await Task.sleep(for: .milliseconds(210)) } catch { return }
            }
            while !Task.isCancelled {
                refresh()
                do { try await Task.sleep(for: .seconds(status.enabled ? 3 : 15)) } catch { return }
            }
        }
        .onDisappear { read.cancel(); command.cancel() }
        .alert("Clear the DHT index?", isPresented: $clearing) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Index", role: .destructive) { change("index-clear") }
        } message: {
            Text("This pauses indexing and removes local search results. Your library and downloaded files stay in place.")
        }
    }

    private var indexControls: some View {
        HStack(spacing: 10) {
            Image(systemName: "network")
                .font(.title2).foregroundStyle(status.running ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(status.title).fontWeight(.semibold)
                    Text("·  \(status.count.formatted()) verified").foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(status.detail).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).help(status.detail)
            }
            Spacer(minLength: 4)
            if command.busy { ProgressView().controlSize(.small) }
            Button(status.enabled ? "Pause" : status.count == 0 ? "Start Indexing" : "Resume Indexing") {
                change(status.enabled ? "index-pause" : "index-start")
            }
            .disabled(command.busy || lastQuery == nil || (!status.enabled && !status.unavailable.isEmpty))
            .help("Index public swarm metadata while the app is running. Your peers can see your network address.")
            Menu {
                Button("How DHT Search Works") { explaining = true }
                Divider()
                Button("Clear Index…", role: .destructive) { clearing = true }
                    .disabled(command.busy || (status.count == 0 && !status.enabled))
            } label: { Label("Index options", systemImage: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
            .popover(isPresented: $explaining) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("DHT Index").font(.headline)
                    Text("This Mac asks DHT nodes for a sample of public swarms. It contacts peers to verify names and sizes. Peers can see your network address.")
                    Text("Your searches stay local. The catalog holds up to 50,000 titles and grows over time. Some swarms have no reachable metadata source.")
                    Text("Indexing stays on until paused. Review a result to choose files and a destination before downloading.")
                }.frame(width: 295).fixedSize(horizontal: false, vertical: true).padding()
            }
        }
    }

    @ViewBuilder private var empty: some View {
        if query.utf8.count > 512 {
            ContentUnavailableView("Enter a Shorter Search", systemImage: "magnifyingglass")
        } else if lastQuery != term {
            if read.error.isEmpty { ProgressView("Searching the local index…") }
            else { ContentUnavailableView("Index Unavailable", systemImage: "externaldrive.badge.exclamationmark") }
        } else if status.count == 0 {
            ContentUnavailableView {
                Label(status.enabled ? "Waiting for Verified Metadata" : "Build Your DHT Index",
                      systemImage: "circle.hexagongrid")
            } description: {
                Text(status.enabled
                     ? "Titles appear as peers share their metadata. You can close this window while the index grows."
                     : "Start indexing to discover public torrents. Peers can see your network address. Search terms stay local. No files download until you choose a result.")
            }
        } else {
            ContentUnavailableView.search(text: term)
        }
    }

    private var results: some View {
        List(visible, selection: $selection) { hit in
            HStack(spacing: 10) {
                Image(systemName: hit.files == 1 ? "doc" : "folder").frame(width: 20)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: hit.name).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: hit.description).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text(hit.indexed, style: .relative).font(.caption).foregroundStyle(.secondary)
                    .help("Time since this entry was indexed")
            }
            .padding(.vertical, 3).tag(hit.id)
            .contentShape(Rectangle())
            .help(hit.name + "\n" + hit.id)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(hit.name))
            .accessibilityValue(Text(hit.description))
        }
        .listStyle(.bordered)
    }

    private var footer: some View {
        HStack {
            if !command.error.isEmpty || !read.error.isEmpty {
                let error = command.error.isEmpty ? read.error : command.error
                Text(error).font(.callout).foregroundStyle(.red).lineLimit(2).help(error)
                Button("Retry") { command.error = ""; refresh(force: true) }
            } else if lastQuery == term {
                Text(hits.count == 100 ? "Showing the first 100" :
                        (hits.count == 1 ? "1 result" : "\(hits.count) results"))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Review & Add…") { if let current { review(current.magnet) } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(command.busy || current == nil)
        }
    }

    private func change(_ operation: String) {
        guard !command.busy else { return }
        read.cancel()
        command.request(store, operation) { fields in
            status = DhtIndexStatus(fields)
            if operation == "index-clear" { selection = nil; hits = [] }
            refresh(force: true)
        }
    }

    private func refresh(force: Bool = false) {
        guard !command.busy, query.utf8.count <= 512 else { return }
        let needle = term
        if force { read.cancel() }
        guard !read.busy else { return }
        let previous = lastQuery == needle && !force ? status.revision : ""
        read.request(store, "index-search", data: ["query": needle, "revision": previous]) { fields in
            guard needle == term else { return }
            status = DhtIndexStatus(fields)
            if let rows = fields["results"] as? [[String: Any]] {
                hits = rows.compactMap(DhtSearchHit.init)
                if lastQuery != needle || !hits.contains(where: { $0.id == selection }) {
                    selection = hits.first?.id
                }
            }
            lastQuery = needle
        }
    }
}
