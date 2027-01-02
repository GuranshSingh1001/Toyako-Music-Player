import SwiftUI

// MARK: - iOS 16+ Compatibility Helpers

extension Animation {
    static func toyakoSnappy(duration: TimeInterval) -> Animation {
        if #available(iOS 17.0, *) {
            return .snappy(duration: duration)
        }
        return .spring(response: max(0.1, duration), dampingFraction: 0.85)
    }

    static func toyakoSmooth(duration: TimeInterval) -> Animation {
        if #available(iOS 17.0, *) {
            return .smooth(duration: duration)
        }
        return .spring(response: max(0.1, duration), dampingFraction: 1.0)
    }
}

extension View {
    @ViewBuilder
    func toyakoOnChange<V: Equatable>(
        of value: V,
        initial: Bool = false,
        perform action: @escaping (V) -> Void
    ) -> some View {
        if #available(iOS 17.0, *) {
            self.onChange(of: value, initial: initial) { _, newValue in
                action(newValue)
            }
        } else if initial {
            self
                .onAppear { action(value) }
                .onChange(of: value, perform: action)
        } else {
            self.onChange(of: value, perform: action)
        }
    }

    @ViewBuilder
    func toyakoScrollBounceBasedOnSize(axes: Axis.Set = [.vertical, .horizontal]) -> some View {
        if #available(iOS 16.4, *) {
            self.scrollBounceBehavior(.basedOnSize, axes: axes)
        } else {
            self
        }
    }

    @ViewBuilder
    func toyakoScrollClipDisabled(_ disabled: Bool = true) -> some View {
        if #available(iOS 17.0, *) {
            self.scrollClipDisabled(disabled)
        } else {
            self
        }
    }

    @ViewBuilder
    func toyakoSymbolReplaceTransition() -> some View {
        if #available(iOS 17.0, *) {
            self.contentTransition(.symbolEffect(.replace))
        } else {
            self.contentTransition(.opacity)
        }
    }

    @ViewBuilder
    func toyakoUnanimatedBlur(radius: CGFloat) -> some View {
        if #available(iOS 17.0, *) {
            self.animation(nil) { $0.blur(radius: radius) }
        } else {
            self.blur(radius: radius)
        }
    }

    @ViewBuilder
    func toyakoOnUserScroll(perform action: @escaping () -> Void) -> some View {
        if #available(iOS 18.0, *) {
            self.onScrollPhaseChange { oldPhase, newPhase in
                let byHand: [ScrollPhase] = [.interacting, .decelerating]
                if byHand.contains(oldPhase) || byHand.contains(newPhase) {
                    action()
                }
            }
        } else {
            self.simultaneousGesture(
                DragGesture(minimumDistance: 10).onChanged { _ in
                    action()
                }
            )
        }
    }

    @ViewBuilder
    func toyakoCompactPopover() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationCompactAdaptation(.popover)
        } else {
            self
        }
    }
}

/// Drop-in empty state that renders `ContentUnavailableView` on iOS 17+
/// and a matching SwiftUI layout on iOS 16.
struct ToyakoEmptyStateView: View {
    let title: String
    let systemImage: String
    let description: Text?

    init(
        _ title: String,
        systemImage: String,
        description: Text? = nil
    ) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
    }

    static func search(text: String) -> ToyakoEmptyStateView {
        if text.isEmpty {
            return ToyakoEmptyStateView(
                "No Results",
                systemImage: "magnifyingglass"
            )
        }
        return ToyakoEmptyStateView(
            "No Results for \"\(text)\"",
            systemImage: "magnifyingglass",
            description: Text("Check the spelling or try a new search.")
        )
    }

    var body: some View {
        if #available(iOS 17.0, *) {
            ContentUnavailableView(
                title,
                systemImage: systemImage,
                description: description
            )
        } else {
            VStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 44, weight: .regular))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 4)

                Text(title)
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)

                if let description {
                    description
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }
}
