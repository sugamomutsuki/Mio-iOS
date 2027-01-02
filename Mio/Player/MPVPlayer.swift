import AVFoundation
import Libmpv
import UIKit
import Metal

/// Only the playback session owns a video output. SwiftUI can lay out, rotate
/// and animate this layer without recreating either the decoder or the device.
final class MovieLayer: CAMetalLayer {
    private let lock = NSLock()
    private var tap: ((MTLTexture) -> Void)?

    func requestTexture(_ body: ((MTLTexture) -> Void)?) {
        lock.withLock { tap = body }
    }

    override func nextDrawable() -> CAMetalDrawable? {
        guard let drawable = super.nextDrawable() else { return nil }
        let handler = lock.withLock { () -> ((MTLTexture) -> Void)? in
            defer { tap = nil }
            return tap
        }
        if let handler {
            drawable.addPresentedHandler { presented in
                if let frame = presented as? CAMetalDrawable { handler(frame.texture) }
            }
        }
        return drawable
    }

    @MainActor var screenPixels = CGSize.zero

    /// MPVKit's MoltenVK backend samples drawableSize at VO reconfiguration.
    /// Changing that size after the first frame leaves the old viewport in
    /// effect. Freeze bounds before VO setup and only reposition/scale later.
    @MainActor func prepare(aspect: CGFloat?) {
        guard let host = superlayer else { return }
        let ratio = aspect ?? (host.bounds.height > 0 ? host.bounds.width / host.bounds.height : 16 / 9)
        let pixels = VideoGeometry.drawable(aspect: ratio, screenPixels: screenPixels)
        let scale = max(1, contentsScale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bounds = CGRect(x: 0, y: 0, width: pixels.width / scale, height: pixels.height / scale)
        drawableSize = pixels
        _ = place(in: host.bounds, aspect: ratio)
        CATransaction.commit()
    }

    @MainActor func place(in container: CGRect, aspect: CGFloat?) -> CGRect {
        guard !container.isEmpty, !bounds.isEmpty else { return container }
        let target = VideoGeometry.fit(aspect: aspect ?? bounds.width / bounds.height, in: container)
        position = CGPoint(x: target.midX, y: target.midY)
        setAffineTransform(CGAffineTransform(scaleX: target.width / bounds.width, y: target.height / bounds.height))
        return target
    }

    // MoltenVK may briefly set a 1x1 drawable during a swapchain transition.
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if newValue.width > 1, newValue.height > 1, newValue != super.drawableSize {
                super.drawableSize = newValue
            }
        }
    }
}

private enum PlayerEvent: Sendable {
    case ready(MovieMetadata, videoOnly: Bool)
    case waitingForVideo(Bool)
    case restoredVideo(MovieMetadata)
    case clock(Double)
    case firstFrame
    case buffering(Bool)
    case ended
    case failure(String)
}

/// A single serial executor owns the entire mpv client API. Never synchronously
/// wait for a decoder, display or blocking mpv call from the main thread.
private final class PlayerCore: @unchecked Sendable {
    let queue = DispatchQueue(label: "org.mioplayer.ios.playback", qos: .userInitiated)
    private var handle: OpaquePointer?
    private var wake: DispatchSourceUserDataAdd?
    private var output: MovieLayer?
    private var fonts: SubtitleFontDirectory?
    private var send: (@Sendable (PlayerEvent) -> Void)?
    private var url: URL?
    private var loaded = false
    private var published = false
    private var didSeek = false
    private var pendingSeek: CheckedContinuation<Bool, Never>?
    private var seekID = 0
    private var lastTick: CFTimeInterval = 0
    private var ended = false
    private var background = false
    private var tracks: MovieMetadata.Tracks?
    private var deferredHook: UInt64?
    private var needsVideoRefresh = false

