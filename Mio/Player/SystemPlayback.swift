import AVFoundation
import Foundation
import NowPlaying
import Observation
import OSLog
import UIKit

/// One local media session follows the player across queue changes. The model
/// never retains the player, so closing the player also removes its controls.
@MainActor
final class SystemPlayback {
    private static let log = Logger(subsystem: "org.mioplayer.ios", category: "Playback")

    static func activateAudio(_ audio: AVAudioSession) -> Bool {
        do {
            if audio.category != .playback || audio.mode != .moviePlayback ||
                audio.categoryOptions.contains(.mixWithOthers) {
                try audio.setCategory(.playback, mode: .moviePlayback, options: [])
            }
            try audio.setActive(true)
            return true
        } catch {
            log.error("Audio activation failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    @MainActor @Observable
    fileprivate final class Model: MediaSessionRepresentable {
        let id: String
        var content: (any MediaContentRepresentable)?
        var playbackSnapshot: MediaPlaybackSnapshot?
        let commands: [MediaCommand]

        init(_ playback: PlaybackSession) {
            id = playback.id.uuidString
            commands = [
                .play { [weak playback] in playback?.play() },
                .pause { [weak playback] in playback?.pause() },
                .togglePlayPause { [weak playback] in playback?.toggle() },
                .skipBackward(preferredIntervals: [10]) { [weak playback] seconds in
                    playback?.skip(-seconds)
                },
                .skipForward(preferredIntervals: [10]) { [weak playback] seconds in
                    playback?.skip(seconds)
                },
                .seekToPosition { [weak playback] seconds in
                    playback?.seekFromSystem(to: seconds)
                }
            ]
        }
    }

    private let model: Model
    private let session: MediaSession<Model>
    private var activation: Task<Void, Never>?

    init(_ playback: PlaybackSession) {
        let model = Model(playback)
        self.model = model
        session = MediaSession(model)
    }

    deinit { activation?.cancel() }

    func load(_ movie: Movie, duration: TimeInterval?) {
        let key = movie.posterCacheKey
        model.content = MovieContent(id: key, title: movie.name, duration: duration.map { .finite($0) },
            artwork: Artwork(id: key) { size in
                let image = try await movie.posterArtwork(fitting: size)
                return try ArtworkRepresentation(cgImage: image)
            })
    }

    // A timestamp lets iOS advance the clock without publishing every video tick.
    func update(elapsed: TimeInterval, rate: Float, defaultRate: Float, buffering: Bool = false) {
        model.playbackSnapshot = MediaPlaybackSnapshot(
            state: buffering ? .buffering : (rate > 0 && rate.isFinite ? .playing(rate: rate) : .paused),
            defaultPlaybackRate: defaultRate.isFinite && defaultRate > 0 ? defaultRate : 1,
            elapsedTime: elapsed, timestamp: .now
        )
    }

    func cancelActivation() {
        activation?.cancel()
        activation = nil
    }

    func activate(foreground: Bool) {
        guard activation == nil, !session.isApplicationPrimary || (foreground && !session.isSystemPrimary) else { return }
        activation = Task { [weak self, weak session] in
            // A cancelled task can finish after its replacement has started.
            defer { if !Task.isCancelled { self?.activation = nil } }
            guard let session else { return }
            // AudioUnit may still be starting when we publish the first snapshot.
            // Give it one more chance without polling during playback.
            for attempt in 0...1 {
                if attempt > 0 {
                    try? await Task.sleep(for: .milliseconds(350))
                }
                guard !Task.isCancelled else { return }
                do {
                    if !session.isApplicationPrimary {
                        try await session.requestToBecomeApplicationPrimary()
                    }
                    guard !Task.isCancelled, foreground, UIApplication.shared.applicationState == .active,
                          !session.isSystemPrimary else { return }
                    try await session.requestToBecomeSystemPrimary()
                    if session.isSystemPrimary { return }
                } catch {
                    guard !Task.isCancelled else { return }
                    Self.log.error("Now Playing activation failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }
}
