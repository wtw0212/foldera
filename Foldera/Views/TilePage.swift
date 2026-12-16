import SwiftUI

/// This Mac or Network: sections of tiles that take the keyboard together. A click beside the tiles deselects.
struct TilePage<Content: View>: View {
    let tab: BrowserTab
    let onFocus: () -> Void
    @Binding var selected: String?
    @FocusState.Binding var isFocused: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18, content: content)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.content.swiftUI)
        .contentShape(Rectangle())
        .onTapGesture { selected = nil; isFocused = true }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onChange(of: isFocused) { _, focused in if focused { onFocus() } }
        .onChange(of: tab.focusListToken) { isFocused = true }
    }
}

/// "Title (count)" above a grid of tiles, or above `placeholder` when there are none.
struct TileSection<Item: Identifiable, TileView: View>: View {
    let title: String
    let items: [Item]
    var placeholder = ""
    @ViewBuilder let tile: (Item) -> TileView

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(title) (\(items.count))")
                .font(Theme.font.weight(.semibold))
                .foregroundStyle(Theme.text.swiftUI)
            if items.isEmpty {
                Text(placeholder)
                    .font(Theme.font)
                    .foregroundStyle(Theme.secondaryText.swiftUI)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250, maximum: 320), spacing: 8, alignment: .leading)],
                          alignment: .leading, spacing: 8) {
                    ForEach(items, content: tile)
                }
            }
        }
    }
}

/// An icon beside a title and its details, highlighted under the pointer and while selected.
struct Tile<Details: View>: View {
    let icon: NSImage
    let iconSize: CGFloat
    let title: String
    let isSelected: Bool
    let spacing: CGFloat
    @ViewBuilder let details: () -> Details
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: iconSize, height: iconSize)
            VStack(alignment: .leading, spacing: spacing) {
                Text(title)
                    .font(Theme.font)
                    .foregroundStyle(Theme.text.swiftUI)
                    .lineLimit(1)
                details()
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isSelected ? Theme.selection.swiftUI : isHovered ? Theme.subtleHover.swiftUI : .clear)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// A click selects the tile and moves the keyboard to its page; a double-click opens it.
    func tileClicks(_ id: String, selected: Binding<String?>, isFocused: FocusState<Bool>.Binding, open: @escaping () -> Void) -> some View {
        onTapGesture(count: 2, perform: open)
            .simultaneousGesture(TapGesture().onEnded {
                selected.wrappedValue = id
                isFocused.wrappedValue = true
            })
    }
}