    private func configure(_ layer: MovieLayer) -> Bool {
        if handle != nil { return true }
        guard let h = mpv_create() else { return false }
        output = layer
        var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
        let required = [
            "vo": "gpu-next", "gpu-api": "vulkan", "gpu-context": "moltenvk",
            "access-references": "no", "hwdec": "videotoolbox", "pause": "yes", "keep-open": "yes",
            // On iOS this prevents AudioUnit from adding mixWithOthers when
            // it opens or replaces the app's nonmixing playback session.
            "audio-exclusive": "yes",
            "sub-auto": "no", "sid": "no", "secondary-sid": "no",
            // The host already aspect-fits the Metal layer. Never inset it again.
            "keepaspect": "no",
            "sub-font": SubtitleFontDirectory.family, "sub-font-provider": "auto",
            "embeddedfonts": "yes", "sub-ass-override": "no", "secondary-sub-ass-override": "no"
        ]
        guard mpv_set_option(h, "wid", MPV_FORMAT_INT64, &wid) >= 0,
              required.allSatisfy({ mpv_set_option_string(h, $0.key, $0.value) >= 0 }) else {
            mpv_destroy(h)
            return false
        }
        let settings = [
            "config": "no", "load-scripts": "no", "ytdl": "no", "tls-verify": "yes",
            "osc": "no", "osd-level": "0", "input-default-bindings": "no",
            "input-vo-keyboard": "no", "terminal": "no", "audio-file-auto": "no",
            "audio-display": "no", "playlist-start": "auto", "autoload-files": "no",
            "demuxer-max-bytes": "32MiB", "demuxer-max-back-bytes": "8MiB",
            "cache": "no", "hr-seek": "yes", "keep-open-pause": "yes",
            "save-position-on-quit": "no", "resume-playback": "no",
        ]
        for (name, value) in settings { mpv_set_option_string(h, name, value) }
        guard mpv_initialize(h) >= 0 else {
            mpv_destroy(h)
            return false
        }
        guard mpv_hook_add(h, 4, "on_preloaded", 0) >= 0 else {
            mpv_terminate_destroy(h)
            return false
        }
        handle = h
        let signal = DispatchSource.makeUserDataAddSource(queue: queue)
        signal.setEventHandler { [weak self] in self?.drain() }
        wake = signal
        signal.resume()
        mpv_observe_property(h, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 2, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(h, 3, "paused-for-cache", MPV_FORMAT_FLAG)
        // The callback must never use the client API. It just coalesces wakeups.
        mpv_set_wakeup_callback(h, { opaque in
            guard let opaque else { return }
            let core = Unmanaged<PlayerCore>.fromOpaque(opaque).takeUnretainedValue()
            core.wake?.add(data: 1)
        }, Unmanaged.passUnretained(self).toOpaque())
        return true
    }

    func load(_ file: URL, layer: MovieLayer, event: @escaping @Sendable (PlayerEvent) -> Void) {
        queue.async { [self] in
            guard file.isFileURL, configure(layer), let h = handle else {
                event(.failure("无法初始化 mpv 播放器。"))
                return
            }
            finishSeek(false)
            if url != nil {
                send = nil
                _ = execute(["stop"])
                releaseDeferredHook(on: h)
                while true {
                    let event = mpv_wait_event(h, 0).pointee
                    if event.event_id == MPV_EVENT_NONE { break }
                    if event.event_id == MPV_EVENT_HOOK { handleHook(event, on: h, sizing: false) }
                }
            }
            url = file
            tracks = nil
            needsVideoRefresh = background
            loaded = false
            published = false
            lastTick = 0
            ended = false
            send = event
            fonts = SubtitleFontDirectory(video: file)
            let directory = fonts?.url?.path ?? "~~/fonts"
            for (key, value) in [("pause", "yes"), ("vid", background ? "no" : "auto"),
                                 ("sid", "no"), ("secondary-sid", "no"), ("sub-fonts-dir", directory)] {
                mpv_set_property_string(h, key, value)
            }
            if !execute(["loadfile", file.path, "replace"]) {
                event(.failure("无法打开这部影片，请检查文件是否可访问。"))
            }
        }
    }

    func close() {
        queue.async { [self] in
            finishSeek(false)
            send = nil
            guard let h = handle else { return }
            if deferredHook != nil {
                _ = execute(["stop"])
                releaseDeferredHook(on: h)
            }
            mpv_set_wakeup_callback(h, nil, nil)
            mpv_terminate_destroy(h)
            handle = nil
            fonts = nil
            wake?.cancel()
            wake = nil
            // Retain the output throughout teardown even after removing the view.
            let layer = output
            output = nil
            DispatchQueue.main.async { withExtendedLifetime(layer) {} }
        }
    }

    func setBackground(_ flag: Bool) {
        queue.async { [self] in
            guard flag != background else { return }
            background = flag
            guard let h = handle else { return }
            if flag && !published { needsVideoRefresh = true }
            if flag, tracks?.videoOnly == true {
                // No audio clock to keep running. Never deselect the only stream.
                mpv_set_property_string(h, "pause", "yes")
                return
            }
            if flag || tracks?.videoOnly != true || deferredHook != nil {
                mpv_set_property_string(h, "vid", flag ? "no" : "auto")
            }
            if !flag, deferredHook != nil {
                releaseDeferredHook(on: h)
                send?(.waitingForVideo(false))
            }
        }
    }

    func set(_ key: String, _ value: String) {
        queue.async { [self] in
            if let h = handle { mpv_set_property_string(h, key, value) }
        }
    }

    func read(_ keys: [String]) async -> [String: String] {
        await withCheckedContinuation { completion in
            queue.async { [self] in
                var result: [String: String] = [:]
                if let h = handle {
                    for key in keys {
                        if let value = mpv_get_property_string(h, key) {
                            result[key] = String(cString: value)
                            mpv_free(value)
                        }
                    }
                }
                completion.resume(returning: result)
            }
        }
    }

    func execute(_ args: [String]) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let h = handle, !args.isEmpty else { return false }
        let storage = args.map { strdup($0) }
        defer { storage.forEach { free($0) } }
        guard !storage.contains(where: { $0 == nil }) else { return false }
        var argv: [UnsafePointer<CChar>?] = storage.map { UnsafePointer($0) }
        argv.append(nil)
        return mpv_command(h, &argv) >= 0
    }

