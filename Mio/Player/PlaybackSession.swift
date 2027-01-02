import AVFoundation
import SwiftUI
import Combine

@MainActor
final class PlaybackSession: ObservableObject, Identifiable {
    let id = UUID()
    let player = MPVPlayer()
    let subtitles = SubtitleController()
    let queue: [Movie]
    let library: VideoLibrary
    let source: MovieSource?
    let openingPoster: UIImage?
    private var waitingForPresentation = false
    private(set) var opening: MovieOpening = .manual
    @Published private(set) var movie: Movie
    @Published private(set) var metadata = MovieMetadata()
    @Published private(set) var duration = 0.0
    @Published private(set) var position = 0.0
    @Published private(set) var playing = false
    @Published private(set) var ready = false
    @Published private(set) var finished = false
    @Published private(set) var scrubbing = false
    @Published private(set) var rate = 1.0
    @Published private(set) var holding = false
    @Published private(set) var landscape = false
    @Published private(set) var errorText: String?
    @Published private(set) var saving = false
    @Published var message: String?
    private var rotationOverride: Bool?
    private var systemPlayback: SystemPlayback?
    private var openingTime = 0.0
    private var openingSeek = false
    private var observers: [NSObjectProtocol] = []
    private var loader: Task<Void, Never>?
    private var seekWorker: Task<Void, Never>?
    private var progress = PlaybackProgress()
    private var sessionActive = false
    private var scenePhase: ScenePhase = .active
    private var messageTimer: Task<Void, Never>?

    init(_ movie: Movie, queue: [Movie], library: VideoLibrary, source: MovieSource? = nil) {
        self.source = source
        let poster = source?.movieID == movie.id ? source?.image : nil
        openingPoster = poster
        self.movie = movie
        self.library = library
        self.queue = queue
        // Posters are already transformed to the video's display orientation.
        // Start the scene request while mpv opens the file.
        landscape = Self.wantsLandscape(wide: poster.map { $0.size.width > $0.size.height } ?? false)
    }

    var mode: EndMode {
        EndMode(rawValue: UserDefaults.standard.string(forKey: MioKeys.mode) ?? "") ?? .stop
    }
    var holdRate: Double { max(1, UserDefaults.standard.double(forKey: MioKeys.holdRate)) }
    var speed: Double { holding ? holdRate : rate }

    private static func wantsLandscape(wide: Bool) -> Bool {
        let setting = UserDefaults.standard.string(forKey: MioKeys.orientation)
        return setting == "wide" || (setting != "tall" && wide)
    }

    var orientationKnown: Bool {
        let setting = UserDefaults.standard.string(forKey: MioKeys.orientation)
        return openingPoster != nil || metadata.width > 0 || errorText != nil ||
            setting == "wide" || setting == "tall"
    }

    func didPresent() {
        guard waitingForPresentation else { return }
        waitingForPresentation = false
        applyRate()
    }

