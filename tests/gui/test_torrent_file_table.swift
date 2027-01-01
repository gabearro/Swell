import AppKit
import SwiftUI

extension TorrentLibraryTests {
    @MainActor static func testFileTable() {
        var torrent = Torrent(id: 5, name: "Library", state: "downloading", totalSize: 1_048_576, pieceCount: 64)
        var files = [
            TorrentFile(index: 0, path: "Clips/Opening.mp4", size: 8192, progress: 0.25, priority: "normal"),
            TorrentFile(index: 1, path: "Clips/End.mp4", size: 4096, progress: 1, priority: "stream"),
            TorrentFile(index: 2, path: "Cover.jpg", size: 2048, progress: -1, priority: "skip")
        ]
        for index in 3..<240 {
            files.append(TorrentFile(index: index, path: "Text/\(index).txt", size: 128,
                                     progress: 0.125, priority: "normal"))
        }
        precondition(FilePrioritySummary(files).selectedCount == files.count - 1)
        precondition(FilePrioritySummary(files).commonPriority == nil)
        if #available(macOS 14.4, *) {
            let commands = [("normal", "Set All to Normal"), ("high", "Set All to High"),
                            ("sequential", "Download All Sequentially"), ("stream", "Stream in File Order"),
                            ("skip", "Skip All Files")]
            var batch = Array(files.prefix(3))
            var changes: [String] = []
            func menu() -> NSMenu {
                let summary = FilePrioritySummary(batch)
                let picker = FilePriorityPicker(priority: summary.commonPriority) { value in
                    changes.append(value)
                    for index in batch.indices { batch[index].priority = value }
                }
                let menu = NSHostingMenu(rootView: picker)
                menu.update()
                menu.delegate?.menuNeedsUpdate?(menu)
                return menu
            }
            let mixed = menu()
            precondition(mixed.items.allSatisfy { $0.state != .on })
            precondition(mixed.item(withTitle: "Mixed Priorities")?.isSectionHeader == true)
            for (value, title) in commands {
                let current = menu()
                let index = current.indexOfItem(withTitle: title)
                precondition(index >= 0 && current.items[index].isEnabled)
                current.performActionForItem(at: index)
                precondition(changes.last == value)
                precondition(menu().items.filter { $0.state == .on }.map(\.title) == [title])
                precondition(FilePrioritySummary(batch).selectedCount == (value == "skip" ? 0 : batch.count))
            }
            precondition(changes == commands.map(\.0))
        }
        let search = FileSearchIndex()
        var played: [Int] = [], edits: [String] = []
        func snapshot() -> TorrentFileTable {
            TorrentFileTable(transferID: torrent.id, torrent: torrent, files: search.rows(files),
                             multiple: files.count > 1, search: search,
                             play: { played.append($0.index) },
                             change: { edits.append("\($0.index) \($1)") })
        }
        let coordinator = snapshot().makeCoordinator()
        let scroll = coordinator.make()
        let table = scroll.documentView as! TorrentFileTable.Table
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 824, height: 300),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.close() }

        func update(width: CGFloat = 824) {
            coordinator.update(snapshot(), table: table)
            window.setContentSize(NSSize(width: width, height: 300))
            scroll.layoutSubtreeIfNeeded()
            table.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func cell(_ field: TorrentFileTable.Column, _ row: Int = 0) -> NSTableCellView {
            let column = table.column(withIdentifier: field.identifier)
            return table.view(atColumn: column, row: row, makeIfNecessary: true) as! NSTableCellView
        }
        func button(_ field: TorrentFileTable.Column, _ row: Int = 0) -> TorrentFileTable.Action {
            cell(field, row).subviews.compactMap { $0 as? TorrentFileTable.Action }.first!
        }

        update()
        var mounted = 0
        table.enumerateAvailableRowViews { _, _ in mounted += 1 }
        precondition(table.numberOfRows == 240 && mounted > 0 && mounted < 32)
        precondition(search.focusFirst() && table.selectedRow == 0 && window.firstResponder === table)
        precondition(cell(.size).accessibilityLabel() == formatBytes(files[0].size))
        precondition(cell(.progress, 2).accessibilityLabel() == "Skipped")
        precondition(button(.file).accessibilityLabel() == "Stream Clips/Opening.mp4")
        precondition(button(.file, 1).accessibilityLabel() == "Play Clips/End.mp4")
        precondition(button(.file).accessibilityPerformPress() && played == [0])
        precondition(button(.priority).accessibilityRole() == .popUpButton)
        let menu = coordinator.menu(row: 0)!
        precondition(menu.item(withTitle: "Normal")?.state == .on)
        precondition(menu.item(withTitle: "Stream")?.state == .off)
        let progress = cell(.progress)
        files[0].progress = 0.5
        update()
        precondition(progress === cell(.progress) && progress.accessibilityLabel() == "50.0% complete")

        // The menu keeps the metainfo index it was opened on across a live sort.
        table.sortDescriptors = [NSSortDescriptor(key: "Progress", ascending: false)]
        precondition(table.selectedRow == 1 && cell(.file).accessibilityLabel() == files[1].path)
        for command in ["Stream", "Sequential", "High", "Normal", "Skip", "Download Only This File"] {
            menu.performActionForItem(at: menu.indexOfItem(withTitle: command))
        }
        precondition(edits == ["0 stream", "0 sequential", "0 high", "0 normal", "0 skip", "0 only"])
        files[1].progress = 0.1
        update()
        precondition(table.selectedRow == 0 && cell(.file).accessibilityLabel() == files[0].path)
        search.query = "End"
        update(width: 460)
        precondition(FilePrioritySummary(search.rows(files)).commonPriority == "stream")
        precondition(FilePrioritySummary(files).commonPriority == nil)
        precondition(table.compact && table.numberOfRows == 1 && table.selectedRow == -1)
        precondition(table.tableColumn(withIdentifier: TorrentFileTable.Column.size.identifier)?.isHidden == true)
        precondition(cell(.file).accessibilityLabel()?.contains(formatBytes(files[1].size)) == true)
        let last = table.column(withIdentifier: TorrentFileTable.Column.priority.identifier)
        precondition(table.rect(ofColumn: last).maxX <= scroll.contentSize.width + 2)
        precondition(search.focusFirst() && button(.file).accessibilityPerformPress() && played == [0, 1])
        precondition(coordinator.menu(row: 0)?.item(withTitle: "Download Only This File") != nil)

        files[1].priority = "skip"
        update()
        precondition(coordinator.menu(row: 0)?.item(withTitle: "Skip")?.state == .on)
        precondition(coordinator.menu(row: 0)?.item(withTitle: "Stream")?.state == .off)
        precondition(!table.compact && !button(.file).accessibilityPerformPress())
        files[1].priority = "normal"
        files[1].progress = -1
        update()
        precondition(cell(.progress).accessibilityLabel() == "Updating…")
        torrent.state = "paused"
        update()
        precondition(cell(.progress).accessibilityLabel() == "Unverified" && !button(.file).isEnabled)
        files[1].progress = 1
        update()
        precondition(button(.file).isEnabled && button(.file).accessibilityPerformPress() && played == [0, 1, 1])
        files[1].progress = 0.99
        update()
        precondition(!button(.file).isEnabled)
        torrent.state = "moving"
        update()
        precondition(!button(.priority).isEnabled && coordinator.menu(row: 0) == nil)
        menu.performActionForItem(at: 0)
        precondition(edits.count == 6)
        torrent.state = "seeding"
        torrent.seedSource = "folder"
        update()
        precondition(table.tableColumn(withIdentifier: TorrentFileTable.Column.priority.identifier)?.isHidden == true)
        precondition(button(.file).isEnabled && coordinator.menu(row: 0) == nil)
        print("PASS: file virtualization, playback, priority targets, live sorting, search and read-only files")
    }
}