    func capture(subtitles: Bool) async -> CGImage? {
        await withCheckedContinuation { completion in
            queue.async { [self] in
                guard let h = handle, published, !background else {
                    completion.resume(returning: nil)
                    return
                }
                completion.resume(returning: MPVImage.raw(h, subtitles: subtitles))
            }
        }
    }

    func seek(_ time: Double, preview: Bool) async -> Bool {
        await withCheckedContinuation { completion in
            queue.async { [self] in
                guard loaded, time.isFinite else { completion.resume(returning: false); return }
                finishSeek(false)
                ended = false
                didSeek = false
                seekID &+= 1
                let token = seekID
                pendingSeek = completion
                guard execute(["seek", String(time), preview ? "absolute+keyframes" : "absolute+exact"]) else {
                    finishSeek(false)
                    return
                }
                queue.asyncAfter(deadline: .now() + (preview ? 0.6 : 6)) { [weak self] in
                    guard let self, self.seekID == token, self.pendingSeek != nil else { return }
                    self.finishSeek(false)
                }
            }
        }
    }

    private func finishSeek(_ success: Bool) {
        let pending = pendingSeek
        pendingSeek = nil
        didSeek = false
        pending?.resume(returning: success)
    }

    private func atEnd() {
        guard published, !ended, pendingSeek == nil else { return }
        ended = true
        send?(.ended)
    }

