import AVKit
import OSLog
import UIKit

struct PlaybackRequest {
    let postId: String
    let title: String
    let posterURL: URL?
    let favs: String
    /// The dub that plays; the player changes it when another is picked there.
    var translator: Translator
    /// Every dub of the title, for the player's own menu.
    var translators: [Translator] = []
    /// All seasons for this translator; used for "next episode".
    var seasons: [Season]
    var seasonId: String?
    var episodeId: String?
    /// nil resumes from the saved position, 0 starts over.
    var startPosition: Double?
    /// For «Итоги»: what the title is, where it is from and when it came out.
    var genres: [String]?
    var kind: MediaKind?
    var path: String?
    var countries: [String]?
    var year: Int?
}

@MainActor
enum PlayerPresenter {
    private static var root: UIViewController? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
    }

    /// Whether the player, a sheet or an alert is open over the app.
    static var isCovered: Bool { root?.presentedViewController != nil }

    static func present(_ request: PlaybackRequest) {
        guard var top = root else { return }
        while let presented = top.presentedViewController {
            // Pressed twice before the player came up: a second one over it would play on its own.
            if presented is RezkaPlayerViewController { return }
            top = presented
        }
        top.present(RezkaPlayerViewController(request: request), animated: true)
    }
}

/// Full-screen player: system transport bar plus quality/subtitle menus and a WebVTT overlay
/// (HDrezka serves subtitles as separate files that AVPlayer cannot attach to an MP4 by itself).
final class RezkaPlayerViewController: AVPlayerViewController, AVPlayerViewControllerDelegate {
    private var request: PlaybackRequest
    private var stream: StreamInfo?
    private var quality: StreamQuality?
    private var subtitle: SubtitleTrack?
    private var cues: [SubtitleCue] = []
    /// Kept for the whole player session, across quality switches and episodes.
    private var speed: Float = 1

    private static let speedOptions: [Float] = [1, 1.25, 1.5, 1.75, 2]

    private let subtitleLabel = UILabel()
    /// Where the subtitles sit: low over the picture, or above the timeline while it is on screen.
    private var subtitleAtBottom: NSLayoutConstraint?
    private var subtitleAboveControls: NSLayoutConstraint?
    private let spinner = UIActivityIndicatorView(style: .large)

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var loadedObservation: NSKeyValueObservation?
    /// How much of the video has loaded, for the line under the title; nil until known.
    private var loadedPercent: Int?
    /// When the video ends at the speed used, for the same line; nil until its length is known.
    private var endsAt: Date?
    /// That line as the player has it.
    private var shownLine: String?
    private var clockTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var translatorTask: Task<Void, Never>?
    private var remoteSaveTask: Task<Void, Never>?
    private var errorTask: Task<Void, Never>?

    private var pendingSeek: Double?
    /// False while the next episode loads: the video on screen is still the last one's then, and its
    /// time must not be saved as the new one's.
    private var playsRequested = false
    /// Which of the quality's links plays; see `StreamQuality.sources`.
    private var sourceIndex = 0
    private let format = VideoFormat.current
    /// Ends a wait for a piece of HLS that never comes; see `watchWaiting`.
    private var waitTask: Task<Void, Never>?
    private var waitObservation: NSKeyValueObservation?
    private var playsHLS: Bool { format == .hls && sourceIndex == 0 && quality?.hlsURL != nil }
    private var lastLocalSave = Date.distantPast
    private var lastRemoteSave = Date()
    private var isTornDown = false
    /// For «Итоги»: where the last tick was, and whether this episode has counted as watched to the end.
    private var lastTickTime: Double?
    private var finishNoted = false

    /// The dub the player was opened with: the title's page hears of another one when it closes.
    private let openedWith: Translator
    /// Dubs found to lack the episode that plays, by id; greyed out in the menu.
    private var translatorsWithoutEpisode: Set<String> = []

