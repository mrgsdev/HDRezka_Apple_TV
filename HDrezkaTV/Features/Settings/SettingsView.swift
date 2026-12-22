import SwiftUI

struct SettingsView: View {
    @Environment(AuthSession.self) private var auth

    @State private var mirror = Mirror.current.absoluteString
    @State private var mirrorStatus: String?
    @State private var foundMirrors: [URL] = []
    @State private var isSearchingMirrors = false
    @State private var quality = QualityPreference.current
    @AppStorage(VideoFormat.key) private var format = VideoFormat.mp4
    @AppStorage(FrozenVideoRecovery.key) private var recoversFrozenVideo = false
    @State private var language = AppLanguage.current
    @State private var confirmLogout = false
    @State private var showAbout = false
    @State private var parentalSheet: ParentalSheet.Mode?
    @State private var showsTour = false
    @State private var release: UpdateCheck.Release?
    @State private var editsMenu = false

    /// The language the app runs in; another choice takes a relaunch.
    private static let launchLanguage = AppLanguage.current

    static let mirrorHint = String(localized: "Напишите на mirror@hdrezka.org, чтобы узнать актуальное зеркало, и введите его сюда.")

    var body: some View {
        Form {
            Section("Аккаунт") {
                LabeledContent("Статус", value: auth.isLoggedIn ? String(localized: "Вход выполнен") : String(localized: "Не выполнен вход"))
                LabeledContent("Подписка", value: auth.isPremium ? "HDrezka Premium" : String(localized: "Обычный аккаунт"))
                Button("Выйти из аккаунта", role: .destructive) { confirmLogout = true }
            }

            Section {
                TextField("https://rezka.fi", text: $mirror)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(applyMirror)
                Button("Применить зеркало", action: applyMirror)
                Button {
                    Task { await findMirrors() }
                } label: {
                    HStack {
                        Text(isSearchingMirrors ? "Ищем рабочие зеркала…" : "Найти рабочее зеркало")
                        if isSearchingMirrors {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(isSearchingMirrors)
                ForEach(foundMirrors, id: \.self) { url in
                    Button {
                        apply(url)
                    } label: {
                        LabeledContent(url.host() ?? url.absoluteString, value: url == Mirror.current ? String(localized: "Текущее") : String(localized: "Выбрать"))
                    }
                }
            } header: {
                Text("Зеркало сайта")
            } footer: {
                Text(mirrorStatus ?? Self.mirrorHint + " " + String(localized: "Сессия перенесётся на новое зеркало."))
            }

            Section {
                Picker("Качество по умолчанию", selection: $quality) {
                    // «Лучшее» is kept as is in settings, so only its label is translated.
                    ForEach(QualityPreference.options(isPremium: auth.isPremium), id: \.self) { Text($0 == "Лучшее" ? String(localized: "Лучшее") : $0).tag($0) }
                }
                .onChange(of: quality) { _, value in QualityPreference.current = value }
                Picker("Формат видео", selection: $format) {
                    ForEach(VideoFormat.allCases) { Text($0.title).tag($0) }
                }
            } header: {
                Text("Воспроизведение")
            } footer: {
                Text("HLS загружает видео короткими частями. Если оно не откроется или зависнет, плеер сам включит MP4.")
            }

            Section {
                // Not a Toggle: tvOS writes its state as "On" even when everything else is in Russian.
                Button {
                    recoversFrozenVideo.toggle()
                } label: {
                    LabeledContent("Восстанавливать застывшее видео", value: recoversFrozenVideo ? String(localized: "Вкл.") : String(localized: "Выкл."))
                }
            } footer: {
                Text("Бывает, сервер не отдаёт часть видео: картинка застывает, а звук идёт дальше. Тогда плеер сам загрузит это место заново, с той же скоростью, озвучкой и субтитрами.")
            }

            Section {
                Button("Боковое меню…") { editsMenu = true }
                Picker("Язык", selection: $language) {
                    ForEach(AppLanguage.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: language) { _, value in AppLanguage.current = value }
                if language != Self.launchLanguage {
                    Button("Закрыть REZKA", action: closeApp)
                }
            } header: {
                Text("Интерфейс")
            } footer: {
                Text(language == Self.launchLanguage
                    ? "Названия и описания приходят с сайта и остаются на русском."
                    : "Язык сменится, когда вы откроете REZKA снова.")
            }

            ParentalSection(sheet: $parentalSheet)

            Section {
                Button("Знакомство с REZKA") { showsTour = true }
                Button(action: checkForUpdate) { LabeledContent("Обновления", value: updateStatus) }
                Button("О приложении") { showAbout = true }
            }
        }
        .navigationTitle("Настройки")
        .fullScreenCover(item: $parentalSheet) { mode in
            ParentalSheet(mode: mode)
        }
        .fullScreenCover(isPresented: $showsTour) { OnboardingView() }
        .fullScreenCover(isPresented: $editsMenu) { MenuEditor() }
        .sheet(item: $release) { UpdateView(release: $0) }
        .confirmationDialog("Выйти из аккаунта?", isPresented: $confirmLogout) {
            Button("Выйти", role: .destructive) { Task { await auth.logout() } }
        }
        .alert("REZKA", isPresented: $showAbout) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(aboutText)
        }
    }

    private var updateStatus: String {
        switch UpdateCheck.shared.state {
        case .idle: String(localized: "Проверить")
        case .checking: String(localized: "Проверяем…")
        case .upToDate: String(localized: "У вас последняя версия")
        case .failed: String(localized: "Не удалось проверить")
        case let .available(release): String(localized: "Вышла \(release.version)")
        }
    }

    /// Opens the version already found, else looks for one.
    private func checkForUpdate() {
        if case let .available(found) = UpdateCheck.shared.state {
            release = found
            return
        }
        Task {
            await UpdateCheck.shared.check()
            if case let .available(found) = UpdateCheck.shared.state { release = found }
        }
    }

    private var aboutText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        let mirror = Mirror.current.host() ?? Mirror.current.absoluteString
        return [
            String(localized: "Версия \(version) (\(build))"),
            String(localized: "Зеркало: \(mirror)"),
            "",
            String(localized: "Неофициальный клиент HDrezka для Apple TV"),
            String(localized: "Разработчик: github.com/mrgsdev"),
        ].joined(separator: "\n")
    }

    /// tvOS has no way for an app to relaunch itself, so this only closes it, with everything saved.
    private func closeApp() {
        CookieVault.save()
        WatchProgressStore.shared.persist()
        WatchStats.shared.persist()
        exit(0)
    }

    private func applyMirror() {
        guard let url = Mirror.normalize(mirror) else {
            mirrorStatus = String(localized: "Некорректный адрес")
            return
        }
        apply(url)
    }

    private func apply(_ url: URL) {
        Mirror.current = url
        mirror = url.absoluteString
        mirrorStatus = String(localized: "Сохранено: \(url.host() ?? url.absoluteString)")
        auth.refresh()
    }

    private func findMirrors() async {
        isSearchingMirrors = true
        mirrorStatus = nil
        foundMirrors = await Mirror.findWorking()
        isSearchingMirrors = false

        if foundMirrors.isEmpty {
            mirrorStatus = String(localized: "Рабочих зеркал не нашли.") + " " + Self.mirrorHint
        } else if foundMirrors.contains(Mirror.current) {
            mirrorStatus = String(localized: "Текущее зеркало работает. Можно выбрать и другое из найденных.")
        } else {
            mirrorStatus = String(localized: "Текущее зеркало не отвечает. Выберите одно из найденных.")
        }
    }
}
