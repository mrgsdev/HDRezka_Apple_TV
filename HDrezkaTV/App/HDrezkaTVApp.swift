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

    var body: some View {
        TabView {
            Tab("Главная", systemImage: "house") {
                NavigationStack { HomeView().mediaDestinations() }
            }
            Tab(role: .search) {
                NavigationStack { SearchView().mediaDestinations() }
            }
            Tab("Что посмотреть?", systemImage: "dice") {
                NavigationStack { RouletteView().mediaDestinations() }
            }
            ForEach(CatalogSection.allCases) { section in
                Tab(section.title, systemImage: section.systemImage) {
                    NavigationStack { CatalogView(section: section).mediaDestinations() }
                }
            }
            Tab("Подборки", systemImage: "square.stack") {
                NavigationStack { CollectionsView().mediaDestinations() }
            }
            Tab("Закладки", systemImage: "bookmark") {
                NavigationStack { BookmarksView().mediaDestinations() }
            }
            Tab("Итоги", systemImage: "chart.bar.fill") {
                NavigationStack { StatsView().mediaDestinations() }
            }
            Tab("Настройки", systemImage: "gearshape") {
                NavigationStack { SettingsView() }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        // The tour, once after signing in; Settings opens it again.
        .fullScreenCover(isPresented: $showsTour) { OnboardingView() }
        .onAppear { if !onboardingSeen { showsTour = true } }
        .sheet(item: $release) { UpdateView(release: $0) }
        .task(id: scenePhase) { await announceUpdate() }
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
