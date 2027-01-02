import AVFoundation
import Foundation
import Libmpv

/// One time base for the transport, library and metadata panel. Retain a
/// nonzero countdown until the actual end, including a fractional last frame.
struct MovieClock {
    let seconds: Int
    let elapsedSeconds: Int
    let remainingSeconds: Int

    static func durationSeconds(_ duration: Double) -> Int {
        guard duration.isFinite, duration > 0, duration < Double(Int32.max) else { return 0 }
        return max(1, Int(duration.rounded()))
    }

    init(duration: Double, position: Double = 0) {
        let total = Self.durationSeconds(duration)
        let current = position.isFinite ? max(0, position) : 0
        let done = total == 0 || current >= duration
        seconds = total
        elapsedSeconds = done ? total : Int(current)
        remainingSeconds = done ? 0 : max(1, total - elapsedSeconds)
    }

    var total: String { Self.format(seconds) }
    var elapsed: String { Self.format(elapsedSeconds, hours: seconds >= 3600) }
    var remaining: String { Self.format(remainingSeconds, hours: seconds >= 3600) }

    static func format(_ value: Int, hours: Bool = false) -> String {
        let tail = String(format: "%02d:%02d", value / 60 % 60, value % 60)
        return hours || value >= 3600 ? "\(value / 3600):" + tail : tail
    }
}

/// Retain value data only. The player can release its previous item between videos.
struct MovieMetadata: Sendable {
    var width = 0
    var height = 0
    var duration: Double = 0
    var frameRate: Double = 0
    var fileSize: Int64?
    var container = "—"
    var videoCodec = "—"
    var audioCodec = "—"
    var videoBitRate: Double = 0
    var dynamicRange = "—"

    // Keep coded dimensions for the information panel, display dimensions
    // for the Metal layer (including rotation and non-square pixels).
    private(set) var displayAspect: CGFloat?
    var isLandscape: Bool { displayAspect.map { $0 > 1 } ?? (width > height) }

    var rows: [(label: String, value: String)] {
        let size = fileSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let fps = frameRate.formatted(.number.precision(.fractionLength(0...3)))
        let units = videoBitRate >= 1_000_000 ? "Mbps" : "Kbps"
        let rate = videoBitRate / (videoBitRate >= 1_000_000 ? 1_000_000 : 1_000)
        let value = rate.formatted(.number.precision(.fractionLength(0...2)))
        return [
            ("分辨率", width > 0 && height > 0 ? "\(width) × \(height)" : "—"),
            ("帧率", frameRate > 0 ? "\(fps) fps" : "—"),
            ("文件大小", size ?? "—"),
            ("时长", timeDisplay),
            ("文件格式", container),
            ("视频编码", videoCodec),
            ("音频编码", audioCodec),
            ("视频码率", videoBitRate > 0 ? "\(value) \(units)" : "—"),
            ("动态范围", dynamicRange)
        ]
    }

    private var timeDisplay: String {
        let clock = MovieClock(duration: duration)
        return clock.seconds > 0 ? clock.total : "—"
    }

