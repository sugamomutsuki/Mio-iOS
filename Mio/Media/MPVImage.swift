import CoreGraphics
import Foundation
import Libmpv

/// Keep the libmpv result alive exactly as long as its pixels are needed.
/// In particular, avoid duplicating a full-resolution RGBA frame for every sample.
private final class MPVFrameStorage {
    var node = mpv_node()
    var valid = false

    deinit {
        if valid { mpv_free_node_contents(&node) }
    }

    func value(_ name: String, format: mpv_format) -> mpv_node? {
        guard node.format == MPV_FORMAT_NODE_MAP, let entries = node.u.list?.pointee,
              entries.num > 0, let keys = entries.keys, let values = entries.values else { return nil }
        for index in 0..<Int(entries.num) where values[index].format == format {
            if let key = keys[index], String(cString: key) == name { return values[index] }
        }
        return nil
    }
}

enum MPVImage {
    /// Call on the queue owning this handle. Both playback and poster generation
    /// use mpv's video resolution, independent of the on-screen view dimensions.
    static func raw(_ handle: OpaquePointer, subtitles: Bool = false) -> CGImage? {
        let storage = MPVFrameStorage()
        let result = "screenshot-raw".withCString { command in
            (subtitles ? "subtitles" : "video").withCString { mode in
                "rgba".withCString { format in
                    var args: [UnsafePointer<CChar>?] = [command, mode, format, nil]
                    return mpv_command_ret(handle, &args, &storage.node)
                }
            }
        }
        guard result >= 0 else { return nil }
        storage.valid = true
        guard let w = storage.value("w", format: MPV_FORMAT_INT64)?.u.int64,
              let h = storage.value("h", format: MPV_FORMAT_INT64)?.u.int64,
              let stride = storage.value("stride", format: MPV_FORMAT_INT64)?.u.int64,
              let buffer = storage.value("data", format: MPV_FORMAT_BYTE_ARRAY)?.u.ba?.pointee,
              let bytes = buffer.data, w > 0, h > 0, w <= 65536, h <= 65536,
              stride >= 4 * w, stride <= Int64(buffer.size) / h else { return nil }

        let owner = Unmanaged.passRetained(storage)
        guard let provider = CGDataProvider(dataInfo: owner.toOpaque(), data: bytes, size: buffer.size,
                                             releaseData: { info, _, _ in
            if let info { Unmanaged<MPVFrameStorage>.fromOpaque(info).release() }
        }) else {
            owner.release()
            return nil
        }
        return CGImage(width: Int(w), height: Int(h), bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: Int(stride), space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
