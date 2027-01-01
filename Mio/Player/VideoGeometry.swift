import CoreGraphics
import Foundation

/// A movie has one display aspect even when the phone turns. Keep backing
/// dimensions independent of portrait/landscape and animate just the placement.
enum VideoGeometry {
    static func aspect(width: Double, height: Double, pixelAspect: Double = 1, rotation: Int) -> CGFloat? {
        guard width > 0, height > 0 else { return nil }
        let ratio = width / height * (pixelAspect > 0 ? pixelAspect : 1)
        guard ratio.isFinite, ratio > 0 else { return nil }
        return CGFloat(abs(rotation % 180) == 90 ? 1 / ratio : ratio)
    }

    static func fit(aspect: CGFloat, in rect: CGRect) -> CGRect {
        guard !rect.isEmpty, aspect > 0, aspect.isFinite else { return rect }
        let width = min(rect.width, rect.height * aspect)
        let height = min(rect.height, rect.width / aspect)
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }

    /// Pick the largest actual on-screen size of this movie in either
    /// orientation. Do not let a transient, pre-rotation canvas determine it.
    static func drawable(aspect: CGFloat, screenPixels: CGSize) -> CGSize {
        let long = max(screenPixels.width, screenPixels.height)
        let short = min(screenPixels.width, screenPixels.height)
        let screen = aspect >= 1 ? CGSize(width: long, height: short) : CGSize(width: short, height: long)
        let fitted = fit(aspect: aspect, in: CGRect(origin: .zero, size: screen))
        return CGSize(width: max(2, fitted.width.rounded()), height: max(2, fitted.height.rounded()))
    }
}
