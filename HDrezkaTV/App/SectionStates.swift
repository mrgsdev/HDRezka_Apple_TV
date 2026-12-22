import SwiftUI

/// What the sections of the menu have loaded and chosen. tvOS builds a section anew every time the menu
/// opens it, so all that a section should come back with is kept here, above the menu.
@MainActor
final class SectionStates {
    let home = HomeModel()
    let search = SearchModel()
    let roulette = RouletteModel()
    let collections = PagedLoader<MediaCollection>()
    let bookmarks = BookmarksModel()
    let stats = StatsPeriod()

    private var catalogs: [CatalogSection: CatalogModel] = [:]

    func catalog(_ section: CatalogSection) -> CatalogModel {
        if let model = catalogs[section] { return model }
        let model = CatalogModel(section: section)
        catalogs[section] = model
        return model
    }

    /// Whether something loaded then has had time to change on the site.
    nonisolated static func isOld(_ date: Date?) -> Bool {
        date.map { Date().timeIntervalSince($0) > 30 * 60 } ?? false
    }
}

/// The page of a section, opened at the card that had the focus when the section was left, with the focus
/// on it again.
struct SectionScrollView<Content: View>: View {
    /// The card's id, kept with the section.
    @Binding var place: String?
    /// For a list that can lose cards while a page is open over it; see `refocuses`.
    var update: @MainActor () async -> Void = {}
    var next: @MainActor (String) -> String? = { _ in nil }
    /// Takes the focus of the cards, for each to say which one it is.
    @ViewBuilder let content: (FocusState<String?>.Binding) -> Content

    @State private var isPlaced = false
    @FocusState private var focused: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView { content($focused) }
                .task {
                    guard !isPlaced else { return }
                    isPlaced = true
                    guard let place else { return }
                    proxy.scrollTo(place, anchor: .center)
                    // The card is there to take the focus only once the list has been laid out around it.
                    try? await Task.sleep(for: .milliseconds(50))
                    focused = place
                }
        }
        .onChange(of: focused) { if let focused { place = focused } }
        .refocuses($focused, from: place, after: update, to: next)
    }
}

extension View {
    /// When a page over the section closes. The section itself is never told: it stays in place under the
    /// page, so neither `onAppear` nor `task` runs again.
    func onPageClosed(perform action: @escaping @MainActor () async -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: .pageClosed)) { _ in
            Task { await action() }
        }
    }

    /// Brings a section up to date when a page over it closes, and moves the focus on if the card the page
    /// was opened from is gone: tvOS would leave it on the missing card, with nothing lit.
    /// - Parameter next: The card to go to in place of this one; nil while it is still there.
    func refocuses(
        _ focused: FocusState<String?>.Binding, from place: String?,
        after update: @escaping @MainActor () async -> Void = {}, to next: @escaping @MainActor (String) -> String?
    ) -> some View {
        onPageClosed {
            async let updated: Void = update()
            // Long enough for the page to slide away.
            try? await Task.sleep(for: .milliseconds(500))
            await updated
            if let place, let card = next(place) { focused.wrappedValue = card }
        }
    }

    /// Names a card for the page it is on; a page that keeps no place passes nil.
    @ViewBuilder
    func place(_ id: String, in focus: FocusState<String?>.Binding?) -> some View {
        if let focus { focused(focus, equals: id) } else { self }
    }
}
