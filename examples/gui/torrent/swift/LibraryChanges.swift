import SwiftUI
import Combine

/// The bridge owns a bounded stack of reversible operations. The window
/// registers only the current head so AppKit's responder chain continues to
/// handle text editing, and a delayed action can't undo a different change.
@MainActor final class TransferUndoBinding: ObservableObject {
    private weak var manager: UndoManager?
    private weak var store: GUIStore?
    private var revision = 0
    private weak var nextManager: UndoManager?
    private weak var nextStore: GUIStore?
    private var nextRevision = 0
    private var nextTitle = ""
    private var groupClosed: AnyCancellable?

    func disconnect() {
        nextStore = nil
        nextManager = nil
        nextRevision = 0
        nextTitle = ""
        reconcile()
    }

    func refresh(manager: UndoManager?, store: GUIStore, revision: Int, title: String) {
        guard let manager, revision > 0, !title.isEmpty, SwellStoreLifetime.active(store) else {
            disconnect()
            return
        }
        nextManager = manager
        nextStore = store
        nextRevision = revision
        nextTitle = title
        reconcile()
    }

    private func waitForGroup(in manager: UndoManager) -> Bool {
        guard manager.groupingLevel > 0 || manager.isUndoing || manager.isRedoing else { return false }
        // Removing a target inside another open group can leave an empty
        // undo command behind. AppKit posts just before closing the group.
        let center = NotificationCenter.default
        groupClosed = Publishers.Merge3(
            center.publisher(for: .NSUndoManagerDidCloseUndoGroup, object: manager),
            center.publisher(for: .NSUndoManagerDidUndoChange, object: manager),
            center.publisher(for: .NSUndoManagerDidRedoChange, object: manager)
        )
        .first()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.reconcile() }
        return true
    }

    private func reconcile() {
        groupClosed = nil
        if manager === nextManager && store === nextStore && revision == nextRevision { return }
        if let manager {
            if waitForGroup(in: manager) { return }
            manager.removeAllActions(withTarget: self)
        }
        manager = nil
        store = nil
        revision = 0
        guard let manager = nextManager, let store = nextStore, nextRevision > 0,
              SwellStoreLifetime.active(store), !waitForGroup(in: manager) else { return }
        let revision = nextRevision
        self.manager = manager
        self.store = store
        self.revision = revision
        let explicitGroup = !manager.groupsByEvent
        if explicitGroup { manager.beginUndoGrouping() }
        manager.registerUndo(withTarget: self) { binding in
            MainActor.assumeIsolated {
                guard binding.revision == revision, let store = binding.store, SwellStoreLifetime.active(store),
                      binding.nextRevision == revision, binding.nextStore === store,
                      binding.nextManager === binding.manager,
                      store.state.undoRevision == revision else { return }
                store.send(.library([], "undo", String(revision)))
            }
        }
        manager.setActionName(nextTitle)
        if explicitGroup { manager.endUndoGrouping() }
    }
}

struct TransferUndoHosting: ViewModifier {
    @Environment(\.undoManager) private var manager
    @StateObject private var binding = TransferUndoBinding()
    let store: GUIStore
    let revision: Int
    let title: String

    private func refresh() {
        binding.refresh(manager: manager, store: store, revision: revision, title: title)
    }

    func body(content: Content) -> some View {
        content
            .onAppear { refresh() }
            .onChange(of: revision) { _, _ in refresh() }
            .onChange(of: ObjectIdentifier(store)) { _, _ in refresh() }
            .onChange(of: manager) { _, _ in refresh() }
            .onReceive(NotificationCenter.default.publisher(for: .swellStoreClosing, object: store)) { _ in
                binding.disconnect()
                LibraryRowTransition.clear()
            }
            .onDisappear { binding.disconnect() }
    }
}
