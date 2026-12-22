import SwiftUI

/// Settings → «Боковое меню»: a press picks a section up, up and down carry it, another press puts it
/// down. The eye beside it hides it. Every step is saved, so leaving halfway loses nothing.
struct MenuEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var layout = MenuLayout.shared
    /// The section being carried.
    @State private var lifted: MenuSection?
    @FocusState private var focus: MenuSection?

    var body: some View {
        ScrollView {
            VStack(spacing: 30) {
                VStack(spacing: 12) {
                    Text("Боковое меню")
                        .font(.title3.bold())
                    Text(lifted == nil
                        ? "Нажмите на раздел, чтобы перенести его, или на глаз, чтобы скрыть."
                        : "Вверх и вниз переносят раздел, нажатие ставит его на место.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                VStack(spacing: 4) {
                    ForEach(layout.order) { row($0) }
                }
                .padding(20)
                .background(Brand.panel, in: RoundedRectangle(cornerRadius: 30))
                .focusSection()
                HStack(spacing: 40) {
                    Button("Вернуть как было") { withAnimation { layout.reset() } }
                        .disabled(!layout.isCustomized)
                    Button("Готово") { dismiss() }
                }
                .disabled(lifted != nil)
                // The full width, so "down" from an eye finds the buttons too.
                .frame(maxWidth: .infinity)
                .focusSection()
            }
            .padding(.vertical, 24)
            .frame(width: 1000)
            .frame(maxWidth: .infinity)
        }
        .background(.regularMaterial)
        .defaultFocus($focus, layout.order.first)
        // Carrying a section, the focus goes to the row it is moved over: the section takes that row's
        // place, and the focus with it. So it works the same with presses and swipes.
        .onChange(of: focus) { _, row in
            guard let lifted, let row, row != lifted else { return }
            withAnimation(.easeOut(duration: 0.15)) { layout.move(lifted, to: row) }
            focus = lifted
        }
    }

    private func row(_ section: MenuSection) -> some View {
        let isLifted = section == lifted
        let isHidden = layout.hidden.contains(section)
        return HStack(spacing: 8) {
            Button {
                lifted = isLifted ? nil : section
            } label: {
                HStack(spacing: 20) {
                    Image(systemName: section.systemImage)
                        .frame(width: 54, height: 36)
                    Text(section.title)
                    Spacer()
                    if isLifted { Image(systemName: "arrow.up.and.down") }
                }
                .opacity(isHidden && !isLifted ? 0.35 : 1)
            }
            .focused($focus, equals: section)
            .accessibilityHint(isLifted ? "Перенести раздел" : "Взять раздел")
            Button {
                layout.setHidden(section, !isHidden)
            } label: {
                Image(systemName: isHidden ? "eye.slash" : "eye")
                    .frame(width: 54, height: 36)
                    .foregroundStyle(isHidden ? .primary : .secondary)
            }
            .disabled(lifted != nil || !layout.canHide(section))
            .accessibilityLabel(isHidden ? "Показать раздел" : "Скрыть раздел")
            .accessibilityValue(section.title)
        }
        .buttonStyle(MenuRowStyle(isLifted: isLifted))
        .zIndex(isLifted ? 1 : 0)
    }
}

/// A row of the list: a soft highlight under the focus, solid while its section is carried.
private struct MenuRowStyle: ButtonStyle {
    let isLifted: Bool

    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration, isLifted: isLifted)
    }

    private struct Row: View {
        let configuration: Configuration
        let isLifted: Bool
        @Environment(\.isFocused) private var isFocused
        @Environment(\.colorScheme) private var colorScheme

        private var isSolid: Bool { isLifted && isFocused }

        var body: some View {
            configuration.label
                .font(.callout)
                .foregroundStyle(isSolid ? (colorScheme == .dark ? Color.black : .white) : .primary)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(isSolid ? Color.primary : isFocused ? Brand.focused : .clear, in: RoundedRectangle(cornerRadius: 14))
                .scaleEffect(isSolid ? 1.03 : 1)
                .animation(.easeOut(duration: 0.15), value: isFocused)
        }
    }
}
