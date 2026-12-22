import Foundation
import Observation

/// Loads numbered pages of titles or collections and appends them, dropping duplicates.
@MainActor
@Observable
final class PagedLoader<Item: Identifiable & Sendable> where Item.ID == String {
    private(set) var items: [Item] = []
    private(set) var isLoading = false
    private(set) var error: Error?
    private(set) var hasMore = false
    /// Identifies what is loaded (filter, query, folder) so views can skip reloading on re-appear.
    private(set) var key: String?
    /// The card that had the focus last, for the list to open at when its section is opened again.
    var place: String?
    /// Whether the list has been here long enough to have changed on the site.
    var isOld: Bool { SectionStates.isOld(loadedAt) }

    private var page = 0
    private var generation = 0
    private var fetch: ((Int) async throws -> Page<Item>)?
    /// The page on its way, in a task of its own: a view cancels its tasks as it goes, and one that
    /// comes back at once would find that load still ending and start none.
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var loadedAt: Date?

    /// Whether this list still has to be loaded: another one is here, or nothing is.
    func needs(_ key: String) -> Bool {
        self.key != key || (items.isEmpty && error == nil && !isLoading)
    }

    func reset(key: String, fetch: @escaping (Int) async throws -> Page<Item>) {
        clear()
        self.key = key
        self.fetch = fetch
        hasMore = true
    }

    func clear() {
        loading?.cancel()
        loading = nil
        generation += 1
        key = nil
        fetch = nil
        items = []
        page = 0
        hasMore = false
        error = nil
        isLoading = false
        place = nil
        loadedAt = nil
    }

    /// Drops an item removed on the site without reloading, so focus stays where it was.
    func remove(id: String) {
        items.removeAll { $0.id == id }
    }

    /// Loads the next page, or waits for the one already on its way.
    func loadMore() async {
        if loading == nil, let fetch, hasMore {
            isLoading = true
            error = nil
            loading = Task { [generation] in await load(fetch, generation: generation) }
        }
        await loading?.value
    }

    /// Loads the pages here so far anew and puts them in place of the old at once, so that the list keeps
    /// its place and does not blink.
    func reload() async {
        await loading?.value
        guard loading == nil, let fetch, page > 0 else { return await loadMore() }
        loading = Task { [generation] in await reload(fetch, generation: generation) }
        await loading?.value
    }

    private func reload(_ fetch: (Int) async throws -> Page<Item>, generation current: Int) async {
        guard current == generation else { return }
        var fresh: [Item] = []
        var known: Set<String> = []
        var count = 0
        var more = true
        do {
            while more, count < page {
                let result = try await fetch(count + 1)
                guard current == generation else { return }
                count += 1
                fresh += result.items.filter { known.insert($0.id).inserted }
                more = result.hasMore
            }
            items = fresh
            page = count
            hasMore = more
            error = nil
            loadedAt = Date()
        } catch {
            guard current == generation else { return }
            // The old list stays.
            AuthSession.shared.handle(error)
        }
        loading = nil
    }

    private func load(_ fetch: (Int) async throws -> Page<Item>, generation current: Int) async {
        guard current == generation else { return }
        if loadedAt == nil { loadedAt = Date() }
        do {
            // The next page is asked for when the last card shows up, so one of repeats alone (the list
            // moved on the site meanwhile) would end the list here: it is passed over, a few in a row.
            for attempt in 1...5 {
                let result = try await fetch(page + 1)
                guard current == generation else { return }
                page += 1
                var known = Set(items.map(\.id))
                let fresh = result.items.filter { known.insert($0.id).inserted }
                items += fresh
                hasMore = result.hasMore && (!fresh.isEmpty || attempt < 5)
                if !fresh.isEmpty || !hasMore { break }
            }
        } catch {
            guard current == generation else { return }
            if !error.isCancellation {
                self.error = error
                AuthSession.shared.handle(error)
            }
        }
        isLoading = false
        loading = nil
    }
}

extension Error {
    var isCancellation: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}
