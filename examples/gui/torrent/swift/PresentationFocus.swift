import SwiftUI

/// Start a newly presented surface without selecting an arbitrary action.
/// AppKit otherwise picks the first enabled control, which can even change
/// as the first snapshot arrives. Keep the starting point in the SwiftUI
/// focus order so Tab enters this presentation instead of the window behind it.
private struct PresentationFocus: ViewModifier {
    @FocusState private var atStart: Bool
    @SwiftUI.State private var available: Bool

    init(enabled: Bool) {
        // Decide only on presentation. Changing an editor's contents
        // must never re-arm initial focus or rebuild the editor.
        _available = SwiftUI.State(initialValue: enabled)
    }

    func body(content: Content) -> some View {
        content
            .background(alignment: .topLeading) {
                Color.clear
                    .frame(width: 1, height: 1)
                    .focusable(available)
                    .focusEffectDisabled()
                    .focused($atStart)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                    .onChange(of: atStart) { wasAtStart, isAtStart in
                        // Never add a blank stop to subsequent Tab cycles.
                        if wasAtStart && !isAtStart { available = false }
                    }
            }
            .defaultFocus($atStart, available)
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
