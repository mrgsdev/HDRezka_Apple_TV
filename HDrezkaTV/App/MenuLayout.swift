import Observation
import SwiftUI

/// The side menu's sections, but for Settings: it stays last, so the menu can always be put back.
enum MenuSection: Hashable, Identifiable {
    case home, search, roulette
    case catalog(CatalogSection)
    case collections, bookmarks, stats

    /// Every section in the order the app ships with.
    static let defaultOrder: [MenuSection] =
        [.home, .search, .roulette] + CatalogSection.allCases.map { .catalog($0) } + [.collections, .bookmarks, .stats]

    /// How the section is saved in the defaults: stable across versions.
    var id: String {
        switch self {
        case .home: "home"
        case .search: "search"
        case .roulette: "roulette"
        case let .catalog(section): "catalog.\(section.rawValue)"
        case .collections: "collections"
        case .bookmarks: "bookmarks"
        case .stats: "stats"
        }
    }

    init?(id: String) {
        guard let section = Self.defaultOrder.first(where: { $0.id == id }) else { return nil }
        self = section
    }

    var title: String {
        switch self {
        case .home: String(localized: "Главная")
        case .search: String(localized: "Поиск")
        case .roulette: String(localized: "Что посмотреть?")
        case let .catalog(section): section.title
        case .collections: String(localized: "Подборки")
        case .bookmarks: String(localized: "Закладки")
        case .stats: String(localized: "Итоги")
        }
    }

    var systemImage: String {
        switch self {
        case .home: "house"
        case .search: "magnifyingglass"
        case .roulette: "dice"
        case let .catalog(section): section.systemImage
        case .collections: "square.stack"
        case .bookmarks: "bookmark"
        case .stats: "chart.bar.fill"
        }
    }
}

/// The order of the side menu's sections and which of them are hidden, as the viewer arranged them.
@MainActor
@Observable
final class MenuLayout {
    static let shared = MenuLayout()

    /// Every section, hidden ones included.
    private(set) var order: [MenuSection]
    private(set) var hidden: Set<MenuSection>

    private static let orderKey = "menuOrder"
    private static let hiddenKey = "menuHidden"

    private init() {
        var order: [MenuSection] = []
        for section in (UserDefaults.standard.stringArray(forKey: Self.orderKey) ?? []).compactMap(MenuSection.init(id:))
        where !order.contains(section) {
            order.append(section)
        }
        // A section from a newer version goes to the end.
        order += MenuSection.defaultOrder.filter { !order.contains($0) }
        self.order = order
        let hidden = Set((UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? []).compactMap(MenuSection.init(id:)))
        self.hidden = order.allSatisfy(hidden.contains) ? [] : hidden
    }

    /// What the menu shows, top to bottom.
    var visible: [MenuSection] { order.filter { !hidden.contains($0) } }

    /// Where REZKA opens: Home wherever it stands, or the first section when it is hidden.
    var launchSection: MenuSection {
        hidden.contains(.home) ? visible.first ?? .home : .home
    }

    var isCustomized: Bool { !hidden.isEmpty || order != MenuSection.defaultOrder }

    /// The last section showing stays.
    func canHide(_ section: MenuSection) -> Bool {
        visible != [section]
    }

    func setHidden(_ section: MenuSection, _ isHidden: Bool) {
        if isHidden {
            guard canHide(section) else { return }
            hidden.insert(section)
        } else {
            hidden.remove(section)
        }
        save()
    }

    /// Puts the section where `other` is; the ones between them move by one.
    func move(_ section: MenuSection, to other: MenuSection) {
        guard section != other, let from = order.firstIndex(of: section), let to = order.firstIndex(of: other) else { return }
        order.remove(at: from)
        order.insert(section, at: to)
        save()
    }

    func reset() {
        order = MenuSection.defaultOrder
        hidden = []
        UserDefaults.standard.removeObject(forKey: Self.orderKey)
        UserDefaults.standard.removeObject(forKey: Self.hiddenKey)
    }

    private func save() {
        UserDefaults.standard.set(order.map(\.id), forKey: Self.orderKey)
        UserDefaults.standard.set(hidden.map(\.id).sorted(), forKey: Self.hiddenKey)
    }
}
