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
                Button { confirmLogout = true } label: { DangerLabel("Выйти из аккаунта") }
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
                // «Лучшее» is kept as is in settings, so only its label is translated.
                ChoiceRow("Качество по умолчанию", selection: $quality, of: QualityPreference.options(isPremium: auth.isPremium)) {
                    $0 == "Лучшее" ? String(localized: "Лучшее") : $0
                }
                .onChange(of: quality) { _, value in QualityPreference.current = value }
                ChoiceRow("Формат видео", selection: $format, of: VideoFormat.allCases, label: \.title)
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
                    ValueLabel("Восстанавливать застывшее видео", recoversFrozenVideo ? String(localized: "Вкл.") : String(localized: "Выкл."))
                }
            } footer: {
                Text("Бывает, сервер не отдаёт часть видео: картинка застывает, а звук идёт дальше. Тогда плеер сам загрузит это место заново, с той же скоростью, озвучкой и субтитрами.")
            }

            Section {
                Button("Боковое меню…") { editsMenu = true }
                ChoiceRow("Язык", selection: $language, of: AppLanguage.allCases, label: \.title)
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
                Button(action: checkForUpdate) { ValueLabel("Обновления", updateStatus) }
                Button("О приложении") { showAbout = true }
            }
        }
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

/// The label of a button that shows a setting's value, in the colours of the rows that open a page.
private struct ValueLabel: View {
    let title: LocalizedStringKey
    let value: String

    init(_ title: LocalizedStringKey, _ value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        LabeledContent {
            Text(value).foregroundStyle(.secondary)
        } label: {
            Text(title).foregroundStyle(Color.primary)
        }
    }
}

/// A setting with a page of its own to pick from. The page of a `Picker` has nothing over its rows, so
/// the first of them lay under the name of the section, blurred.
private struct ChoiceRow<Value: Hashable>: View {
    let title: LocalizedStringKey
    @Binding var selection: Value
    let values: [Value]
    let label: (Value) -> String

    init(_ title: LocalizedStringKey, selection: Binding<Value>, of values: [Value], label: @escaping (Value) -> String) {
        self.title = title
        _selection = selection
        self.values = values
        self.label = label
    }

    var body: some View {
        NavigationLink {
            ChoicePage(title: title, selection: $selection, values: values, label: label)
        } label: {
            LabeledContent(title, value: label(selection))
        }
    }
}

private struct ChoicePage<Value: Hashable>: View {
    let title: LocalizedStringKey
    @Binding var selection: Value
    let values: [Value]
    let label: (Value) -> String

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Value?

    var body: some View {
        Form {
            Section(title) {
                ForEach(values, id: \.self) { value in
                    Button {
                        selection = value
                        dismiss()
                    } label: {
                        HStack {
                            Text(label(value))
                            Spacer()
                            if value == selection { Image(systemName: "checkmark") }
                        }
                        .foregroundStyle(Color.primary)
                    }
                    .focused($focused, equals: value)
                }
            }
        }
        .defaultFocus($focused, selection)
        // Below the name of the section in the corner.
        .safeAreaPadding(.top, 60)
    }
}
