import CoreGraphics
import Foundation
import Libmpv

/// Read one frame on demand, never while indexing a folder. Only one probe
/// can exist at a time. The video and audio devices of the active player are
/// never involved, even if the user opens a movie while posters are loading.
enum MPVProbe {
    struct Result: Sendable {
        var metadata: MovieMetadata
        var poster: CGImage?
    }

    private static let queue = DispatchQueue(label: "Mio.media.probe", qos: .utility)

    private final class Ticket: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        var cancelled: Bool { lock.withLock { stopped } }
        func cancel() { lock.withLock { stopped = true } }
    }

    static func load(_ url: URL, poster: Bool) async -> Result? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        let ticket = Ticket()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    let result = autoreleasepool {
                        inspect(url, poster: poster, ticket: ticket)
                    }
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            ticket.cancel()
        }
    }

    private static func inspect(_ url: URL, poster: Bool, ticket: Ticket) -> Result? {
        guard !ticket.cancelled, let handle = mpv_create() else { return nil }
        defer { mpv_terminate_destroy(handle) }
        // A media file can be a disguised playlist. Fail closed on this
        // option instead of following a network or filesystem reference.
        guard mpv_set_option_string(handle, "access-references", "no") >= 0 else { return nil }
        for (name, value) in [
            ("config", "no"), ("load-scripts", "no"), ("ytdl", "no"),
            ("autoload-files", "no"), ("vo", "null"), ("ao", "null"),
            ("aid", "no"), ("sid", "no"), ("embeddedfonts", "no"),
            ("pause", "yes"), ("idle", "yes"), ("keep-open", "yes"),
            ("hwdec", "no"), ("vd-lavc-threads", "1"),
            ("cache", "no"), ("demuxer-readahead-secs", "0"),
            ("demuxer-max-bytes", "2097152"), ("demuxer-max-back-bytes", "0")
        ] {
            mpv_set_option_string(handle, name, value)
        }

        if poster {
            // Prefer a keyframe near the beginning. Do not seek deeply into a
            // provider-backed file or keep a full-size decoded image in cache.
            mpv_set_option_string(handle, "hr-seek", "no")
            mpv_set_option_string(handle, "start", "3")
            mpv_set_option_string(handle, "vf",
                "lavfi=[scale=w=512:h=360:force_original_aspect_ratio=decrease:force_divisible_by=2:flags=fast_bilinear]")
        }
        guard !ticket.cancelled, mpv_initialize(handle) >= 0 else { return nil }
        let loaded = "loadfile".withCString { command in
            url.path.withCString { path in
                var arguments: [UnsafePointer<CChar>?] = [command, path, nil]
                return mpv_command(handle, &arguments)
            }
        }
        guard loaded >= 0 else { return nil }
        let limit = ProcessInfo.processInfo.systemUptime + 5
        var partial: Result?
        while !ticket.cancelled, ProcessInfo.processInfo.systemUptime < limit {
            guard let event = mpv_wait_event(handle, 0.05) else { return partial }
            switch event.pointee.event_id {
            case MPV_EVENT_FILE_LOADED:
                partial = Result(metadata: .fromMPV(handle, url: url))
            case MPV_EVENT_PLAYBACK_RESTART:
                var result = Result(metadata: .fromMPV(handle, url: url))
                if poster, !ticket.cancelled, let frame = MPVImage.raw(handle) {
                    result.poster = thumbnail(frame)
                }
                return result
            case MPV_EVENT_END_FILE, MPV_EVENT_SHUTDOWN:
                return partial
            default: break
            }
        }
        return ticket.cancelled ? nil : partial
    }

    /// An unusual pixel aspect ratio or a missing scale filter can produce
    /// larger screenshots. Keep them within the normal poster budget too.
    private static func thumbnail(_ image: CGImage) -> CGImage? {
        let scale = min(512 / Double(image.width), 360 / Double(image.height))
        guard scale < 1 else { return image }
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        return context.makeImage()
    }
}
