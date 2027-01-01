import CoreGraphics
import Foundation

@main
struct DisplayChecks {
    static func main() {
        let wide = CGSize(width: 1536, height: 706)
        let tall = CGSize(width: 706, height: 1536)
        let original = VideoGeometry.aspect(width: 1920, height: 1080, rotation: 0)!
        let rotated = VideoGeometry.aspect(width: 1920, height: 1080, rotation: -90)!
        precondition(rotated == 9.0 / 16)
        precondition(VideoGeometry.aspect(width: 720, height: 480, pixelAspect: 32.0 / 27, rotation: 0) == original)
        precondition(VideoGeometry.aspect(width: 0, height: 480, rotation: 0) == nil)
        precondition(VideoGeometry.drawable(aspect: original, screenPixels: tall) == CGSize(width: 1255, height: 706))
        // In the reported recording, the ambient strips were the right width
        // but the image started one strip too far to the right.
        let rect = VideoGeometry.fit(aspect: original, in: CGRect(origin: .zero, size: wide))
        precondition(abs(rect.minX - 140.44444) < 0.01 && rect.height == 706)
        let ratios: [CGFloat] = [original, rotated, 1.0, 2.39, 4.0 / 3]
        for aspect in ratios {
            let pixels = VideoGeometry.drawable(aspect: aspect, screenPixels: wide)
            precondition(pixels == VideoGeometry.drawable(aspect: aspect, screenPixels: tall))
            for size in [tall, wide, tall, wide] {
                let bounds = CGRect(origin: CGPoint(x: 0.5, y: 2), size: size)
                let picture = VideoGeometry.fit(aspect: aspect, in: bounds)
                precondition(abs(picture.midX - bounds.midX) < 0.001 && abs(picture.midY - bounds.midY) < 0.001)
                precondition(abs(picture.width / picture.height - aspect) < 0.001)
                precondition(picture.width == bounds.width || picture.height == bounds.height)
                precondition(picture.width <= pixels.width + 0.5 && picture.height <= pixels.height + 0.5)
            }
        }
        print("PASS • Fixed Metal backing, symmetric fit, portrait, rotation, anamorphic and mixed playlist sizes")
    }
}
