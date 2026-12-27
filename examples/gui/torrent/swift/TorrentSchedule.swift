import SwiftUI

private typealias ScheduleState = SwiftUI.State

/// Native schedule editor uses decimal text drafts so an unfinished number
/// can never silently turn into an unlimited rate.
struct TransferScheduleRule: Codable, Equatable {
    let name: String
    let days, start, end, download, upload: Int

    static func decode(_ text: String) -> [TransferScheduleRule]? {
        if text.isEmpty { return [] }
        return try? JSONDecoder().decode([Self].self, from: Data(text.utf8))
    }
}

struct ScheduleDraft: Identifiable {
    let id = UUID()
    static let maxRules = 128
    static let maxRate = 10_000_000
    var name: String
    var days: Int
    var start, end: Int
    var download, upload: String

    init(_ rule: TransferScheduleRule) {
        name = rule.name
        days = rule.days
        start = rule.start
        end = rule.end
        download = String(rule.download)
        upload = String(rule.upload)
    }

    var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func rate(_ text: String) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespaces)),
              (0...Self.maxRate).contains(value) else { return nil }
        return value
    }

    var issue: String? {
        if cleanName.isEmpty || cleanName.unicodeScalars.count > 128 { return "Use a name with 1 to 128 characters." }
        if !(1...127).contains(days) { return "Select at least one starting day." }
        if !(0..<1440).contains(start) || !(0..<1440).contains(end) { return "Choose valid times." }
        if Self.rate(download) == nil || Self.rate(upload) == nil {
            return "Use whole numbers from 0 to \(Self.maxRate.formatted()) KiB/s."
        }
        return nil
    }

    var record: TransferScheduleRule? {
        guard issue == nil, let down = Self.rate(download), let up = Self.rate(upload) else { return nil }
        return TransferScheduleRule(name: cleanName, days: days, start: start, end: end, download: down, upload: up)
    }

    static func encode(_ drafts: [Self]) -> String? {
        guard drafts.count <= maxRules else { return nil }
        let rules = drafts.compactMap(\.record)
        guard rules.count == drafts.count, let bytes = try? JSONEncoder().encode(rules),
              bytes.count <= 65_536 else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    mutating func setDay(_ index: Int, on: Bool) {
        if on { days |= 1 << index } else { days &= ~(1 << index) }
    }

    func usesDay(_ index: Int) -> Bool { days & (1 << index) != 0 }

    // DatePicker edits a clock, not a calendar date. Use a fixed reference
    // day without DST transitions and send local wall-clock minutes.
    static func clock(_ minutes: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: Double(minutes) * 60)
    }

    static func minutes(_ date: Date) -> Int {
        let mins = Int(floor(date.timeIntervalSinceReferenceDate / 60))
        return ((mins % 1440) + 1440) % 1440
    }

    var timing: String {
        if start == end { return "24 hours from the start time on each selected day." }
        if end < start { return "Overnight, starting on each selected day." }
        return "Starts on each selected day and stops at the end time."
    }
}

struct TransferScheduleSettings: View {
    @ObservedObject var store: GUIStore
    @ScheduleState private var editing = false
    @ScheduleState private var explainingQueue = false

    private var summary: String {
        let limits = store.state.effectiveBandwidth
        if limits.limitUntil > 0 { return "\(limits.currentName) until \(SwellProfiles.time(limits.limitUntil))" }
        if limits.current != "automatic" { return "\(limits.currentName) profile" }
        return store.state.activeSchedule.isEmpty ? "No schedule active" : "Active schedule · \(store.state.activeSchedule)"
    }

    private var queueDetails: String {
        "After 90 seconds without data and with no available source, a download can give up its slot. Up to two stalled downloads keep looking for peers and can return when a source becomes available."
    }

