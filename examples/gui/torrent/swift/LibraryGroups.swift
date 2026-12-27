import SwiftUI

enum LibraryGroup: Hashable {
    case all, untagged, tag(String)

    var title: String {
        switch self {
        case .all: "All groups"
        case .untagged: "Untagged"
        case .tag(let name): name
        }
    }

    // Keep tag colors stable when the list is resorted or a new tag appears.
    static func tagColor(_ name: String) -> Color {
        let colors: [Color] = [.pink, .orange, .yellow, .green, .teal, .blue, .purple, .indigo]
        let index = name.lowercased().utf8.reduce(0) { ($0 &* 31) &+ Int($1) }
        return colors[Int(index.magnitude % UInt(colors.count))]
    }

    func includes(_ labels: [String]) -> Bool {
        switch self {
        case .all: true
        case .untagged: labels.isEmpty
        case .tag(let name): labels.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
    }

    /// Dropping the last manual tag removes its menu entry. Match the
    /// remaining spelling when another transfer uses different casing.
    func available(in labels: [String]) -> LibraryGroup {
        guard case .tag(let name) = self else { return self }
        guard let label = labels.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
        else { return .all }
        return .tag(label)
    }

    static func cleanLabel(_ value: String) -> String? {
        let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.unicodeScalars.count <= 64,
              !label.contains(","), label.rangeOfCharacter(from: .controlCharacters) == nil
        else { return nil }
        return label
    }

    static func labels(_ row: Torrent, rules: [LibraryRule]) -> [String] {
        if row.tags.isEmpty && rules.isEmpty { return [] }
        var result: [String] = []
        var keys = Set<String>()
        for source in row.tags.split(separator: ",") {
            if let label = cleanLabel(String(source)), keys.insert(label.lowercased()).inserted {
                result.append(label)
            }
        }
        for rule in rules where rule.matches(row) && keys.insert(rule.label.lowercased()).inserted {
            result.append(rule.label)
        }
        return result
    }
}

struct LibraryRule: Codable, Equatable, Identifiable {
    enum Field: String, CaseIterable, Codable {
        case name = "Name", folder = "Download folder", tracker = "Tracker host"

        var comparison: String { self == .tracker ? "is under" : "contains" }
    }
    var id = UUID()
    var label = ""
    var field = Field.name
    var pattern = ""

    var normalized: LibraryRule? {
        guard let label = LibraryGroup.cleanLabel(label) else { return nil }
        var query = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if field == .tracker {
            query = query.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            guard !query.contains(where: { $0.isWhitespace || "/,?#@".contains($0) }) else { return nil }
        }
        guard !query.isEmpty else { return nil }
        return LibraryRule(id: id, label: label, field: field, pattern: query)
    }

    func matches(_ row: Torrent) -> Bool {
        switch field {
        case .name: return row.name.localizedCaseInsensitiveContains(pattern)
        case .folder: return row.downloadDir.localizedCaseInsensitiveContains(pattern)
        case .tracker:
            return row.trackerHosts.split(separator: ",").contains { host in
                let value = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return value == pattern || value.hasSuffix("." + pattern)
            }
        }
    }

    static let storageKey = "CpsTorrent.libraryRules.v1"

    static func load(_ defaults: UserDefaults?) -> [LibraryRule] {
        guard let data = defaults?.data(forKey: storageKey),
              let rules = try? JSONDecoder().decode([LibraryRule].self, from: data) else { return [] }
        return rules.compactMap(\.normalized)
    }
}

struct LibraryGroupPicker: View {
    let controls: TorrentLibraryControls
    let selected: LibraryGroup
    let labels: [String]

    var body: some View {
        Picker("Tags", selection: Binding(get: { selected.available(in: labels) },
                                          set: { controls.group = $0 })) {
            Text("All Groups").tag(LibraryGroup.all)
            Text("Untagged").tag(LibraryGroup.untagged)
            Divider()
            ForEach(labels, id: \.self) { tag in
                Text(tag).tag(LibraryGroup.tag(tag))
            }
        }
    }
}

struct LibraryRuleEditor: View {
    @ObservedObject var controls: TorrentLibraryControls
    @LibraryState private var draft: [LibraryRule]
    @Environment(\.dismiss) private var dismiss

    init(controls: TorrentLibraryControls) {
        self.controls = controls
        _draft = LibraryState(initialValue: controls.rules)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Automatic Groups").font(.headline)
            Text("Each matching rule adds a group to the transfer. Host rules include subdomains. Manual tags stay in place when a rule changes.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(spacing: 10) {
                    if draft.isEmpty {
                        Text("Add a rule to group matching transfers automatically.")
                            .foregroundStyle(.secondary).padding(.top, 40)
                    }
                    ForEach($draft) { $rule in
                        HStack(spacing: 8) {
                            TextField("Group name", text: $rule.label)
                            Picker("Match", selection: $rule.field) {
                                ForEach(LibraryRule.Field.allCases, id: \.self) { field in
                                    Text(field.rawValue).tag(field)
                                }
                            }.labelsHidden().frame(width: 142)
                            Text(rule.field.comparison).foregroundStyle(.secondary)
                            TextField(rule.field == .tracker ? "example.org" : "Text", text: $rule.pattern)
                            Button {
                                let id = rule.id
                                draft.removeAll { $0.id == id }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove rule")
                        }
                    }
                }
                .padding(3)
            }
            .frame(height: 180)
            HStack {
                Button("Add Rule", systemImage: "plus") { draft.append(LibraryRule()) }
                Spacer()
                if draft.contains(where: { $0.normalized == nil }) {
                    Text("Use a group of 1–64 characters and a match value.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    controls.setRules(draft.compactMap(\.normalized))
                    dismiss()
                }
                .disabled(draft.contains { $0.normalized == nil })
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 630)
    }
}

struct LibraryTagEditor: View {
    let count: Int
    let apply: (String) -> Bool
    @LibraryState private var tag = ""
    @LibraryState private var unavailable = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(count == 1 ? "Add Tag" : "Tag \(count) Transfers").font(.headline)
            TextField("Tag name", text: $tag)
            Text("Use up to 64 characters without commas. Tags appear in the Groups menu.")
                .font(.callout).foregroundStyle(.secondary)
            if unavailable {
                Text("A transfer changed or was removed. Close this sheet and select the transfers again.")
                    .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Tag") {
                    guard let name = LibraryGroup.cleanLabel(tag) else { return }
                    if apply(name) { dismiss() } else { unavailable = true }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(LibraryGroup.cleanLabel(tag) == nil)
            }
        }
        .padding(22)
        .frame(width: 390)
    }
}