    func start(waitForPresentation: Bool = false) {
        guard !sessionActive else { return }
        waitingForPresentation = waitForPresentation
        sessionActive = true
        let audio = AVAudioSession.sharedInstance()
        // Configure before opening mpv. We check again once its output is ready.
        _ = SystemPlayback.activateAudio(audio)
        let center = NotificationCenter.default
        player.onEnd = { [weak self] in
            guard let self, self.sessionActive, self.playing, !self.scrubbing, self.seekWorker == nil else { return }
            self.didReachEnd()
        }
        player.onFailure = { [weak self] message in self?.fail(message) }
        player.onClock = { [weak self] in self?.tick() }
        player.onBuffering = { [weak self] in self?.syncSystemPlayback() }
        player.onWaitingForVideo = { [weak self] waiting in
            guard let self, self.sessionActive, !self.ready, self.errorText == nil else { return }
            // Time spent waiting for the screen to return is not a read timeout.
            if waiting { self.loader?.cancel() } else { self.scheduleTimeout() }
        }
        player.onRestoredVideo = { [weak self] info in
            guard let self, self.sessionActive, self.ready else { return }
            // Do not run the initial seek, select subtitles or restart playback again.
            self.updateVideo(info)
        }
        // mpv deactivates our session when closing the old audio output. Its
        // notification may arrive even after the next movie becomes ready.
        observers.append(center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: audio, queue: .main) { [weak self] note in
            let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            guard context?.source != .app else { return }
            // System interruptions and unknown causes still require a manual resume.
            MainActor.assumeIsolated { self?.pause() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: audio, queue: .main) { [weak self] note in
            let value = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if value == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                MainActor.assumeIsolated { self?.pause() }
            }
        })
        open(movie, via: .manual)
    }

    /// Manual selection uses the same ordered folder snapshot as end-of-file
    /// playback. Checkpoint only confirmed progress before replacing the item.
    var canSelectMovie: Bool { sessionActive && !scrubbing && (ready || errorText != nil) }

    func selectMovie(id: Movie.ID) -> Bool {
        guard canSelectMovie, id != movie.id || errorText != nil,
              let next = queue.first(where: { $0.id == id }) else { return false }
        persist()
        open(next, via: .playlist)
        return true
    }

    private func open(_ next: Movie, via origin: MovieOpening) {
        opening = origin
        systemPlayback?.cancelActivation()
        loader?.cancel()
        seekWorker?.cancel()
        seekWorker = nil
        progress = PlaybackProgress()
        player.pause()
        subtitles.detach()
        movie = next
        errorText = nil
        metadata = MovieMetadata()
        position = 0
        duration = 0
        finished = false
        ready = false
        holding = false
        scrubbing = false
        playing = true
        let shouldResume = origin.allowResume && UserDefaults.standard.bool(forKey: MioKeys.resume)
        openingTime = shouldResume ? library.resumeTime(for: next) : 0
        openingSeek = false
        // Keep one system session. Invalidate the old running clock immediately,
        // without guessing the next item's duration or repeating a file probe.
        systemPlayback?.load(next, duration: nil)
        syncSystemPlayback()
        player.onReady = { [weak self] metadata in
            guard let self, self.sessionActive, self.movie.id == next.id, self.errorText == nil else { return }
            self.loader?.cancel()
            self.updateVideo(metadata)
            self.duration = metadata.duration
            self.ready = true
            if self.systemPlayback == nil { self.systemPlayback = SystemPlayback(self) }
            self.systemPlayback?.load(next, duration: self.duration)
            self.subtitles.attach(to: self.player, movie: self.library.subtitleSource(for: next))
            if self.openingSeek || (self.openingTime > 0 && self.openingTime < self.duration) {
                self.seek(self.openingTime, kind: self.openingSeek ? .manual : .automatic)
            } else {
                self.applyRate()
            }
        }
        player.load(next.url)
        scheduleTimeout()
    }

    private func updateVideo(_ info: MovieMetadata) {
        metadata = info
        if info.displayAspect != nil || info.width > 0 {
            landscape = rotationOverride ?? Self.wantsLandscape(wide: info.isLandscape)
        }
    }

    private func scheduleTimeout() {
        loader?.cancel()
        loader = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(35)) } catch { return }
            guard let self, !self.ready, self.sessionActive, self.errorText == nil else { return }
            self.fail("打开影片超时，请检查本地文件或文件夹访问权限。")
        }
    }

    private func fail(_ text: String) {
        loader?.cancel()
        persist()
        subtitles.detach()
        ready = false
        systemPlayback = nil
        seekWorker?.cancel()
        seekWorker = nil
        progress.pending = nil
        scrubbing = false
        pause()
        errorText = text
    }

    private func tick() {
        guard ready, !scrubbing, seekWorker == nil, !finished else { return }
        let now = player.currentTime().seconds
        guard now.isFinite else { return }
        let previous = position
        let current = min(duration, max(0, now))
        // Keep saving progress without redrawing the hidden timeline and subtitles.
        if scenePhase != .background { position = current }
        // A paused clock can still point at an intermediate preview after a failed seek.
        if playing, current > previous, player.isMoving {
            progress.confirm(current)
            persist(periodic: true)
        }
    }

    private var transportTime: Double {
        PlaybackProgress.transportTime(clock: player.currentTime().seconds, position: position, duration: duration,
                                       seeking: seekWorker != nil || scrubbing, finished: finished)
    }

    private func syncSystemPlayback() {
        guard sessionActive, let systemPlayback, seekWorker == nil, !scrubbing else { return }
        if !ready {
            systemPlayback.update(elapsed: openingTime, rate: 0, defaultRate: Float(rate), buffering: playing)
            return
        }
        let moving = playing && player.isMoving
        systemPlayback.update(elapsed: transportTime, rate: moving ? player.rate : 0, defaultRate: Float(rate),
                              buffering: playing && player.buffering)
        if moving {
            systemPlayback.activate(foreground: scenePhase == .active)
        } else {
            systemPlayback.cancelActivation()
        }
    }

    private func applyRate() {
        defer { syncSystemPlayback() }
        guard sessionActive, !waitingForPresentation, ready, !scrubbing, seekWorker == nil, playing else { return }
        guard !player.videoOnly || scenePhase != .background else { return }
        guard SystemPlayback.activateAudio(.sharedInstance()) else {
            pause()
            return
        }
        guard playing else { return }
        player.play(at: speed)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func pause() {
        playing = false
        systemPlayback?.cancelActivation()
        holding = false
        player.pause()
        UIApplication.shared.isIdleTimerDisabled = false
        if ready, !scrubbing, seekWorker == nil, position >= duration,
           progress.confirmed == duration { finished = true }
        persist()
        syncSystemPlayback()
    }

    func toggle() {
        guard sessionActive, errorText == nil else { return }
        if playing { pause() } else { play() }
    }

    func play() {
        guard sessionActive, errorText == nil, !playing else { return }
        playing = true
        guard ready else { syncSystemPlayback(); return }
        if seekWorker == nil, !scrubbing, finished || transportTime >= duration {
            seek(0, kind: .automatic)
        } else {
            applyRate()
        }
    }

    func rotate() {
        landscape.toggle()
        rotationOverride = landscape
    }

    func setRate(_ value: Double) {
        rate = value
        applyRate()
    }

    /// Only changes to the effective rate should trigger tactile feedback.
    @discardableResult
    func hold(_ enabled: Bool) -> Bool {
        guard enabled != holding else { return false }
        if enabled && (!playing || !ready || scrubbing || rate == holdRate) { return false }
        let previous = speed
        holding = enabled
        applyRate()
        return previous != speed
    }

    func skip(_ seconds: Double) {
        guard sessionActive, errorText == nil, !scrubbing, seconds.isFinite else { return }
        guard ready else { seekFromSystem(to: openingTime + seconds); return }
        let start = transportTime
        let target = min(duration, max(0, start + seconds))
        guard target != start else { return }
        seek(target, kind: .manual)
    }

    func seekFromSystem(to seconds: Double) {
        guard sessionActive, errorText == nil, !scrubbing, seconds.isFinite else { return }
        guard ready else {
            openingTime = max(0, seconds)
            openingSeek = true
            syncSystemPlayback()
            return
        }
        let target = min(duration, max(0, seconds))
        guard target != transportTime else { return }
        seek(target, kind: .manual)
    }

    func scrub(to fraction: Double, ended: Bool) {
        guard ready, fraction.isFinite else { return }
        if finished && fraction >= 1 && !scrubbing { return }
        if !scrubbing {
            player.pause()
            holding = false
        }
        scrubbing = !ended
        seek(fraction * duration, kind: ended ? .manual : .preview)
    }

    // One in-flight decode. While the thumb moves, keep only the most recent target.
    // On release the final seek uses zero tolerance and restores the prior play state.
    private func seek(_ seconds: Double, kind: PlaybackProgress.Kind) {
        guard ready else { return }
        let item = movie.id
        position = min(max(seconds, 0), duration)
        finished = false
        progress.pending = .init(seconds: position, kind: kind)
        guard seekWorker == nil else { return }
        systemPlayback?.cancelActivation()
        player.pause()
        seekWorker = Task { [weak self] in
            guard let self, !Task.isCancelled, item == self.movie.id else { return }
            while let job = self.progress.pending {
                self.progress.pending = nil
                // A drag uses the closest keyframe; release commits an exact seek.
                let time = min(job.seconds, max(0, self.duration - 0.001))
                let completed = await self.player.seek(time, preview: job.kind == .preview)
                guard !Task.isCancelled, item == self.movie.id else { return }
                switch self.progress.resolve(job, completed: completed) {
                case .superseded: continue
                case .preview:
                    self.seekWorker = nil
                    return
                case .failed:
                    self.seekWorker = nil
                    let now = self.player.currentTime().seconds
                    self.position = now.isFinite ? min(self.duration, max(0, now)) : (self.progress.confirmed ?? 0)
                    self.pause()
                    self.toast("未能跳转到指定进度，请重试。")
                    return
                case .success: break
                }
            }
            self.seekWorker = nil
            if !self.scrubbing {
                if self.position >= self.duration && self.playing {
                    self.didReachEnd()
                } else {
                    self.finished = self.position >= self.duration
                    self.persist()
                    self.applyRate()
                }
            }
        }
    }

    private func didReachEnd() {
        guard !finished, ready else { return }
        position = duration
        progress.confirm(duration)
        finished = true
        holding = false
        // Only a real stop should publish a pause and reveal the controls.
        // Save the completed movie before open resets progress or seek rewinds.
        switch mode.action(after: movie, in: queue) {
        case .stop:
            pause()
        case .replay:
            persist()
            seek(0, kind: .automatic)
        case .open(let index, let allowResume):
            persist()
            open(queue[index], via: .autoAdvance(allowResume: allowResume))
        }
    }

    private func persist(periodic: Bool = false) {
        guard ready, let time = progress.checkpoint(periodic: periodic) else { return }
        library.record(movie, position: time, duration: duration, finished: time >= duration)
    }

    func finishScrubIfNeeded() {
        if scrubbing { scrub(to: position / max(duration, 0.001), ended: true) }
    }

    func updateScenePhase(_ phase: ScenePhase) {
        guard sessionActive, phase != scenePhase else { return }
        scenePhase = phase
        systemPlayback?.cancelActivation()
        player.setBackground(phase == .background)
        if phase == .active {
            // Read the running clock without restarting a paused player or seeking.
            tick()
            if player.videoOnly, playing, player.rate == 0 {
                applyRate()
            } else { syncSystemPlayback() }
        } else {
            // System overlays can cancel touches without delivering their end events.
            finishScrubIfNeeded()
            hold(false)
            if phase == .background {
                if player.videoOnly {
                    player.pause()
                    syncSystemPlayback()
                }
                persist()
            }
        }
    }

    func stop() {
        guard sessionActive else { return }
        sessionActive = false
        scenePhase = .active
        systemPlayback = nil
        pause()
        ready = false
        loader?.cancel()
        seekWorker?.cancel()
        seekWorker = nil
        progress.pending = nil
        messageTimer?.cancel()
        player.stop()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        subtitles.detach()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func snapshot(haptics: PlaybackHaptics) {
        guard ready, !saving else { return }
        let withCaptions = subtitles.style.includeInPNG && subtitles.isEnabled
        saving = true
        haptics.shutter()
        Task {
            defer { saving = false }
            do {
                let image = await player.capture(subtitles: withCaptions)
                try await FrameExporter.savePNG(image)
                toast("PNG 已保存到相册")
            } catch {
                guard sessionActive else { return }
                haptics.failure()
                toast(error.localizedDescription)
            }
        }
    }

    private func toast(_ text: String) {
        messageTimer?.cancel()
        message = text
        messageTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            if !Task.isCancelled { self?.message = nil }
        }
    }
}