    private static let log = Logger(subsystem: "com.mrgsdev.hdrezkatv", category: "player")
    /// Reloads of a frozen picture allowed within `recoveryWindow` seconds.
    private static let maxRecoveries = 3
    private static let recoveryWindow: TimeInterval = 120
    /// nil while «Восстанавливать застывшее видео» is off: then the frames are left alone.
    private let watchdog = FrozenVideoRecovery.isEnabled ? FrozenVideoWatchdog() : nil
    /// The frozen picture, kept over the video while it loads again.
    private let stillView = UIImageView()
    private var isRecovering = false
    private var recoveries: [Date] = []
    private var framesSinceReload = 0
    /// Reloads didn't help: none start again until another quality or episode.
    private var recoveryGaveUp = false

    init(request: PlaybackRequest) {
        self.request = request
        openedWith = request.translator
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        player = AVPlayer()
        waitObservation = player?.observe(\.timeControlStatus) { [weak self] _, _ in
            DispatchQueue.main.async { self?.watchWaiting() }
        }
        // The "Скорость" menu replaces the system speed control so all options sit side by side.
        speeds = []
        setUpOverlay()
        delegate = self
        timeObserver = player?.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        // Paused, nothing ticks, yet the end moves away with every minute.
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self else { return }
                updateEndTime()
            }
        }
        load(startAt: request.startPosition)
        AchievementTracker.shared.noteStart()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { finish() }
    }

    // MARK: Loading

    private func load(startAt: Double?) {
        loadTask?.cancel()
        errorTask?.cancel()
        translatorTask?.cancel()
        translatorsWithoutEpisode = []
        resetRecovery()
        // The last episode's qualities, dubs and subtitles are not this one's: no menus until its own come.
        stream = nil
        playsRequested = false
        finishNoted = false
        lastTickTime = nil
        loadedPercent = nil
        endsAt = nil
        spinner.startAnimating()
        cues = []
        subtitleLabel.attributedText = nil
        rebuildMenus()

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stream = try await RezkaClient.shared.stream(
                    postId: request.postId,
                    translator: request.translator,
                    seasonId: request.seasonId,
                    episodeId: request.episodeId,
                    favs: request.favs
                )
                try Task.checkCancellation()
                guard let quality = QualityPreference.pick(from: stream.qualities, allowPremium: AuthSession.shared.isPremium) else {
                    throw RezkaError.noStreams
                }
                self.stream = stream
                play(quality, at: startAt ?? savedPosition())
                restoreSubtitle()
                rebuildMenus()
            } catch is CancellationError {
            } catch {
                spinner.stopAnimating()
                AuthSession.shared.handle(error)
                showError(error, retryAt: startAt)
            }
        }
    }

    private func play(_ quality: StreamQuality, at position: Double, source: Int = 0) {
        errorTask?.cancel()
        self.quality = quality
        playsRequested = true
        sourceIndex = source
        if playsHLS { loadedPercent = nil }
        pendingSeek = position > 1 ? position : nil

        let item = AVPlayerItem(url: quality.sources(format)[source])
        item.externalMetadata = metadata()
        shownLine = subtitleLine
        watchdog?.attach(to: item)
        observe(item)
        player?.replaceCurrentItem(with: item)
        player?.play()
        watchWaiting()
        loadArtwork(for: item)
    }

    /// A server may sit on a piece of HLS without an error: AVPlayer never asks for it again and waits
    /// for good. After 20 seconds with nothing new loaded the plain file takes over from the same place.
    private func watchWaiting() {
        waitTask?.cancel()
        guard playsHLS, !isTornDown, player?.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
        waitTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self, let quality else { return }
            Self.log.error("HLS gave nothing for 20 s; playing the plain file")
            play(quality, at: pendingSeek ?? currentPosition, source: 1)
        }
    }

    private func observe(_ item: AVPlayerItem) {
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async { self?.statusChanged(item) }
        }
        loadedObservation = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async { self?.updateLoaded(item) }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.itemDidFinish() }
        }
    }

    private func statusChanged(_ item: AVPlayerItem) {
        guard item === player?.currentItem else { return }
        switch item.status {
        case .readyToPlay:
            spinner.stopAnimating()
            if let pendingSeek {
                // Pending until the jump lands: the item reports 0:00 meanwhile, and that is not to be saved.
                player?.seek(to: CMTime(seconds: pendingSeek, preferredTimescale: 600)) { [weak self, weak item] _ in
                    DispatchQueue.main.async {
                        guard let self, let item, item === self.player?.currentItem else { return }
                        self.pendingSeek = nil
                    }
                }
            }
        case .failed:
            endRecovery()
            if let quality, sourceIndex + 1 < quality.sources(format).count {
                Self.log.error("Source \(self.sourceIndex) failed: \(item.error?.localizedDescription ?? "", privacy: .public); trying the next one")
                play(quality, at: pendingSeek ?? currentPosition, source: sourceIndex + 1)
            } else {
                spinner.stopAnimating()
                showError(item.error ?? RezkaError.noStreams, retryAt: pendingSeek ?? currentPosition)
            }
        default:
            break
        }
    }

    /// How much of the video has loaded, shown under the title until all of it has, so it is clear how
    /// far a quick rewind can go. HLS keeps only about a minute ahead: its share would hardly move.
    private func updateLoaded(_ item: AVPlayerItem) {
        watchWaiting()
        let duration = currentDuration
        guard item === player?.currentItem, duration > 0, !playsHLS else { return }
        let seconds = item.loadedTimeRanges.map(\.timeRangeValue.duration.seconds)
            .filter { $0.isFinite && $0 > 0 }
            .reduce(0, +)
        // The last fraction of a second is often never reported as loaded.
        let percent = seconds >= duration - 1 ? 100 : min(Int(seconds / duration * 100), 99)
        guard percent != loadedPercent else { return }
        loadedPercent = percent
        refreshSubtitleLine()
    }

    /// When the video ends if it plays on at this speed.
    private func updateEndTime() {
        // Another quality or dub, or the video loading again, has no length until it is ready: the end stays.
        let duration = currentDuration
        guard duration > 0, playsRequested, !isTornDown else { return }
        guard !isPreviewClip else {
            endsAt = nil
            refreshSubtitleLine()
            return
        }
        let left = max(duration - (pendingSeek ?? currentPosition), 0)
        let end = Date().addingTimeInterval(left / Double(speed))
        // It wavers by a fraction of a second from tick to tick, which near a full minute would flip it.
        if let endsAt, abs(end.timeIntervalSince(endsAt)) < 5 { return }
        endsAt = end
        refreshSubtitleLine()
    }

    private func refreshSubtitleLine() {
        let line = subtitleLine
        guard line != shownLine, let item = player?.currentItem else { return }
        shownLine = line
        item.externalMetadata = item.externalMetadata.filter { $0.identifier != .iTunesMetadataTrackSubTitle }
            + [metadataItem(.iTunesMetadataTrackSubTitle, line as NSString)]
    }

    private func itemDidFinish() {
        guard !isPreviewClip else {
            // A premium-quality teaser ended: keep the episode unwatched and stay on it.
            dismiss(animated: true)
            return
        }
        recordProgress(force: true, finished: true)
        if nextEpisode() != nil {
            playNext()
        } else {
            dismiss(animated: true)
        }
    }

    // MARK: Menus

    private func rebuildMenus() {
        var items: [UIMenuElement] = []

        if let stream {
            let qualities = stream.qualities.sorted { $0.rank > $1.rank }.map { option in
                // Without Premium it would play only a teaser, and be the quality of every video after it.
                let isLocked = option.isPremium && !AuthSession.shared.isPremium && option != quality
                return UIAction(title: option.isPremium ? "\(option.label) ★ Premium" : option.label,
                                attributes: isLocked ? .disabled : [], state: option == quality ? .on : .off) { [weak self] _ in
                    self?.switchQuality(option)
                }
            }
            items.append(UIMenu(title: String(localized: "Качество"), image: UIImage(systemName: "slider.horizontal.3"), options: .singleSelection, children: qualities))

            if request.translators.count > 1 {
                items.append(UIMenu(title: String(localized: "Озвучка"), image: UIImage(systemName: "person.wave.2"), options: .singleSelection, children: request.translators.map(dubAction)))
            }

            if !stream.subtitles.isEmpty {
                var tracks = [UIAction(title: String(localized: "Выключены"), state: subtitle == nil ? .on : .off) { [weak self] _ in
                    self?.selectSubtitle(nil)
                }]
                tracks += stream.subtitles.map { track in
                    UIAction(title: track.label, state: track == subtitle ? .on : .off) { [weak self] _ in
                        self?.selectSubtitle(track)
                    }
                }
                items.append(UIMenu(title: String(localized: "Субтитры"), image: UIImage(systemName: "captions.bubble"), options: .singleSelection, children: tracks))
            }
        }

        let speeds = Self.speedOptions.map { rate in
            UIAction(title: Self.speedLabel(rate), state: rate == speed ? .on : .off) { [weak self] _ in
                self?.setSpeed(rate)
            }
        }
        items.append(UIMenu(title: String(localized: "Скорость"), image: UIImage(systemName: "gauge.with.dots.needle.67percent"), options: .singleSelection, children: speeds))

        if nextEpisode() != nil {
            items.append(UIAction(title: String(localized: "Следующая серия"), image: UIImage(systemName: "forward.end")) { [weak self] _ in
                self?.playNext()
            })
        }

        transportBarCustomMenuItems = items
    }

    /// A dub in the menu, greyed out when it can't play this episode here.
    private func dubAction(_ translator: Translator) -> UIAction {
        let isCurrent = translator == request.translator
        let lacksEpisode = translatorsWithoutEpisode.contains(translator.id)
        // Without Premium it would play only a teaser, from wherever the film is now.
        let isLocked = translator.isPremium && !AuthSession.shared.isPremium
        // The mark goes first: a long name is cut off at its end.
        let title = lacksEpisode ? String(localized: "Нет этой серии · \(translator.name)")
            : translator.isPremium ? "★ Premium · \(translator.name)" : translator.name
        return UIAction(title: title, attributes: !isCurrent && (lacksEpisode || isLocked) ? .disabled : [], state: isCurrent ? .on : .off) { [weak self] _ in
            self?.switchTranslator(translator)
        }
    }

    private func switchQuality(_ option: StreamQuality) {
        guard option != quality else { return }
        QualityPreference.current = option.label
        resetRecovery()
        play(option, at: pendingSeek ?? currentPosition)
        rebuildMenus()
    }

    /// `defaultRate` is what `play()` resumes at, so the speed survives pausing and the next episode.
    private func setSpeed(_ rate: Float) {
        speed = rate
        player?.defaultRate = rate
        if let player, player.rate != 0 { player.rate = rate }
        updateEndTime()
        rebuildMenus()
    }

    private static func speedLabel(_ rate: Float) -> String {
        rate == 1 ? String(localized: "Обычная") : rate.formatted() + "×"
    }

    // MARK: Dubs

    /// Plays the same episode or film in another dub, from where it is now, at the same speed and with
    /// the same subtitles. A series' dub has its episodes looked up first: should it lack this one, the
    /// player says so and the dub on screen plays on. So it does when the site gives nothing.
    private func switchTranslator(_ translator: Translator) {
        translatorTask?.cancel()
        // Picked back while another was on its way: this one never stopped.
        guard translator != request.translator, stream != nil, !isTornDown else {
            spinner.stopAnimating()
            return
        }
        spinner.startAnimating()
        let request = request
        translatorTask = Task { [weak self] in
            do {
                var seasons = request.seasons
                if let seasonId = request.seasonId, let episodeId = request.episodeId {
                    seasons = try await RezkaClient.shared.seasons(postId: request.postId, translatorId: translator.id, favs: request.favs)
                    try Task.checkCancellation()
                    guard seasons.contains(where: { $0.id == seasonId && $0.episodes.contains { $0.id == episodeId } }) else {
                        self?.translatorsWithoutEpisode.insert(translator.id)
                        self?.keepDub(String(localized: "В озвучке «\(translator.name)» нет этой серии"))
                        return
                    }
                }
                let stream = try await RezkaClient.shared.stream(
                    postId: request.postId,
                    translator: translator,
                    seasonId: request.seasonId,
                    episodeId: request.episodeId,
                    favs: request.favs
                )
                try Task.checkCancellation()
                guard let self, !isTornDown else { return }
                // The same quality when the dub has it, else as at the start.
                guard let quality = stream.qualities.first(where: { $0.label == self.quality?.label && (!$0.isPremium || AuthSession.shared.isPremium) })
                    ?? QualityPreference.pick(from: stream.qualities, allowPremium: AuthSession.shared.isPremium)
                else { throw RezkaError.noStreams }
                // From where it is headed when it is still on its way to the place it resumes at.
                let position = pendingSeek ?? currentPosition
                // The old dub's place is saved under it before the new one takes over.
                recordProgress(force: true)
                resetRecovery()
                self.request.translator = translator
                self.request.seasons = seasons
                self.stream = stream
                // Out of a pause too, like another quality: a video that never played takes no presses on tvOS.
                play(quality, at: position)
                restoreSubtitle()
            } catch where error.isCancellation {
            } catch {
                AuthSession.shared.handle(error)
                self?.keepDub(String(localized: "Не удалось включить озвучку «\(translator.name)»"), error.localizedDescription)
            }
        }
    }

    /// The dub on screen plays on: the menu marks it again, and a note says why.
    private func keepDub(_ title: String, _ message: String? = nil) {
        spinner.stopAnimating()
        rebuildMenus()
        showNote(title, message)
    }

    // MARK: Subtitles

    private func restoreSubtitle() {
        let track = SubtitlePreference.current.flatMap { label in stream?.subtitles.first { $0.label == label } }
        selectSubtitle(track, remember: false)
    }

    private func selectSubtitle(_ track: SubtitleTrack?, remember: Bool = true) {
        subtitle = track
        cues = []
        subtitleLabel.attributedText = nil
        if remember { SubtitlePreference.current = track?.label }
        rebuildMenus()

        subtitleTask?.cancel()
        guard let track else { return }
        subtitleTask = Task { [weak self] in
            guard let text = try? await RezkaClient.shared.downloadText(track.url) else { return }
            let cues = WebVTT.parse(text)
            guard let self, !Task.isCancelled, subtitle == track else { return }
            self.cues = cues
        }
    }

    private func setUpOverlay() {
        guard let overlay = contentOverlayView else { return }

        stillView.contentMode = .scaleAspectFit
        stillView.isHidden = true
        stillView.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(stillView)

        subtitleLabel.numberOfLines = 0
        subtitleLabel.textAlignment = .center
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(subtitleLabel)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(spinner)

        let atBottom = subtitleLabel.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -90)
        subtitleAtBottom = atBottom
        subtitleAboveControls = subtitleLabel.bottomAnchor.constraint(equalTo: unobscuredContentGuide.bottomAnchor, constant: -30)

        NSLayoutConstraint.activate([
            stillView.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            stillView.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            stillView.topAnchor.constraint(equalTo: overlay.topAnchor),
            stillView.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            subtitleLabel.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            subtitleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.leadingAnchor, constant: 160),
            atBottom,
            spinner.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
        ])
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willTransitionToVisibilityOfTransportBar visible: Bool,
        with coordinator: any AVPlayerViewControllerAnimationCoordinator
    ) {
        coordinator.addCoordinatedAnimations({ [weak self] in
            guard let self else { return }
            (visible ? subtitleAtBottom : subtitleAboveControls)?.isActive = false
            (visible ? subtitleAboveControls : subtitleAtBottom)?.isActive = true
            contentOverlayView?.layoutIfNeeded()
        })
    }

    private func showSubtitle(_ text: String?) {
        guard let text else {
            subtitleLabel.attributedText = nil
            return
        }
        guard subtitleLabel.attributedText?.string != text else { return }
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black
        shadow.shadowBlurRadius = 6
        shadow.shadowOffset = CGSize(width: 0, height: 2)
        subtitleLabel.attributedText = NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: 48, weight: .semibold),
            .foregroundColor: UIColor.white,
            .strokeColor: UIColor.black,
            .strokeWidth: -2.5,
            .shadow: shadow,
        ])
    }

    // MARK: Progress

    private var currentPosition: Double {
        let seconds = player?.currentTime().seconds ?? 0
        return seconds.isFinite ? seconds : 0
    }

    private var currentDuration: Double {
        let seconds = player?.currentItem?.duration.seconds ?? 0
        return seconds.isFinite ? seconds : 0
    }

    private func tick(_ time: Double) {
        if !cues.isEmpty { showSubtitle(WebVTT.text(at: time, in: cues)) }
        if Date().timeIntervalSince(lastLocalSave) > 5 { recordProgress() }
        watchFrames(at: time)
        countWatched(upTo: time)
        updateEndTime()
    }

    /// Adds the video that played since the last tick to «Итоги»; a jump or a pause adds nothing.
    private func countWatched(upTo time: Double) {
        defer { lastTickTime = time }
        guard playsRequested, let player, let last = lastTickTime, player.timeControlStatus == .playing, pendingSeek == nil, !isPreviewClip else { return }
        let played = time - last
        guard played > 0, played < 1.5 * Double(max(player.rate, 1)) else { return }
        let known = WatchStats.shared.titles[request.postId]
        WatchStats.shared.add(played, postId: request.postId, title: WatchStats.Title(
            name: request.title,
            kind: request.kind ?? .unknown,
            genres: request.genres ?? known?.genres ?? [],
            posterURL: request.posterURL,
            path: request.path ?? known?.path,
            countries: request.countries ?? known?.countries,
            year: request.year ?? known?.year
        ), dub: request.translator.name)
    }

    private func savedPosition() -> Double {
        guard let entry = WatchProgressStore.shared.entry(postId: request.postId, seasonId: request.seasonId, episodeId: request.episodeId),
              !entry.isFinished, entry.position > 15 else { return 0 }
        return max(entry.position - 3, 0)
    }

    /// A clip under 3 minutes is the site's teaser, not the episode, when the quality or the dub needs
    /// the Premium this account lacks. Otherwise it is an episode that short, watched like any other.
    private var isPreviewClip: Bool {
        guard !AuthSession.shared.isPremium, quality?.isPremium == true || request.translator.isPremium else { return false }
        return currentDuration > 0 && currentDuration < 180
    }

    private func recordProgress(force: Bool = false, finished: Bool = false) {
        let duration = currentDuration
        guard playsRequested, duration > 0, pendingSeek == nil, !isPreviewClip else { return }
        let position = finished ? duration : currentPosition
        guard position > 0 else { return }
        lastLocalSave = Date()

        WatchProgressStore.shared.update(.init(
            postId: request.postId,
            translatorId: request.translator.id,
            seasonId: request.seasonId,
            episodeId: request.episodeId,
            position: position,
            duration: duration,
            updatedAt: Date()
        ), persistNow: force)
        // As far as «finished» goes for saved positions: the credits need not run out.
        if position >= duration * 0.92, !finishNoted {
            finishNoted = true
            AchievementTracker.shared.noteFinished(request)
        }
        AchievementTracker.shared.noteWatching()

        if force || Date().timeIntervalSince(lastRemoteSave) > 60 {
            lastRemoteSave = Date()
            let request = request
            remoteSaveTask = Task {
                await RezkaClient.shared.saveProgress(
                    postId: request.postId,
                    translatorId: request.translator.id,
                    seasonId: request.seasonId,
                    episodeId: request.episodeId,
                    position: position,
                    duration: duration
                )
            }
        }
    }

    // MARK: Frozen picture

    /// Checks the frames while the video plays; see `FrozenVideoWatchdog`. Paused, waiting for data or
    /// after a jump with the remote, there is nothing to check yet and the count starts over.
    private func watchFrames(at time: Double) {
        guard let watchdog, let player, !recoveryGaveUp, !isTornDown else { return }
        let step = time - (lastTickTime ?? time)
        guard !isPreviewClip, pendingSeek == nil, step >= 0, step < 1.5 * Double(max(player.rate, 1)),
              viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive,
              player.timeControlStatus == .playing, player.currentItem?.status == .readyToPlay
        else {
            watchdog.reset()
            return
        }
        switch watchdog.check() {
        case .frame:
            // Back once frames keep coming, wherever the reload landed: the jump may have gone to the
            // keyframe a few seconds before the place asked for.
            if isRecovering {
                framesSinceReload += 1
                if framesSinceReload >= 3 { endRecovery() }
            }
        case .waiting:
            break
        case let .frozen(stoppedAt):
            recover(stoppedAt: stoppedAt)
        }
    }

    /// The picture froze while the sound went on: loads the video again from where the picture stopped,
    /// so the seconds heard over the still are seen too. Speed, dub and subtitles stay. The second try
    /// in a row goes to the quality's next link when there is one; after three within two minutes it
    /// stops and says so, rather than reloading over and over.
    private func recover(stoppedAt: Double?) {
        guard let quality, let watchdog else { return }
        let still = FrozenVideoWatchdog.threshold * Double(speed)
        let position = stoppedAt ?? max(currentPosition - still, 0)
        // Some files end their picture a moment before the sound: nothing to bring back there.
        guard currentDuration - position > still + 2 else { return }
        let now = Date()
        recoveries = recoveries.filter { now.timeIntervalSince($0) < Self.recoveryWindow } + [now]
        guard recoveries.count <= Self.maxRecoveries else {
            Self.log.error("Picture frozen at \(position, privacy: .public) s again after \(Self.maxRecoveries) reloads; giving up")
            endRecovery()
            recoveryGaveUp = true
            showNote(
                String(localized: "Видео несколько раз застывало"),
                String(localized: "Сервер отвечает медленно. Выберите качество пониже или откройте видео заново.")
            )
            return
        }
        let source = recoveries.count >= 2 ? (sourceIndex + 1) % quality.sources(format).count : sourceIndex
        Self.log.notice("Picture frozen at \(position, privacy: .public) s; reloading, try \(self.recoveries.count), source \(source)")
        // The same still for every try in a row: it is what the viewer last saw.
        if stillView.image == nil { stillView.image = watchdog.stillImage().map { UIImage(cgImage: $0) } }
        stillView.isHidden = stillView.image == nil
        isRecovering = true
        framesSinceReload = 0
        play(quality, at: position, source: source)
    }

    private func endRecovery() {
        isRecovering = false
        stillView.isHidden = true
        stillView.image = nil
    }

    private func resetRecovery() {
        endRecovery()
        recoveryGaveUp = false
        recoveries = []
    }

    // MARK: Episodes

    private func nextEpisode() -> Episode? {
        guard let seasonId = request.seasonId, let episodeId = request.episodeId else { return nil }
        let all = request.seasons.flatMap(\.episodes)
        guard let index = all.firstIndex(where: { $0.seasonId == seasonId && $0.id == episodeId }), index + 1 < all.count else { return nil }
        return all[index + 1]
    }

    private func playNext() {
        guard let next = nextEpisode() else { return }
        recordProgress(force: true)
        request.seasonId = next.seasonId
        request.episodeId = next.id
        player?.pause()
        load(startAt: nil)
    }

    // MARK: Metadata & errors

    private var episodeLabel: String? {
        guard let seasonId = request.seasonId, let episodeId = request.episodeId else { return nil }
        let season = request.seasons.first { $0.id == seasonId }
        let episode = season?.episodes.first { $0.id == episodeId }
        return [season?.title ?? String(localized: "Сезон \(seasonId)"), episode?.title ?? String(localized: "Серия \(episodeId)"), request.translator.name].joined(separator: " · ")
    }

    private func metadata() -> [AVMetadataItem] {
        var items = [metadataItem(.commonIdentifierTitle, request.title as NSString)]
        items.append(metadataItem(.iTunesMetadataTrackSubTitle, subtitleLine as NSString))
        return items
    }

    /// The episode and dub, when it ends, then how much has loaded until all of it has.
    private var subtitleLine: String {
        let end = endsAt.map { String(localized: "закончится в \($0.formatted(date: .omitted, time: .shortened))") }
        return [episodeLabel ?? request.translator.name, end, loadedLine].compactMap { $0 }.joined(separator: " · ")
    }

    private var loadedLine: String? {
        guard let loadedPercent, loadedPercent < 100 else { return nil }
        let share = (Double(loadedPercent) / 100).formatted(.percent)
        if request.episodeId != nil { return String(localized: "Серия загружена на \(share)") }
        return switch request.kind {
        case .cartoon: String(localized: "Мультфильм загружен на \(share)")
        case .anime: String(localized: "Аниме загружено на \(share)")
        default: String(localized: "Фильм загружен на \(share)")
        }
    }

    private func metadataItem(_ identifier: AVMetadataIdentifier, _ value: NSCopying & NSObjectProtocol) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value
        item.extendedLanguageTag = "und"
        return item.copy() as! AVMetadataItem
    }

    private func loadArtwork(for item: AVPlayerItem) {
        guard let url = request.posterURL else { return }
        Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url), let self, item === player?.currentItem else { return }
            let artwork = metadataItem(.commonIdentifierArtwork, data as NSData)
            item.externalMetadata.append(artwork)
        }
    }

    /// Offers to ask the site for the video again, which also renews links that ran out.
    private func showError(_ error: Error, retryAt position: Double?) {
        let alert = UIAlertController(title: String(localized: "Не удалось воспроизвести"), message: error.localizedDescription, preferredStyle: .alert)
        let retry = UIAlertAction(title: String(localized: "Повторить"), style: .default) { [weak self] _ in
            self?.load(startAt: position)
        }
        alert.addAction(retry)
        alert.preferredAction = retry
        alert.addAction(UIAlertAction(title: String(localized: "Закрыть"), style: .cancel) { [weak self] _ in
            self?.dismiss(animated: true)
        })
        errorTask = presentWhenClear(alert)
    }

    /// A note over the video, which plays on.
    private func showNote(_ title: String, _ message: String?) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Понятно"), style: .cancel))
        presentWhenClear(alert)
    }

    /// A menu open over the video, or still closing, would swallow the alert, so it waits for that.
    @discardableResult
    private func presentWhenClear(_ alert: UIAlertController) -> Task<Void, Never> {
        Task { [weak self] in
            while let self, !isTornDown, presentedViewController != nil {
                try? await Task.sleep(for: .milliseconds(300))
                if Task.isCancelled { return }
            }
            guard let self, !isTornDown, !Task.isCancelled else { return }
            present(alert, animated: true)
        }
    }

    private func finish() {
        guard !isTornDown else { return }
        isTornDown = true
        recordProgress(force: true)
        if request.translator != openedWith {
            NotificationCenter.default.post(name: .dubChangedInPlayer, object: nil, userInfo: ["postId": request.postId, "translatorId": request.translator.id])
        }
        // Once the final position reaches the site, let "continue watching" refresh.
        let save = remoteSaveTask
        Task {
            await save?.value
            NotificationCenter.default.post(name: .watchHistoryChanged, object: nil)
        }
        loadTask?.cancel()
        errorTask?.cancel()
        subtitleTask?.cancel()
        waitTask?.cancel()
        translatorTask?.cancel()
        clockTask?.cancel()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
        statusObservation = nil
        player?.pause()
    }
}
