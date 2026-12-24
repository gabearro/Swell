import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Present file panels from the Add sheet's own window. The library may be
/// receiving progress updates while the user is in an open or save panel.
@MainActor
final class TorrentPanels: ObservableObject {
    weak var anchor: NSView?

    func present(_ panel: NSSavePanel, completion: @escaping @MainActor (URL) -> Void) {
        guard let window = anchor?.window, window.attachedSheet == nil else { return }
        panel.beginSheetModal(for: window) { [weak panel] response in
            let url = panel?.url
            panel?.orderOut(nil)
            guard response == .OK, let url else { return }
            DispatchQueue.main.async { completion(url) }
        }
    }

    static var torrentType: UTType { UTType(filenameExtension: "torrent") ?? .data }
}

struct TorrentPanelAnchor: NSViewRepresentable {
    let panels: TorrentPanels

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        panels.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { panels.anchor = view }
}

struct TorrentFilePickerButton: View {
    @ObservedObject var store: GUIStore
    let selectedPath: String
    let didChoose: (String) -> Void
    @EnvironmentObject private var panels: TorrentPanels

    var body: some View {
        Button(selectedPath.isEmpty ? "Choose File…" : "Change File…", action: choose)
            .fixedSize()
            .keyboardShortcut("o", modifiers: .command)
            .accessibilityLabel(selectedPath.isEmpty ? "Choose a torrent file" : "Change torrent file")
            .help("Choose a .torrent file and preview its contents")
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "Select Torrent File"
        panel.allowedContentTypes = [TorrentPanels.torrentType]
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panels.present(panel) { url in
            store.send(.torrentFileSelected(path: url.path))
            didChoose(url.path)
        }
    }
}

func lastPathComponent(_ path: String) -> String {
    (path as NSString).lastPathComponent
}
