// What the launcher's SwiftUI screens do differently on an Apple TV, in one place, so the screens themselves
// stay one copy. tvOS leaves out some of SwiftUI (inset-grouped lists, inline titles, keyboard shortcuts, swipe
// actions), is read from a sofa (`tvScale`), and is driven by focus and the remote's Back button.
import SwiftUI
import UIKit

// Points here for a point on the other platforms: an Apple TV's 1920x1080 points fill a screen across the room,
// and tvOS's own text is that much larger (its body is 29, iOS's 17).
#if os(tvOS)
let tvScale: CGFloat = 1.7
#else
let tvScale: CGFloat = 1
#endif

extension View {
    // Settings' lists: stock inset-grouped, or tvOS's grouped.
    @ViewBuilder func settingsList() -> some View {
        #if os(tvOS)
        listStyle(.grouped)
        #else
        listStyle(.insetGrouped)
        #endif
    }

    @ViewBuilder func inlineTitle() -> some View {
        #if os(tvOS)
        self
        #else
        navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // An alert's default (Return, and drawn as the preferred action). tvOS focuses the cancel button itself.
    @ViewBuilder func alertDefault() -> some View {
        #if os(tvOS)
        self
        #else
        keyboardShortcut(.defaultAction)
        #endif
    }

    // Back on a screen that isn't a step into anything: tvOS would dismiss it, which leaves the launcher waiting
    // behind a black scene. `leave` (a Cancel) when the screen has one; else Back leaves the app, as it does from
    // any app's first screen.
    @ViewBuilder func backLeaves(_ leave: (() -> Void)? = nil) -> some View {
        #if os(tvOS)
        onExitCommand {
            if let leave { leave() }
            else { UIApplication.shared.perform(NSSelectorFromString("suspend")) }
        }
        #else
        self
        #endif
    }

    // A drawn button's focus: tvOS draws none on a custom style.
    @ViewBuilder func tvFocus() -> some View {
        #if os(tvOS)
        modifier(TVFocus())
        #else
        self
        #endif
    }
}

#if os(tvOS)
private struct TVFocus: ViewModifier {
    @Environment(\.isFocused) private var focused
    func body(content: Content) -> some View {
        content
            // One layer first, or the shadow is drawn for the label too, a smudge on the plate behind it.
            .compositingGroup()
            .brightness(focused ? 0.12 : -0.18)
            .scaleEffect(focused ? 1.05 : 1)
            .shadow(color: .black.opacity(focused ? 0.6 : 0), radius: 18, y: 10)
            .animation(.easeOut(duration: 0.15), value: focused)
    }
}
#endif