    var body: some View {
        let valid = (0...100_000).contains(Int(store.state.maxConcurrent) ?? -1)
        let active = summary
        Group {
            HStack(spacing: 8) {
                Text("Concurrent downloads")
                Spacer(minLength: 0)
                Text(valid ? "0 = unlimited" : "Use 0–100,000")
                    .font(.callout).foregroundStyle(valid ? Color.secondary : .red)
                TextField("Concurrent downloads", text: $store.state.maxConcurrent, prompt: Text("4"))
                    .labelsHidden().textFieldStyle(.roundedBorder)
                    .monospacedDigit().multilineTextAlignment(.trailing).frame(width: 84)
                    .help("Use 0 for unlimited downloads or a whole number up to 100,000.")
            }
            HStack(spacing: 6) {
                let title = "Let stalled downloads yield their slots"
                Text(title).accessibilityHidden(true)
                Button { explainingQueue.toggle() } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("How automatic queuing works")
                    .help(queueDetails)
                    .popover(isPresented: $explainingQueue) {
                        Text(queueDetails).frame(width: 268, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true).padding(14)
                    }
                Spacer(minLength: 0)
                Toggle(title, isOn: Binding(
                    get: { store.state.automaticQueue },
                    set: { enabled in
                        guard SwellStoreLifetime.active(store) else { return }
                        store.send(.library([], "automaticQueue", enabled ? "on" : "off"))
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .help(queueDetails)
            }
            HStack(spacing: 8) {
                SwellProfiles.menu(store: store)
                    .fixedSize().help("Profiles apply now. Saving new speed limits or a schedule returns to those settings.")
                Text(active).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    .help(active).accessibilityLabel(active)
                Spacer(minLength: 0)
                Button { editing = true } label: {
                    Label("Schedule…", systemImage: "calendar.badge.clock")
                }
                .fixedSize().help("Set bandwidth limits by day and time")
                .sheet(isPresented: $editing) { ScheduleEditor(store: store) }
            }
        }
    }
}

private struct ScheduleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ScheduleState private var drafts: [ScheduleDraft]
    @ScheduleState private var selection: UUID?
    @ScheduleState private var unreadable: Bool
    let store: GUIStore

    init(store: GUIStore) {
        self.store = store
        let rules = TransferScheduleRule.decode(store.state.scheduleRules)
        let rows = rules?.map(ScheduleDraft.init) ?? []
        _drafts = ScheduleState(initialValue: rows)
        _selection = ScheduleState(initialValue: rows.first?.id)
        _unreadable = ScheduleState(initialValue: rules == nil)
    }

    private func add() {
        let name = "Schedule \(drafts.count + 1)"
        drafts.append(ScheduleDraft(TransferScheduleRule(name: name, days: 31, start: 540, end: 1020,
                                                        download: 0, upload: 0)))
        selection = drafts.last?.id
    }

    private var selectedIndex: Int? { drafts.firstIndex { $0.id == selection } }

    private func remove() {
        guard let index = selectedIndex else { return }
        drafts.remove(at: index)
        selection = drafts.isEmpty ? nil : drafts[min(index, drafts.count - 1)].id
    }

    private func move(_ step: Int) {
        guard let index = selectedIndex, drafts.indices.contains(index + step) else { return }
        drafts.swapAt(index, index + step)
    }

    private var sidebar: some View {
        VStack(spacing: 8) {
            List(selection: $selection) {
                ForEach(drafts) { row in
                    HStack {
                        Text(row.cleanName.isEmpty ? "Untitled" : row.cleanName)
                            .lineLimit(1)
                        if let issue = row.issue {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.orange).help(issue)
                        }
                    }
                    .tag(row.id)
                }
            }
            .listStyle(.bordered)
            HStack {
                Button(action: add) { Image(systemName: "plus") }
                    .disabled(drafts.count >= ScheduleDraft.maxRules)
                    .help("Add schedule").accessibilityLabel("Add schedule")
                Button(action: remove) { Image(systemName: "minus") }
                    .disabled(selection == nil)
                    .help("Remove schedule").accessibilityLabel("Remove schedule")
                Spacer()
                Button { move(-1) } label: { Image(systemName: "chevron.up") }
                    .disabled((selectedIndex ?? 0) <= 0)
                    .help("Move earlier").accessibilityLabel("Move earlier")
                Button { move(1) } label: { Image(systemName: "chevron.down") }
                    .disabled((selectedIndex ?? drafts.count) >= drafts.count - 1)
                    .help("Move later").accessibilityLabel("Move later")
            }.controlSize(.small)
        }
        .frame(width: 156)
    }

    var body: some View {
        let encoded = ScheduleDraft.encode(drafts)
        VStack(alignment: .leading, spacing: 14) {
            Text("Bandwidth schedules").font(.headline)
            Text("Rules use local time. The first match replaces the global speed limits and percentage.")
                .foregroundStyle(.secondary)
            if unreadable {
                Text("The saved schedule could not be read. Cancel to leave it untouched, or reset the draft.")
                Button("Reset Draft") { unreadable = false }
            } else {
                HStack(spacing: 16) {
                    sidebar
                    if let index = selectedIndex {
                        // Field editors may commit a final keystroke during
                        // removal or reordering. Resolve by ID at commit time.
                        let row = drafts[index]
                        ScheduleFields(rule: Binding(
                            get: { drafts.first { $0.id == row.id } ?? row },
                            set: { update in
                                if let i = drafts.firstIndex(where: { $0.id == row.id }) {
                                    drafts[i] = update
                                }
                            }
                        )).id(row.id)
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "calendar.badge.clock")
                                .font(.title2).foregroundStyle(.secondary)
                            Text(drafts.isEmpty ? "No scheduled limits" : "Choose a schedule")
                            Button("Add Schedule", action: add)
                                .disabled(drafts.count >= ScheduleDraft.maxRules)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(height: 282)
            }
            Divider()
            HStack {
                if let invalid = drafts.firstIndex(where: { $0.issue != nil }) {
                    Button("Check rule \(invalid + 1)") { selection = drafts[invalid].id }
                        .buttonStyle(.link)
                } else if encoded == nil {
                    Text("Reduce the number or size of rules.").foregroundStyle(.red)
                } else {
                    Text("Save in Settings to apply changes.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Done") {
                    guard let text = encoded else { return }
                    store.state.scheduleRules = text
                    store.state.settingsError = ""
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(unreadable || encoded == nil)
            }
        }
        .padding(20)
        .frame(width: 556, alignment: .leading)
    }
}

private struct ScheduleFields: View {
    @Binding var rule: ScheduleDraft

    private func clock(_ title: String, _ minutes: Binding<Int>) -> some View {
        DatePicker(title, selection: Binding(
            get: { ScheduleDraft.clock(minutes.wrappedValue) },
            set: { minutes.wrappedValue = ScheduleDraft.minutes($0) }
        ), displayedComponents: .hourAndMinute)
        .environment(\.timeZone, .gmt)
    }

    private var days: some View {
        HStack(spacing: 4) {
            let names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
            ForEach(names.indices, id: \.self) { index in
                Toggle(names[index], isOn: Binding(
                    get: { rule.usesDay(index) },
                    set: { rule.setDay(index, on: $0) }
                )).toggleStyle(.button)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Rule name", text: $rule.name)
            days
            HStack {
                clock("Start", $rule.start)
                Spacer()
                clock("End", $rule.end)
            }
            Text(rule.timing).foregroundStyle(.secondary)
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Download (KiB/s)")
                    TextField("Download", text: $rule.download)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Upload (KiB/s)")
                    TextField("Upload", text: $rule.upload)
                }
            }
            Text("Use 0 for unlimited speed.").foregroundStyle(.secondary)
            if let issue = rule.issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