    private func property(_ event: mpv_event) {
        guard loaded, let value = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
              let data = value.data else { return }
        switch event.reply_userdata {
        case 1 where value.format == MPV_FORMAT_DOUBLE:
            let time = data.load(as: Double.self)
            let now = CACurrentMediaTime()
            if time.isFinite, now - lastTick >= 1.0 / 16.0 {
                lastTick = now
                send?(.clock(time))
            }
        case 2 where value.format == MPV_FORMAT_FLAG:
            if data.load(as: Int32.self) != 0 { atEnd() }
            else { ended = false }
        case 3 where value.format == MPV_FORMAT_FLAG:
            send?(.buffering(data.load(as: Int32.self) != 0))
        default: break
        }
    }

    private func handleHook(_ event: mpv_event, on h: OpaquePointer, sizing: Bool) {
        guard let hook = event.data?.assumingMemoryBound(to: mpv_event_hook.self).pointee else { return }
        if sizing, let output {
            tracks = MovieMetadata.preloadedTracks(h)
            let aspect = tracks?.aspect
            // Commit geometry before libmpv creates its swapchain.
            DispatchQueue.main.sync { output.prepare(aspect: aspect) }
            if background, tracks?.videoOnly == true {
                // With vid=no this would fail with MPV_ERROR_NOTHING_TO_PLAY.
                // Retain only the ID. Leave the queue free for foreground or teardown.
                deferredHook = hook.id
                send?(.waitingForVideo(true))
                return
            }
        }
        mpv_hook_continue(h, hook.id)
    }

    private func releaseDeferredHook(on h: OpaquePointer) {
        guard let id = deferredHook else { return }
        deferredHook = nil
        mpv_hook_continue(h, id)
    }

    private func refreshVideo(on h: OpaquePointer) {
        guard needsVideoRefresh, published, !background, let url else { return }
        var width: Int64 = 0
        guard mpv_get_property(h, "video-params/w", MPV_FORMAT_INT64, &width) >= 0, width > 0 else { return }
        let info = MovieMetadata.fromMPV(h, url: url)
        guard info.width > 0, info.height > 0, info.duration > 0 else { return }
        needsVideoRefresh = false
        send?(.restoredVideo(info))
        send?(.firstFrame)
    }

    private func drain() {
        guard let h = handle else { return }
        while true {
            let event = mpv_wait_event(h, 0).pointee
            switch event.event_id {
            case MPV_EVENT_NONE: return
            case MPV_EVENT_HOOK:
                handleHook(event, on: h, sizing: true)
            case MPV_EVENT_FILE_LOADED:
                loaded = true
            case MPV_EVENT_VIDEO_RECONFIG:
                refreshVideo(on: h)
            case MPV_EVENT_SEEK:
                if pendingSeek != nil { didSeek = true }
            case MPV_EVENT_PLAYBACK_RESTART:
                guard loaded, let url else { continue }
                if !published {
                    // A foreground transition can arrive between demux and the
                    // first audio restart. Use demux dimensions until the VO exists.
                    let info = MovieMetadata.fromMPV(h, url: url, tracks: needsVideoRefresh ? tracks : nil)
                    guard info.duration.isFinite, info.duration > 0,
                          (info.width > 0 && info.height > 0) || background else {
                        send?(.failure("无法读取视频轨道或时长，请检查影片是否完整。"))
                        continue
                    }
                    published = true
                    send?(.ready(info, videoOnly: tracks?.videoOnly == true))
                }
                if needsVideoRefresh {
                    refreshVideo(on: h)
                } else if !background { send?(.firstFrame) }
                if didSeek {
                    var position = 0.0
                    if mpv_get_property(h, "time-pos", MPV_FORMAT_DOUBLE, &position) >= 0 {
                        send?(.clock(position))
                    }
                    finishSeek(true)
                }
            case MPV_EVENT_PROPERTY_CHANGE: property(event)
            case MPV_EVENT_END_FILE:
                guard let end = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee else { continue }
                if end.reason == MPV_END_FILE_REASON_ERROR {
                    finishSeek(false)
                    send?(.failure("影片读取或解码失败，请检查文件是否完整。"))
                } else if end.reason == MPV_END_FILE_REASON_EOF {
                    atEnd()
                }
            default: break
            }
        }
    }
}

