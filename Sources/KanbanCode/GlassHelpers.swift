import SwiftUI

extension View {
    /// Liquid glass on macOS 26, a translucent material before it.
    @ViewBuilder
    func glass(in shape: some Shape) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.regularMaterial, in: shape)
        }
    }

    /// Apply liquid glass effect to a column.
    func glassColumn() -> some View {
        self.glass(in: RoundedRectangle(cornerRadius: 12))
    }

    /// Apply liquid glass effect to a search/modal overlay.
    func glassOverlay() -> some View {
        self.glass(in: RoundedRectangle(cornerRadius: 16))
    }
}
