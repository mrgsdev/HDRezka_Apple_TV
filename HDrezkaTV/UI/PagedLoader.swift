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

    private var page = 0
    private var generation = 0
    private var fetch: ((Int) async throws -> Page<Item>)?
    /// The page on its way, in a task of its own: a view cancels its tasks as it goes, and one that
    /// comes back at once would find that load still ending and start none.
    @ObservationIgnored private var loading: Task<Void, Never>?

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
    }

    /// Drops an item removed on the site without reloading, so focus stays where it was.
    func remove(id: String) {
        items.removeAll { $0.id == id }
    }

    /// Loads the next page, or waits for the one already on its way.
    func loadMore() async {
        if loading == nil, let fetch, hasMore {
            loading = Task { [generation] in await load(fetch, generation: generation) }
        }
        await loading?.value
    }

    private func load(_ fetch: (Int) async throws -> Page<Item>, generation current: Int) async {
        guard current == generation else { return }
        isLoading = true
        error = nil
        do {
            // The next page is asked for when the last card shows up, so one of repeats alone (the list
            // moved on the site meanwhile) would end the list here: it is passed over, a few in a row.
            for attempt in 1...5 {
                let result = try await fetch(page + 1)
                guard current == generation else { return }
                page += 1
                let known = Set(items.map(\.id))
                let fresh = result.items.filter { !known.contains($0.id) }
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
