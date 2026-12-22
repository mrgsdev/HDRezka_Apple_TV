import SwiftUI

@main
struct HDrezkaTVApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        URLCache.shared = URLCache(memoryCapacity: 80 * 1024 * 1024, diskCapacity: 400 * 1024 * 1024)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(AuthSession.shared)
                .environment(WatchProgressStore.shared)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                CookieVault.save()
                WatchProgressStore.shared.persist()
                WatchStats.shared.persist()
            }
        }
    }
}

struct RootView: View {
    @Environment(AuthSession.self) private var auth

    var body: some View {
        if auth.isLoggedIn {
            MainTabView()
                .task { AchievementTracker.shared.start() }
        } else {
            LoginView()
        }
    }
}

struct MainTabView: View {
    @AppStorage("onboardingSeen") private var onboardingSeen = false
    @State private var showsTour = false
    @State private var release: UpdateCheck.Release?
    @Environment(\.scenePhase) private var scenePhase
    @State private var layout = MenuLayout.shared
    @State private var selection = MenuLayout.shared.launchSection.id
    @State private var states = SectionStates()
    @AppStorage("mirror") private var mirror = ""

    var body: some View {
        TabView(selection: $selection) {
            ForEach(layout.visible) { section in
                Tab(section.title, systemImage: section.systemImage, value: section.id, role: section == .search ? .search : nil) {
                    NavigationStack { screen(section).mediaDestinations() }
                        // The search field starts in the corner, under the name of the section.
                        .padding(.top, section == .search ? 60 : 0)
                }
            }
            Tab("Настройки", systemImage: "gearshape", value: "settings") {
                NavigationStack { SettingsView() }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        // The tour, once after signing in; Settings opens it again.
        .fullScreenCover(isPresented: $showsTour) { OnboardingView() }
        .onAppear { if !onboardingSeen { showsTour = true } }
        .sheet(item: $release) { UpdateView(release: $0) }
        .task(id: scenePhase) { await announceUpdate() }
        // Here, not in Bookmarks: the title may have been opened in another section.
        .onReceive(NotificationCenter.default.publisher(for: .bookmarksChanged)) { _ in
            states.bookmarks.isStale = true
        }
        // Nothing of the mirror before.
        .onChange(of: mirror) { states = SectionStates() }
    }

    @ViewBuilder
    private func screen(_ section: MenuSection) -> some View {
        switch section {
        case .home: HomeView(model: states.home)
        case .search: SearchView(model: states.search)
        case .roulette: RouletteView(model: states.roulette)
        case let .catalog(section): CatalogView(model: states.catalog(section))
        case .collections: CollectionsView(loader: states.collections)
        case .bookmarks: BookmarksView(model: states.bookmarks)
        case .stats: StatsView(period: states.stats)
        }
    }

    /// Tells of a new version once, when REZKA is opened or comes back; never over the player or
    /// anything else that is open.
    private func announceUpdate() async {
        guard scenePhase == .active, onboardingSeen else { return }
        // Home's own requests go first.
        try? await Task.sleep(for: .seconds(4))
        guard !Task.isCancelled, let found = await UpdateCheck.shared.newRelease(),
              !Task.isCancelled, !PlayerPresenter.isCovered else { return }
        UpdateCheck.shared.noteAnnounced(found)
        release = found
    }
}
