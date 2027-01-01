import AVFoundation
import CoreImage
import Metal
import SwiftUI
import UIKit

/// The foreground always uses the same mpv swapchain, including during seeks.
struct PlaybackSurface: UIViewRepresentable {
    let session: PlaybackSession
    let ambient: Bool
    @Binding var hasFrame: Bool

    func makeUIView(context: Context) -> MovieCanvas {
        let canvas = MovieCanvas(frame: .zero)
        canvas.onFirstFrame = { [binding = $hasFrame] in
            withAnimation(.easeOut(duration: 0.16)) { binding.wrappedValue = true }
        }
        canvas.configure(session: session, ambient: ambient)
        return canvas
    }

    func updateUIView(_ canvas: MovieCanvas, context: Context) {
        canvas.configure(session: session, ambient: ambient)
    }

    static func dismantleUIView(_ canvas: MovieCanvas, coordinator: ()) {
        canvas.onFirstFrame = nil
        canvas.configure(session: nil, ambient: false)
    }
}

final class MovieCanvas: UIView {
    private weak var session: PlaybackSession?
    private weak var video: MovieLayer?
    private var pictureSize: CGSize = .zero
    private var observedID: String?
    private var lastClock: Double?
    private var lastFrame: CFTimeInterval = 0
    private var sampling: Task<Void, Never>?
    private var sampleEpoch: UInt = 0
    private var samplingActive = false
    private var waitingForTexture = false
    var onFirstFrame: (() -> Void)?
    // Fade the two bars together, independently of their frequent color changes.
    private let ambientLayer = CALayer()
    private var pendingAmbientFade: CFTimeInterval?
    // Each bar samples its own strip of the same tiny, diffused color map.
    private let nearEdge = CALayer()
    private let farEdge = CALayer()
    private let falloff = CAGradientLayer()
    private var ambient = false
    private var active = UIApplication.shared.applicationState == .active

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        layer.addSublayer(ambientLayer)
        for edge in [nearEdge, farEdge] {
            edge.magnificationFilter = .linear
            ambientLayer.addSublayer(edge)
        }
        let outside = UIColor.black.withAlphaComponent(0.60).cgColor
        let inside = UIColor.black.withAlphaComponent(0.14).cgColor
        falloff.colors = [outside, inside, inside, outside]
        layer.addSublayer(falloff)
        for notification in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                             UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(activityChanged(_:)),
                                                   name: notification, object: nil)
        }
    }

    required init?(coder: NSCoder) { nil }

    func configure(session: PlaybackSession?, ambient enabled: Bool) {
        if self.session !== session {
            self.session?.player.onFrame = nil
            video?.removeFromSuperlayer()
            stopSampling()
            self.session = session
            observedID = nil
            video = session?.player.layer
            if let video { layer.addSublayer(video) }
            session?.player.onFrame = { [weak self] in self?.receivedFrame() }
        }
        guard let session else { return }
        let size = CGSize(width: CGFloat(session.metadata.width), height: CGFloat(session.metadata.height))
        if observedID != session.movie.id || pictureSize != size || ambient != enabled {
            let changed = observedID != session.movie.id
            if changed || !enabled { stopSampling() }
            observedID = session.movie.id
            pictureSize = size
            ambient = enabled
            if changed, enabled, active { pendingAmbientFade = session.opening.ambientFadeDuration }
            setNeedsLayout()
        }
        if session.player.hasFrame, onFirstFrame != nil {
            DispatchQueue.main.async { [weak self] in self?.receivedFrame() }
        }
        refreshVisibility()
        if samplingActive, session.player.rate > 0 { sampleIfNeeded() }
    }

    private func receivedFrame() {
        guard let session, session.player.hasFrame else { return }
        onFirstFrame?()
        onFirstFrame = nil
        setNeedsLayout()
        if samplingActive { sampleIfNeeded(force: true) }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setNeedsLayout()
        refreshVisibility()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let video else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.contentsScale = window?.screen.nativeScale ?? traitCollection.displayScale
        video.frame = pictureSize.width > 0 && pictureSize.height > 0 && !bounds.isEmpty
            ? AVMakeRect(aspectRatio: pictureSize, insideRect: bounds) : bounds
        video.drawableSize = CGSize(width: (video.bounds.width * video.contentsScale).rounded(),
                                    height: (video.bounds.height * video.contentsScale).rounded())
        layoutEdges(around: video.frame)
        CATransaction.commit()
        if window != nil { session?.player.layoutReady() }
        refreshVisibility()
    }

    private func layoutEdges(around picture: CGRect) {
        ambientLayer.frame = bounds
        let sides = bounds.width - picture.width > 1
        let length = sides ? bounds.width : bounds.height
        let space = sides ? bounds.width - picture.width : bounds.height - picture.height
        // Don't carry an unused entrance over to a later manual rotation.
        if space <= 1, !bounds.isEmpty, pictureSize.width > 0, pictureSize.height > 0 {
            pendingAmbientFade = nil
        }
        let depth = max(0, space * 0.5)
        let fraction = min(0.5, depth / max(1, length))
        falloff.frame = bounds
        falloff.startPoint = .zero
        falloff.endPoint = sides ? CGPoint(x: 1, y: 0) : CGPoint(x: 0, y: 1)
        falloff.locations = [0, NSNumber(value: Double(fraction)), NSNumber(value: Double(1 - fraction)), 1]

        // Mirror only the outer bands. The first few percent often contain encoded
        // black pixels. Taking samples slightly inboard preserves the scene colors.
        for edge in [nearEdge, farEdge] {
            let first = edge === nearEdge
            let start: CGFloat = first ? 0.05 : 0.79
            if sides {
                edge.bounds = CGRect(x: 0, y: 0, width: depth, height: bounds.height)
                edge.position = CGPoint(x: first ? bounds.minX + depth / 2 : bounds.maxX - depth / 2,
                                        y: bounds.midY)
                edge.contentsRect = CGRect(x: start, y: 0, width: 0.16, height: 1)
                edge.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
            } else {
                edge.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: depth)
                edge.position = CGPoint(x: bounds.midX,
                                        y: first ? bounds.minY + depth / 2 : bounds.maxY - depth / 2)
                edge.contentsRect = CGRect(x: 0, y: start, width: 1, height: 0.16)
                edge.setAffineTransform(CGAffineTransform(scaleX: 1, y: -1))
            }
        }
    }

    @objc private func activityChanged(_ notification: Notification) {
        active = notification.name == UIApplication.didBecomeActiveNotification
        if !active { pendingAmbientFade = nil }
        refreshVisibility()
    }

    private func refreshVisibility() {
        let visible: Bool
        if let video, ambient, active, window != nil, !bounds.isEmpty, session?.ready == true {
            visible = bounds.width - video.frame.width > 1 || bounds.height - video.frame.height > 1
        } else {
            visible = false
        }
        if visible && !samplingActive {
            samplingActive = true
            sampleIfNeeded(force: true)
        } else if !visible && samplingActive {
            suspendSampling()
        }
    }

    private func suspendSampling() {
        samplingActive = false
        sampleEpoch &+= 1
        video?.requestTexture(nil)
        waitingForTexture = false
        sampling?.cancel()
        sampling = nil
        lastClock = nil
        lastFrame = 0
    }

    private func stopSampling() {
        suspendSampling()
        pendingAmbientFade = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ambientLayer.removeAnimation(forKey: "ambientEntrance")
        for edge in [nearEdge, farEdge] {
            edge.removeAllAnimations()
            edge.contents = nil
        }
        CATransaction.commit()
    }

    // Consume at most one drawable at a time. The movie clock drives the
    // samples, so no timer runs while the app is paused or in the background.
    private func sampleIfNeeded(force: Bool = false) {
        guard let session, let video, session.player.hasFrame, samplingActive,
              sampling == nil, !waitingForTexture else { return }
        let now = CACurrentMediaTime()
        let interval = ProcessInfo.processInfo.isLowPowerModeEnabled ? 0.45 : 0.16
        let clock = session.player.currentTime().seconds
        guard force || (now - lastFrame >= interval && clock != lastClock) else { return }
        lastFrame = now
        lastClock = clock
        let epoch = sampleEpoch
        if session.player.rate == 0 || video.framebufferOnly {
            // A paused picture won't produce another drawable. Decode no new
            // frames, and throttle the fallback on drivers with private textures.
            let delay = session.player.rate == 0 ? 180 : 325
            sampling = Task { [weak self, weak player = session.player] in
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, epoch == self.sampleEpoch else { return }
                guard self.session?.scrubbing == false else { self.sampling = nil; return }
                let frame = await player?.capture(subtitles: false)
                guard !Task.isCancelled, epoch == self.sampleEpoch else { return }
                self.render(frame: frame, texture: nil, epoch: epoch, interval: interval)
            }
        } else {
            waitingForTexture = true
            video.requestTexture { [weak self] texture in
                DispatchQueue.main.async {
                    guard let self, self.sampleEpoch == epoch else { return }
                    self.waitingForTexture = false
                    self.render(frame: nil, texture: texture, epoch: epoch, interval: interval)
                }
            }
        }
    }

    private func render(frame: CGImage?, texture: MTLTexture?, epoch: UInt, interval: Double) {
        sampling = Task.detached(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            let image = autoreleasepool { AmbientImage.render(frame: frame, texture: texture) }
            await self?.displayAmbientImage(image, epoch: epoch, interval: interval)
        }
    }

    private func displayAmbientImage(_ image: CGImage?, epoch: UInt, interval: CFTimeInterval) {
        guard !Task.isCancelled, sampleEpoch == epoch else { return }
        sampling = nil
        guard let image, samplingActive else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Start on the first usable image. Later samples update color only.
        if let duration = pendingAmbientFade {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = duration
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ambientLayer.add(fade, forKey: "ambientEntrance")
        }
        for edge in [nearEdge, farEdge] {
            if pendingAmbientFade == nil {
                let transition = CATransition()
                transition.type = .fade
                transition.duration = max(0.18, interval)
                transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                edge.add(transition, forKey: "colorFade")
            }
            edge.contents = image
        }
        pendingAmbientFade = nil
        CATransaction.commit()
    }
}

private enum AmbientImage {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func render(frame original: CGImage?, texture: MTLTexture?) -> CGImage? {
        let frame: CIImage
        if let original {
            frame = CIImage(cgImage: original)
        } else if let texture, !texture.isFramebufferOnly,
                  let source = CIImage(mtlTexture: texture, options: nil) {
            frame = source.oriented(.downMirrored)
        } else { return nil }
        let source = frame.extent
        guard !source.isEmpty else { return nil }
        // Normalize by axis so the color regions stay distinct even for very
        // wide or tall videos. Blurring happens after scaling, independent of
        // the source resolution. A single texture survives screen rotation.
        let target = CGRect(x: 0, y: 0, width: 88, height: 88)
        let sx = target.width / source.width
        let sy = target.height / source.height
        let tiny = frame.transformed(by: CGAffineTransform(a: sx, b: 0, c: 0, d: sy,
            tx: -source.minX * sx, ty: -source.minY * sy))
        let light = tiny.clampedToExtent()
            .applyingGaussianBlur(sigma: 6.5)
            .cropped(to: target)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.55])
            .applyingFilter("CIExposureAdjust", parameters: ["inputEV": 0.20])
        return context.createCGImage(light, from: target)
    }
}