@MainActor
final class MPVPlayer {
    let layer = MovieLayer()
    private let core = PlayerCore()
    private var pendingURL: URL?
    private var generation = 0
    private var closed = false
    private var clock: Double = 0
    private var values: [String: String] = [:]
    private(set) var rate: Float = 0
    private(set) var buffering = false
    private(set) var videoOnly = false
    var isMoving: Bool { rate > 0 && !buffering }
    var onReady: ((MovieMetadata) -> Void)?
    var onWaitingForVideo: ((Bool) -> Void)?
    var onRestoredVideo: ((MovieMetadata) -> Void)?
    var onFailure: ((String) -> Void)?
    var onEnd: (() -> Void)?
    var onClock: (() -> Void)?
    var onBuffering: (() -> Void)?
    var onFrame: (() -> Void)?
    private(set) var hasFrame = false

    init() {
        layer.framebufferOnly = false
        layer.backgroundColor = UIColor.black.cgColor
        layer.isOpaque = true
    }

    deinit { core.close() }

    func load(_ file: URL) {
        generation &+= 1
        pendingURL = file
        values.removeAll()
        rate = 0
        clock = 0
        buffering = false
        videoOnly = false
        hasFrame = false
        layoutReady()
    }

    func layoutReady() {
        guard !closed, let file = pendingURL, layer.superlayer != nil,
              layer.screenPixels.width > 1, layer.screenPixels.height > 1 else { return }
        pendingURL = nil
        let token = generation
        core.load(file, layer: layer) { [weak self] event in
            DispatchQueue.main.async {
                guard let self, token == self.generation, !self.closed else { return }
                switch event {
                case .ready(let metadata, let videoOnly):
                    self.videoOnly = videoOnly
                    self.onReady?(metadata)
                case .waitingForVideo(let waiting): self.onWaitingForVideo?(waiting)
                case .restoredVideo(let metadata): self.onRestoredVideo?(metadata)
                case .failure(let message): self.onFailure?(message)
                case .firstFrame: self.hasFrame = true; self.onFrame?()
                case .ended: self.onEnd?()
                case .clock(let time): self.clock = time; self.onClock?()
                case .buffering(let value): self.buffering = value; self.onBuffering?()
                }
            }
        }
    }

    func set(_ name: String, _ value: String) {
        values[name] = value
        core.set(name, value)
    }

    func string(_ name: String) -> String? { values[name] }

    func read(_ keys: [String]) async -> [String: String] {
        let token = generation
        let result = await core.read(keys)
        guard token == generation else { return [:] }
        values.merge(result) { _, next in next }
        return result
    }

    func command(_ args: [String]) {
        core.queue.async { [core] in _ = core.execute(args) }
    }

    func run(_ args: [String]) async -> Bool {
        await withCheckedContinuation { continuation in
            core.queue.async { [core] in continuation.resume(returning: core.execute(args)) }
        }
    }

    func currentTime() -> CMTime { CMTime(seconds: clock, preferredTimescale: 60_000) }

    func play(at speed: Double) {
        rate = Float(speed)
        set("speed", String(speed))
        set("pause", "no")
    }

    func pause() {
        rate = 0
        set("pause", "yes")
    }

    func seek(_ seconds: Double, preview: Bool) async -> Bool {
        await core.seek(seconds, preview: preview)
    }

    func capture(subtitles: Bool) async -> CGImage? {
        let token = generation
        let frame = await core.capture(subtitles: subtitles)
        return token == generation ? frame : nil
    }

    func setBackground(_ flag: Bool) { core.setBackground(flag) }

    func stop() {
        closed = true
        generation &+= 1
        pendingURL = nil
        core.close()
    }
}
