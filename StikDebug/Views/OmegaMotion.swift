import SwiftUI

/// Shared presentation timing. Keep these animations attached to discrete UI
/// changes, never to the location session or the complete map view's updates.
enum OmegaMotion {
    static func content(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.975, anchor: .top)).combined(with: .offset(y: 12)),
            removal: .opacity.combined(with: .scale(scale: 0.985, anchor: .top)).combined(with: .offset(y: -6))
        )
    }

    static func panel(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.14) : .smooth(duration: 0.38, extraBounce: 0.025)
    }

    static func detail(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .snappy(duration: 0.28, extraBounce: 0.01)
    }

    static func fade(reduceMotion: Bool) -> Animation {
        .easeOut(duration: reduceMotion ? 0.12 : 0.18)
    }

    static func scroll(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: 0.26)
    }

    static func camera(duration: TimeInterval, following: Bool, reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return following ? .linear(duration: duration) : .smooth(duration: duration)
    }

    static func symbol(reduceMotion: Bool) -> ContentTransition {
        reduceMotion ? .opacity : .symbolEffect(.replace)
    }
}

/// A symbol change crossfades/replaces in its existing frame, without replaying
/// every time the surrounding view receives a playback update.
struct OmegaStatusSymbol: View {
    let name: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: name)
            .contentTransition(OmegaMotion.symbol(reduceMotion: reduceMotion))
            .animation(OmegaMotion.fade(reduceMotion: reduceMotion), value: name)
    }
}

struct OmegaQuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.975 : 1)
            .opacity(isEnabled ? (configuration.isPressed ? 0.68 : 1) : 0.4)
            .animation(configuration.isPressed ? .easeOut(duration: 0.09) : OmegaMotion.detail(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

/// A queued programmatic scroll must give way as soon as a person starts
/// scrolling. Older OS releases retain the existing native scroll behavior.
struct OmegaScrollInteraction: ViewModifier {
    let onBegin: () -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting { onBegin() }
            }
        } else {
            content
        }
    }
}
