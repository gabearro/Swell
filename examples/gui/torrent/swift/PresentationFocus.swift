import AppKit
import SwiftUI

/// A split view and its toolbar can select a key view independently of
/// SwiftUI's defaultFocus. Give AppKit a stable, non-actionable responder
/// before it orders the window, including while the library is still empty.
private struct PresentationStart: NSViewRepresentable {
    final class Target: NSView {
        private weak var preparedWindow: NSWindow?

        override var acceptsFirstResponder: Bool { true }
        // Once the user navigates, Tab must never visit an invisible stop.
        override var canBecomeKeyView: Bool { false }

        override func keyDown(with event: NSEvent) {
            // A plain NSView doesn't interpret Tab like a control. Enter
            // this window's key loop, leaving shortcuts and Escape to AppKit.
            guard let window, event.specialKey == .tab || event.specialKey == .backTab,
                  event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else {
                super.keyDown(with: event)
                return
            }
            // SwiftUI can install its controls after AppKit has built the
            // loop. Refresh it only when leaving the starting position.
            window.recalculateKeyViewLoop()
            let backwards = event.specialKey == .backTab || event.modifierFlags.contains(.shift)
            let destination = backwards ? previousValidKeyView : nextValidKeyView
            guard destination?.window === window else { return }
            if backwards {
                window.selectPreviousKeyView(self)
            } else {
                window.selectNextKeyView(self)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window !== preparedWindow else { return }
            preparedWindow = window
            window.initialFirstResponder = self
            // A SwiftUI window may already have run initial selection by
            // the time its content attaches. Don't defer into a user event.
            window.makeFirstResponder(self)
        }
    }

    func makeNSView(context: Context) -> Target {
        let target = Target()
        target.focusRingType = .none
        return target
    }

    func updateNSView(_ target: Target, context: Context) {}
}

private struct PresentationFocus: ViewModifier {
    @SwiftUI.State private var enabled: Bool

    init(enabled: Bool) {
        // Decide only on presentation. Changing an editor's contents
        // must never re-arm initial focus or rebuild the editor.
        _enabled = SwiftUI.State(initialValue: enabled)
    }

    func body(content: Content) -> some View {
        content.background(alignment: .topLeading) {
            if enabled {
                PresentationStart()
                    .frame(width: 1, height: 1)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    /// Apply once at a presentation boundary, including read-only popovers.
    /// Without a local target, AppKit can route Tab and Escape to the window
    /// behind them. Editors which start in a specific field can opt out.
    func neutralInitialFocus(_ enabled: Bool = true) -> some View {
        modifier(PresentationFocus(enabled: enabled))
    }
}
