import Foundation

/// The displayed position may be ahead of mpv while a seek is in flight.
/// Only confirmed playback or a successful final user seek may replace a bookmark.
struct PlaybackProgress {
    enum Kind { case preview, manual, automatic }
    struct Seek {
        let seconds: Double
        let kind: Kind
    }
    enum Outcome { case superseded, preview, failed, success }

    var pending: Seek?
    private(set) var confirmed: Double?
    private var savedAt: Double?
    private var lastWrite: TimeInterval?

    // Background playback advances without publishing UI positions. During rapid
    // skips the seek destination is newer than the decoder's current time.
    static func transportTime(clock: Double, position: Double, duration: Double,
                              seeking: Bool, finished: Bool) -> Double {
        if finished { return duration }
        let seconds = seeking || !clock.isFinite ? position : clock
        return min(duration, max(0, seconds))
    }

    mutating func confirm(_ seconds: Double) {
        confirmed = seconds
    }

    mutating func resolve(_ job: Seek, completed: Bool) -> Outcome {
        guard pending == nil else { return .superseded }
        guard job.kind != .preview else { return .preview }
        guard completed else { return .failed }
        // Automatic resume and replay must wait for playback to advance.
        if job.kind == .manual { confirm(job.seconds) }
        if job.kind == .automatic { lastWrite = nil }
        return .success
    }

    // Coalesce ticks in memory, independent of speed. Explicit checkpoints
    // (pause, seek, background, handoff, close) always flush a changed position.
    mutating func checkpoint(periodic: Bool = false,
                             now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        guard let confirmed, savedAt != confirmed else { return nil }
        if periodic, let lastWrite, now - lastWrite < 15 { return nil }
        savedAt = confirmed
        lastWrite = now
        return confirmed
    }
}
