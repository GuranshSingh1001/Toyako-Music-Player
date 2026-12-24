import SwiftUI

/// Applies Liquid Glass on iPadOS 26+ and an opaque fallback on older OS versions.
///
/// The availability check is evaluated at runtime, so the same app build can run on
/// iPadOS 18 through newer releases without requiring Liquid Glass APIs on older systems.
struct ToyakoAdaptiveGlass<S: Shape>: ViewModifier {
    let shape: S
    @AppStorage(ToyakoPreferences.liquidGlassKey) private var liquidGlassEnabled = true

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), liquidGlassEnabled {
            content.glassEffect(.regular.interactive(), in: shape)
        } else {
            // The shadow belongs to a static background shape. A shadow on the
            // content itself is recomputed on every frame of its animations.
            content.background {
                shape
                    .fill(Color(uiColor: .systemBackground))
                    .shadow(color: .black.opacity(0.10), radius: 15, y: 8)
            }
        }
    }
}

extension View {
    func toyakoAdaptiveGlass<S: Shape>(in shape: S) -> some View {
        modifier(ToyakoAdaptiveGlass(shape: shape))
    }
}