    static func load(url: URL) async -> MovieMetadata {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var result = MovieMetadata()
        if !url.pathExtension.isEmpty { result.container = url.pathExtension.uppercased() }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            result.fileSize = Int64(size)
        }
        if prefersSystemProbe(url) {
            result = await readAsset(url, initial: result)
            if result.width > 0, result.height > 0, result.duration > 0 { return result }
        }
        if !Task.isCancelled, let probe = await MPVProbe.load(url, poster: false) {
            return probe.metadata
        }
        return result
    }

    static func prefersSystemProbe(_ url: URL) -> Bool {
        ["mp4", "m4v", "mov", "3gp", "3g2"].contains(url.pathExtension.lowercased())
    }

    struct Tracks {
        var videoIndex: Int?
        var aspect: CGFloat?
        var hasAudio = false
        var videoOnly: Bool { videoIndex != nil && !hasAudio }
    }

    /// Keep the demuxed video even when background playback disables selection.
    /// Scan past the default video to find audio streams later in the container.
    static func preloadedTracks(_ handle: OpaquePointer) -> Tracks? {
        var node = mpv_node()
        guard mpv_get_property(handle, "track-list", MPV_FORMAT_NODE, &node) >= 0 else { return nil }
        defer { mpv_free_node_contents(&node) }
        guard node.format == MPV_FORMAT_NODE_ARRAY, let list = node.u.list?.pointee,
              let tracks = list.values else { return nil }
        var result = Tracks()
        var hasDefault = false
        for index in 0..<Int(list.num) {
            let track = tracks[index]
            guard track.format == MPV_FORMAT_NODE_MAP, let map = track.u.list?.pointee,
                  let keys = map.keys, let values = map.values else { continue }
            func field(_ name: String, _ type: mpv_format) -> mpv_node? {
                for i in 0..<Int(map.num) where values[i].format == type {
                    if let key = keys[i], String(cString: key) == name { return values[i] }
                }
                return nil
            }
            guard let raw = field("type", MPV_FORMAT_STRING)?.u.string else { continue }
            let type = String(cString: raw)
            if type == "audio" { result.hasAudio = true }
            guard type == "video", field("albumart", MPV_FORMAT_FLAG)?.u.flag != 1 else { continue }
            let preferred = field("default", MPV_FORMAT_FLAG)?.u.flag == 1
            guard result.videoIndex == nil || (preferred && !hasDefault) else { continue }
            result.videoIndex = index
            hasDefault = preferred
            func integer(_ key: String) -> Int64 { field(key, MPV_FORMAT_INT64)?.u.int64 ?? 0 }
            let width = integer("demux-crop-w"), height = integer("demux-crop-h")
            let par = field("demux-par", MPV_FORMAT_DOUBLE)?.u.double_ ?? 1
            result.aspect = VideoGeometry.aspect(
                width: Double(width > 0 ? width : integer("demux-w")),
                height: Double(height > 0 ? height : integer("demux-h")),
                pixelAspect: par, rotation: Int(integer("demux-rotation"))
            )
        }
        return result
    }

    /// Call on the handle's owning queue once the file is loaded or the
    /// video decoder is configured. A demuxed size may precede the first frame.
    static func fromMPV(_ handle: OpaquePointer, url: URL, tracks: Tracks? = nil) -> MovieMetadata {
        func value(_ key: String) -> String? {
            guard let raw = mpv_get_property_string(handle, key) else { return nil }
            defer { mpv_free(raw) }
            let string = String(cString: raw)
            return string.isEmpty ? nil : string
        }
        func number(_ key: String) -> Double? {
            var result = 0.0
            guard mpv_get_property(handle, key, MPV_FORMAT_DOUBLE, &result) >= 0,
                  result.isFinite, result > 0 else { return nil }
            return result
        }
        func integer(_ key: String) -> Int? {
            var result: Int64 = 0
            guard mpv_get_property(handle, key, MPV_FORMAT_INT64, &result) >= 0 else { return nil }
            return Int(exactly: result)
        }

        var info = MovieMetadata()
        if !url.pathExtension.isEmpty { info.container = url.pathExtension.uppercased() }
        if let bytes = integer("file-size"), bytes >= 0 { info.fileSize = Int64(bytes) }
        info.duration = number("duration") ?? 0
        let video = tracks?.videoIndex.map { "track-list/\($0)/" } ?? "current-tracks/video/"
        let width = integer("video-params/w") ?? integer(video + "demux-w") ?? 0
        let height = integer("video-params/h") ?? integer(video + "demux-h") ?? 0
        let rotation = integer("video-params/rotate") ?? integer(video + "demux-rotation") ?? 0
        let swapped = abs(rotation % 180) == 90
        info.width = swapped ? height : width
        info.height = swapped ? width : height
        info.displayAspect = tracks?.aspect ?? VideoGeometry.aspect(
            width: number("video-params/dw") ?? Double(width),
            height: number("video-params/dh") ?? Double(height), rotation: rotation)
        info.frameRate = number("container-fps") ?? number(video + "demux-fps") ?? 0
        info.videoBitRate = number(video + "demux-bitrate") ?? number("video-bitrate") ?? 0
        info.videoCodec = codecLabel(value(video + "codec"))

        var audio = value("current-tracks/audio/codec")
        // Headless probes never open an audio device or select an audio track.
        if audio == nil, let count = integer("track-list/count"), count > 0 {
            for i in 0..<min(count, 256) where value("track-list/\(i)/type") == "audio" {
                audio = value("track-list/\(i)/codec") ?? "—"
                break
            }
        }
        info.audioCodec = audio == nil ? "无音轨" : codecLabel(audio)
        if integer(video + "dolby-vision-profile") != nil {
            info.dynamicRange = "Dolby Vision"
        } else if let gamma = value("video-params/gamma") {
            switch gamma.lowercased() {
            case "hlg": info.dynamicRange = "HLG"
            case "pq", "st2084", "smpte2084":
                info.dynamicRange = value("video-params/primaries") == "bt.2020" ? "HDR10 (PQ)" : "HDR (PQ)"
            case "auto", "unknown": break
            default: info.dynamicRange = "SDR"
            }
        }
        return info
    }

    private static func codecLabel(_ codec: String?) -> String {
        guard let codec else { return "—" }
        switch codec.lowercased() {
        case "h264", "avc": return "H.264"
        case "hevc", "h265": return "HEVC"
        case "eac3": return "E-AC-3"
        case "ac3": return "AC-3"
        case "prores": return "ProRes"
        case "opus": return "Opus"
        case "mpeg4": return "MPEG-4"
        case "mpeg2video": return "MPEG-2"
        case "truehd": return "TrueHD"
        case let value where value.hasPrefix("pcm_"): return "PCM"
        default: return codec.uppercased()
        }
    }

    private static func readAsset(_ url: URL, initial: MovieMetadata) async -> MovieMetadata {
        var result = initial
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration), duration.isNumeric {
            result.duration = max(0, duration.seconds)
        }
        guard !Task.isCancelled,
              let track = (try? await asset.loadTracks(withMediaType: .video))?.first else { return result }
        let format = (try? await track.load(.formatDescriptions))?.first
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        var size = (try? await track.load(.naturalSize)) ?? .zero
        if let format {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            if dimensions.width > 0 && dimensions.height > 0 {
                size = CGSize(width: CGFloat(dimensions.width), height: CGFloat(dimensions.height))
            }
            result.videoCodec = codecName(format)
        }
        // Phone recordings can store portrait footage in a landscape video track.
        let rotated = CGRect(origin: .zero, size: size).applying(transform).standardized
        if let width = Int(exactly: rotated.width.rounded()),
           let height = Int(exactly: rotated.height.rounded()) {
            result.width = width
            result.height = height
        }
        if let fps = try? await track.load(.nominalFrameRate), fps.isFinite {
            result.frameRate = Double(fps)
        }
        if let rate = try? await track.load(.estimatedDataRate), rate.isFinite {
            result.videoBitRate = Double(rate)
        }
        let flags = (try? await track.load(.mediaCharacteristics)) ?? []
        result.dynamicRange = rangeName(format, hdr: flags.contains(.containsHDRVideo))

        guard !Task.isCancelled else { return result }
        if let audioTracks = try? await asset.loadTracks(withMediaType: .audio) {
            if let audio = audioTracks.first {
                if let description = (try? await audio.load(.formatDescriptions))?.first {
                    result.audioCodec = codecName(description)
                }
            } else {
                result.audioCodec = "无音轨"
            }
        }
        return result
    }

    private static func fourCC(_ format: CMFormatDescription) -> String {
        let code = CMFormatDescriptionGetMediaSubType(format).bigEndian
        return withUnsafeBytes(of: code) { bytes in
            guard bytes.allSatisfy({ (32...126).contains($0) }) else { return "—" }
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
    }

    private static func codecName(_ format: CMFormatDescription) -> String {
        let name = fourCC(format)
        switch name {
        case "avc1", "avc3", "dva1", "dvav": return "H.264"
        case "hvc1", "hev1", "dvh1", "dvhe", "hvc2", "lhv1": return "HEVC"
        case "av01", "dav1": return "AV1"
        case "mp4v": return "MPEG-4"
        case "vp09": return "VP9"
        case "apco", "apcs", "apcn", "apch", "ap4h", "ap4x": return "ProRes"
        case "aac", "mp4a", "aach", "aacp", "aacl", "aace": return "AAC"
        case "ac-3": return "AC-3"
        case "ec-3": return "E-AC-3"
        case ".mp3": return "MP3"
        case "lpcm": return "PCM"
        case "opus": return "Opus"
        default: return name.isEmpty ? "—" : name.uppercased()
        }
    }

    private static func rangeName(_ format: CMFormatDescription?, hdr: Bool) -> String {
        guard let format else { return hdr ? "HDR" : "—" }
        // A Dolby Vision base layer may itself be HLG or PQ. Check its config first.
        let atoms = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) as? [String: Any]
        if ["dvh1", "dvhe", "dva1", "dvav", "dav1"].contains(fourCC(format))
            || ["dvcC", "dvvC", "dvwC"].contains(where: { atoms?[$0] != nil }) {
            return "Dolby Vision"
        }
        let transfer = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_TransferFunction
        ) as? String
        if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) { return "HLG" }
        if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) {
            let primaries = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries
            ) as? String
            return primaries == (kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String)
                ? "HDR10 (PQ)" : "HDR (PQ)"
        }
        return hdr ? "HDR" : "SDR"
    }
}
