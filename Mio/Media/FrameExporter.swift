import AVFoundation
import Photos
import UIKit
import UniformTypeIdentifiers

@MainActor
enum FrameExporter {
    private enum Failure: LocalizedError {
        case unavailable, denied, restricted, encoding, save

        var errorDescription: String? {
            switch self {
            case .unavailable: return "无法提取当前帧，请确认视频可读取。"
            case .denied: return "请在「设置」中允许 Mio 将照片添加到相册。"
            case .restricted: return "此设备已限制向相册添加照片。"
            case .encoding: return "无法生成原分辨率 PNG。"
            case .save: return "保存到相册失败，请检查剩余空间和照片权限。"
            }
        }
    }

    static func savePNG(_ image: CGImage?) async throws {
        guard let image else { throw Failure.unavailable }
        // Acquire pixels before the permission dialogue, then encode off the UI thread.
        var permission = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if permission == .notDetermined {
            permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        switch permission {
        case .authorized, .limited: break
        case .restricted: throw Failure.restricted
        default: throw Failure.denied
        }
        let encoded = await Task.detached(priority: .userInitiated) {
            autoreleasepool { UIImage(cgImage: image).pngData() }
        }.value
        guard let data = encoded else { throw Failure.encoding }
        try Task.checkCancellation()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = UTType.png.identifier
                options.originalFilename = "Mio-\(UUID().uuidString.prefix(12)).png"
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
            }
        } catch {
            throw Failure.save
        }
    }
}
