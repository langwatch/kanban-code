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

    /// The card detail beside the board. Before macOS 26 an `.inspector` in a
    /// split view's detail column crashes at launch ("Cannot register more than
    /// one NSTrackingSeparatorToolbarItem"), so a plain split stands in.
    @ViewBuilder
    func detailInspector(isPresented: Binding<Bool>, @ViewBuilder content: () -> some View) -> some View {
        if #available(macOS 26.0, *) {
            self.inspector(isPresented: isPresented) {
                content().inspectorColumnWidth(min: 600, ideal: 800, max: 1000)
            }
        } else {
            HSplitView {
                self.frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity)
                if isPresented.wrappedValue {
                    content().frame(minWidth: 600, idealWidth: 800, maxWidth: 1000, maxHeight: .infinity)
                }
            }
        }
    }
}
