import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Bridges SwiftUI toolbar buttons to the UIKit remote view.
@MainActor
final class RemoteController: ObservableObject {
    weak var view: RemoteScreenUIView?
    @Published var keyboardShown = false
    @Published var fps = 0
    @Published var trackpadMode = false
    @Published var hasFrame = false

    func toggleKeyboard() { view?.toggleKeyboard() }
    func resetZoom() { view?.resetZoom() }
}

struct RemoteScreenView: UIViewRepresentable {
    let target: TargetInfo
    let connection: HostConnection
    @ObservedObject var controller: RemoteController

    func makeUIView(context: Context) -> RemoteScreenUIView {
        let v = RemoteScreenUIView(target: target, connection: connection, controller: controller)
        controller.view = v
        return v
    }

    func updateUIView(_ v: RemoteScreenUIView, context: Context) {
        v.target = target
        v.trackpadMode = controller.trackpadMode
        v.setNeedsLayout()
    }

    static func dismantleUIView(_ v: RemoteScreenUIView, coordinator: ()) {
        v.detach()
    }
}

final class RemoteScreenUIView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var target: TargetInfo
    private weak var connection: HostConnection?
    private weak var controller: RemoteController?
    var trackpadMode = false

    private let scroll = UIScrollView()
    /// The remote screen: what gets zoomed and what the fingers act on. Holds the video and, above
    /// it, the still picture shown until video arrives (or instead of it, for hosts without video).
    private let content = UIView()
    private let imageView = UIImageView()
    private let video = VideoStream()
    private var videoActive = false
    private let keyField = KeyCaptureField()
    private var imageSize: CGSize = .zero
    private var frameCount = 0
    private var fpsTimer: Timer?

    // gesture state
    private var panStart: CGPoint = .zero
    private var panStartTime = Date()
    private var lastPan: CGPoint = .zero
    private var lastMoveSent = Date.distantPast
    private var lastScroll: CGPoint = .zero
    private var lastLongPress: CGPoint = .zero
    private var longStart: CGPoint = .zero
    private var longDragging = false
    // Mac scrolling (one finger in direct mode, two fingers everywhere) with momentum.
    private var scrollAnchor: CGPoint?          // normalized point the scroll is aimed at
    private var pendingScroll: CGPoint = .zero  // remote points not yet sent
    private var lastScrollSent = Date.distantPast
    private var momentumV: CGPoint = .zero      // remote points / second
    private var momentumLink: CADisplayLink?
    private var pendingText = ""
    private var textFlush: DispatchWorkItem?

    init(target: TargetInfo, connection: HostConnection, controller: RemoteController) {
        self.target = target
        self.connection = connection
        self.controller = controller
        super.init(frame: .zero)
        backgroundColor = .black

        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 5
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.panGestureRecognizer.isEnabled = false // pinch moves the zoomed view; fingers drive the remote
        scroll.bouncesZoom = true
        addSubview(scroll)

        content.layer.cornerRadius = target.isMac ? 6 : 18
        content.layer.cornerCurve = .continuous
        content.clipsToBounds = true
        scroll.addSubview(content)
        for v in [video.view, imageView] as [UIView] {
            v.frame = content.bounds
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            content.addSubview(v)
        }
        imageView.contentMode = .scaleToFill
        imageView.layer.minificationFilter = .trilinear

        keyField.alpha = 0.02
        keyField.frame = CGRect(x: -100, y: 0, width: 10, height: 10)
        keyField.isMac = target.isMac
        keyField.onText = { [weak self] s in self?.sendText(s) }
        keyField.onKey = { [weak self] key, mods in self?.sendKey(key, mods) }
        keyField.onVisibility = { [weak self] shown in self?.controller?.keyboardShown = shown }
        addSubview(keyField)

        installGestures()

        connection.setLiveHandler(target.id) { [weak self] img, live in self?.show(img, live: live) }
        if let t = connection.thumbs[target.id] { show(t, live: false) }
        video.onKeyFrame = { [weak self] size in self?.videoStarted(size) }
        connection.setVideo(target.id, video)
        fpsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                let shown = self.frameCount + self.video.takeFrameCount()
                self.frameCount = 0
                if self.controller?.fps != shown { self.controller?.fps = shown }
                if shown > 0, self.videoActive, self.controller?.hasFrame == false { self.controller?.hasFrame = true }
            }
        }
        // The video decoder is shut down while the app is in the background.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.video.reset()
        }
    }

    private var foregroundObserver: NSObjectProtocol?

    required init?(coder: NSCoder) { fatalError() }

    func detach() {
        stopMomentum()
        fpsTimer?.invalidate()
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        foregroundObserver = nil
        connection?.setLiveHandler(target.id, nil)
        connection?.setVideo(target.id, nil)
    }

    /// A JPEG: part of a live stream (`live`), or a still to look at until the video starts.
    private func show(_ img: UIImage, live: Bool) {
        if videoActive {
            // Video is running; stills are only for the device list. A live JPEG means the host
            // had to give up on video — switch back to pictures.
            guard live else { return }
            videoActive = false
        }
        imageView.isHidden = false
        imageView.image = img
        if live {
            frameCount += 1
            // Only a live frame proves the picture is current; a cached thumbnail may be stale.
            if controller?.hasFrame == false { controller?.hasFrame = true }
        }
        setPictureSize(img.size)
    }

    private func videoStarted(_ size: CGSize) {
        setPictureSize(size)
        if controller?.hasFrame == false { controller?.hasFrame = true }
        guard !videoActive else { return }
        videoActive = true
        // Give the first frame a moment to reach the screen before uncovering it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.videoActive else { return }
            self.imageView.isHidden = true
            self.imageView.image = nil
        }
    }

    private func setPictureSize(_ size: CGSize) {
        guard size != imageSize, size.width > 0, size.height > 0 else { return }
        // Compare shapes, not pixels: the still and the video differ in resolution.
        let changed = imageSize.width <= 0 || abs(size.width / size.height - imageSize.width / imageSize.height) > 0.01
        imageSize = size
        if changed { setNeedsLayout() }
    }

    // MARK: layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let zoom = scroll.zoomScale
        scroll.frame = bounds
        let aspect: CGFloat = imageSize.width > 0 ? imageSize.width / imageSize.height : target.aspect
        let inset = safeAreaInsets
        let avail = bounds.inset(by: UIEdgeInsets(top: inset.top + 52, left: inset.left + 8, bottom: inset.bottom + 70, right: inset.right + 8))
        var w = avail.width, h = w / aspect
        if h > avail.height { h = avail.height; w = h * aspect }
        if zoom == 1 {
            content.frame = CGRect(x: avail.midX - w / 2, y: avail.midY - h / 2, width: w, height: h)
            scroll.contentSize = bounds.size
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        // Keep the picture centered while it is smaller than the viewport.
        let b = scrollView.bounds.size
        let f = content.frame
        if f.width < b.width { content.center.x = b.width / 2 }
        if f.height < b.height { content.center.y = b.height / 2 }
    }

    func resetZoom() {
        scroll.setZoomScale(1, animated: true)
        setNeedsLayout()
    }

    // MARK: gestures

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        let twoTap = UITapGestureRecognizer(target: self, action: #selector(onTwoFingerTap(_:)))
        twoTap.numberOfTouchesRequired = 2
        let long = UILongPressGestureRecognizer(target: self, action: #selector(onLongPress(_:)))
        long.minimumPressDuration = 0.45
        long.allowableMovement = 12
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.maximumNumberOfTouches = 1
        let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(onScrollPan(_:)))
        scrollPan.minimumNumberOfTouches = 2
        scrollPan.maximumNumberOfTouches = 2
        scrollPan.delegate = self
        // Two fingers, twice: back to the unzoomed view.
        let resetTap = UITapGestureRecognizer(target: self, action: #selector(onResetTap))
        resetTap.numberOfTouchesRequired = 2
        resetTap.numberOfTapsRequired = 2
        twoTap.require(toFail: resetTap)
        for g in [tap, twoTap, long, pan, scrollPan, resetTap] { content.addGestureRecognizer(g) }
        tap.require(toFail: long)
        if target.isAndroid {
            // Android takes the finger as it moves, so taps, holds, drags and flicks are all the
            // phone's own gestures — nothing to recognise here.
            for g in [tap, long, pan] { g.isEnabled = false }
            let touch = TouchForwarder()
            touch.onTouch = { [weak self] phase, p in self?.forwardTouch(phase, p) }
            content.addGestureRecognizer(touch)
        }
    }

    private var touchDownAt: (CGPoint, Date)?

    private func forwardTouch(_ phase: String, _ p: CGPoint) {
        let n = norm(p)
        switch phase {
        case "down":
            touchDownAt = (p, Date())
        case "move":
            // Fingers report faster than the phone can use; ~120 a second is plenty.
            guard Date().timeIntervalSince(lastMoveSent) > 1.0 / 125 else { return }
            lastMoveSent = Date()
        case "up":
            if let (start, at) = touchDownAt, hypot(p.x - start.x, p.y - start.y) < 10, Date().timeIntervalSince(at) < 0.4 {
                UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
                ripple(at: p)
            }
            touchDownAt = nil
        default:
            touchDownAt = nil
        }
        send(["k": "touch", "a": phase, "x": n.x, "y": n.y])
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other == scroll.pinchGestureRecognizer
    }

    private func norm(_ p: CGPoint) -> CGPoint {
        let b = content.bounds
        return CGPoint(x: min(max(p.x / b.width, 0), 1), y: min(max(p.y / b.height, 0), 1))
    }

    /// Remote points per on-screen point (for relative motion).
    private var remoteScale: CGFloat {
        let w = content.bounds.width
        return w > 0 ? CGFloat(target.width) / w : 1
    }

    private func send(_ e: [String: Any]) {
        connection?.input(target.id, e)
    }

    private func ripple(at p: CGPoint, color: UIColor = .white) {
        let size: CGFloat = 34
        let v = UIView(frame: CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size))
        v.layer.cornerRadius = size / 2
        v.layer.borderWidth = 2
        v.layer.borderColor = color.withAlphaComponent(0.9).cgColor
        v.backgroundColor = color.withAlphaComponent(0.18)
        v.isUserInteractionEnabled = false
        let local = content.convert(p, to: self)
        v.center = local
        addSubview(v)
        UIView.animate(withDuration: 0.35, animations: {
            v.transform = CGAffineTransform(scaleX: 1.5, y: 1.5); v.alpha = 0
        }, completion: { _ in v.removeFromSuperview() })
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        stopMomentum()
        let p = g.location(in: content)
        let n = norm(p)
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
        if target.isMac && trackpadMode {
            send(["k": "click"])
        } else {
            send(["k": "tap", "x": n.x, "y": n.y])
            ripple(at: p)
        }
    }

    @objc private func onTwoFingerTap(_ g: UITapGestureRecognizer) {
        guard target.isMac else { return }
        let p = g.location(in: content)
        let n = norm(p)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if trackpadMode { send(["k": "click", "button": "right"]) }
        else { send(["k": "tap", "x": n.x, "y": n.y, "button": "right"]); ripple(at: p, color: .systemPurple) }
    }

    @objc private func onResetTap() { resetZoom() }

    @objc private func onLongPress(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: content)
        let n = norm(p)
        if target.isMac {
            if trackpadMode {
                // Long-press then move = drag with the button held.
                switch g.state {
                case .began:
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    lastLongPress = p
                    send(["k": "pressAtCursor"])
                case .changed:
                    let s = remoteScale * 1.6
                    send(["k": "moveBy", "dx": (p.x - lastLongPress.x) * s, "dy": (p.y - lastLongPress.y) * s])
                    lastLongPress = p
                case .ended, .cancelled:
                    send(["k": "releaseAtCursor"])
                default: break
                }
            } else {
                // Direct mode: press and hold, then move = drag with the left button (select text,
                // move windows); press and hold, then lift without moving = right-click.
                switch g.state {
                case .began:
                    stopMomentum()
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    longStart = p
                    longDragging = false
                    ripple(at: p, color: .systemBlue)
                case .changed:
                    if !longDragging, hypot(p.x - longStart.x, p.y - longStart.y) > 6 {
                        longDragging = true
                        let s = norm(longStart)
                        send(["k": "down", "x": s.x, "y": s.y])
                    }
                    if longDragging, Date().timeIntervalSince(lastMoveSent) > 1.0 / 60 {
                        lastMoveSent = Date()
                        send(["k": "move", "x": n.x, "y": n.y])
                    }
                case .ended, .cancelled, .failed:
                    if longDragging {
                        send(["k": "up", "x": n.x, "y": n.y])
                    } else if g.state == .ended {
                        let s = norm(longStart)
                        send(["k": "tap", "x": s.x, "y": s.y, "button": "right"])
                        ripple(at: longStart, color: .systemPurple)
                    }
                    longDragging = false
                default: break
                }
            }
        } else if g.state == .began {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            send(["k": "longpress", "x": n.x, "y": n.y, "dur": 1.0])
            ripple(at: p, color: .systemPurple)
        }
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: content)
        if target.isMac {
            if trackpadMode {
                if g.state == .began { lastPan = p; return }
                let s = remoteScale * 1.6
                send(["k": "moveBy", "dx": (p.x - lastPan.x) * s, "dy": (p.y - lastPan.y) * s])
                lastPan = p
                return
            }
            // Direct mode: one finger scrolls, like on a phone (hold first to drag instead).
            handleScroll(g, anchored: true)
        } else {
            switch g.state {
            case .began:
                let t = g.translation(in: content)
                panStart = CGPoint(x: p.x - t.x, y: p.y - t.y)
                panStartTime = Date().addingTimeInterval(-0.05)
            case .ended:
                let a = norm(panStart), b = norm(p)
                let ms = Int(min(max(Date().timeIntervalSince(panStartTime) * 1000, 60), 1500))
                send(["k": "swipe", "x1": a.x, "y1": a.y, "x2": b.x, "y2": b.y, "ms": ms])
                drawTrail(from: panStart, to: p)
            default: break
            }
        }
    }

    private func drawTrail(from a: CGPoint, to b: CGPoint) {
        let path = UIBezierPath()
        path.move(to: content.convert(a, to: self))
        path.addLine(to: content.convert(b, to: self))
        let layer = CAShapeLayer()
        layer.path = path.cgPath
        layer.strokeColor = UIColor.white.withAlphaComponent(0.7).cgColor
        layer.lineWidth = 5
        layer.lineCap = .round
        self.layer.addSublayer(layer)
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1; anim.toValue = 0; anim.duration = 0.4
        layer.opacity = 0
        layer.add(anim, forKey: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { layer.removeFromSuperlayer() }
    }

    @objc private func onScrollPan(_ g: UIPanGestureRecognizer) {
        guard target.isMac else { return }
        handleScroll(g, anchored: !trackpadMode)
    }

    /// Content follows the finger 1:1 (natural scrolling); a flick keeps gliding.
    private func handleScroll(_ g: UIPanGestureRecognizer, anchored: Bool) {
        let t = g.translation(in: content)
        let s = remoteScale
        switch g.state {
        case .began:
            stopMomentum()
            lastScroll = t
            pendingScroll = .zero
            if anchored {
                let p = g.location(in: content)
                scrollAnchor = norm(CGPoint(x: p.x - t.x, y: p.y - t.y))
            } else {
                scrollAnchor = nil
            }
        case .changed:
            pendingScroll.x += (t.x - lastScroll.x) * s
            pendingScroll.y += (t.y - lastScroll.y) * s
            lastScroll = t
            if Date().timeIntervalSince(lastScrollSent) > 1.0 / 60 { flushScroll() }
        case .ended:
            flushScroll()
            let v = g.velocity(in: content)
            startMomentum(CGPoint(x: v.x * s, y: v.y * s))
        case .cancelled, .failed:
            flushScroll()
        default: break
        }
    }

    private func flushScroll() {
        let dx = pendingScroll.x.rounded(), dy = pendingScroll.y.rounded()
        guard dx != 0 || dy != 0 else { return }
        pendingScroll.x -= dx
        pendingScroll.y -= dy
        lastScrollSent = Date()
        var e: [String: Any] = ["k": "scroll", "dx": dx, "dy": dy]
        if let a = scrollAnchor { e["x"] = a.x; e["y"] = a.y }
        send(e)
    }

    private func startMomentum(_ v: CGPoint) {
        stopMomentum()
        guard hypot(v.x, v.y) > 250 else { return }
        momentumV = v
        let link = CADisplayLink(target: self, selector: #selector(stepMomentum(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        momentumLink = link
    }

    @objc private func stepMomentum(_ link: CADisplayLink) {
        let dt = max(link.targetTimestamp - link.timestamp, 1.0 / 120)
        pendingScroll.x += momentumV.x * dt
        pendingScroll.y += momentumV.y * dt
        flushScroll()
        let decay = pow(0.955, dt * 60)
        momentumV.x *= decay
        momentumV.y *= decay
        if hypot(momentumV.x, momentumV.y) < 40 { stopMomentum() }
    }

    private func stopMomentum() {
        momentumLink?.invalidate()
        momentumLink = nil
        momentumV = .zero
    }

    // MARK: keyboard

    func toggleKeyboard() {
        if keyField.isFirstResponder { _ = keyField.resignFirstResponder() } else { _ = keyField.becomeFirstResponder() }
    }

    private func sendText(_ s: String) {
        if target.isMac {
            send(["k": "text", "s": s])
        } else {
            // WDA typing is slow per request; batch keystrokes briefly.
            pendingText += s
            textFlush?.cancel()
            let w = DispatchWorkItem { [weak self] in
                guard let self, !self.pendingText.isEmpty else { return }
                self.send(["k": "text", "s": self.pendingText])
                self.pendingText = ""
            }
            textFlush = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
        }
    }

    private func sendKey(_ key: String, _ mods: [String]) {
        if !target.isMac, !pendingText.isEmpty {
            textFlush?.perform()
        }
        send(["k": "key", "key": key, "mods": mods])
    }
}

/// Hands one finger's raw touches on (down / move / up / cancel, in the view's coordinates). A
/// second finger means the person is zooming the local view: the remote touch is cancelled.
final class TouchForwarder: UIGestureRecognizer {
    var onTouch: ((String, CGPoint) -> Void)?
    private var finger: UITouch?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        let all = event.touches(for: self)?.count ?? touches.count
        if finger == nil, all == 1, let t = touches.first {
            finger = t
            onTouch?("down", t.location(in: view))
        } else if let f = finger {
            onTouch?("cancel", f.location(in: view))
            finger = nil
            state = .failed
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let f = finger, touches.contains(f) else { return }
        onTouch?("move", f.location(in: view))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let f = finger, touches.contains(f) else { return }
        onTouch?("up", f.location(in: view))
        finger = nil
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let f = finger, touches.contains(f) else { return }
        onTouch?("cancel", f.location(in: view))
        finger = nil
        state = .failed
    }

    override func reset() {
        if let f = finger { onTouch?("cancel", f.location(in: view)) }
        finger = nil
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
}

/// Invisible text field that captures typing (IME-aware) and forwards it.
final class KeyCaptureField: UITextField, UITextFieldDelegate {
    var onText: ((String) -> Void)?
    var onKey: ((String, [String]) -> Void)?
    var onVisibility: ((Bool) -> Void)?
    var isMac = true { didSet { inputAccessoryView = makeAccessory() } }
    private var activeMods: Set<String> = []
    private var modButtons: [String: UIButton] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        returnKeyType = .default
        keyboardAppearance = .dark
        addTarget(self, action: #selector(changed), for: .editingChanged)
        inputAccessoryView = makeAccessory()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func becomeFirstResponder() -> Bool {
        let r = super.becomeFirstResponder()
        if r { onVisibility?(true) }
        return r
    }

    override func resignFirstResponder() -> Bool {
        let r = super.resignFirstResponder()
        if r { onVisibility?(false) }
        return r
    }

    @objc private func changed() {
        guard markedTextRange == nil, let t = text, !t.isEmpty else { return }
        text = ""
        if !activeMods.isEmpty, t.count == 1 {
            onKey?(t.lowercased(), Array(activeMods))
            clearMods()
        } else {
            onText?(t)
        }
    }

    override func deleteBackward() {
        if (text ?? "").isEmpty && markedTextRange == nil {
            onKey?("backspace", Array(activeMods))
            clearMods()
            return
        }
        super.deleteBackward()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if markedTextRange != nil { return true }
        onKey?("return", Array(activeMods))
        clearMods()
        return false
    }

    private func clearMods() {
        activeMods.removeAll()
        for (_, b) in modButtons { b.isSelected = false; b.backgroundColor = UIColor.white.withAlphaComponent(0.1) }
    }

    private func makeAccessory() -> UIView {
        let bar = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 46))
        bar.backgroundColor = UIColor(white: 0.1, alpha: 0.96)
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(scroll)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: bar.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: 34),
        ])
        modButtons = [:]
        var items: [(String, String)] = []
        if isMac {
            items = [("⌘", "mod:cmd"), ("⌃", "mod:ctrl"), ("⌥", "mod:alt"), ("⇧", "mod:shift"),
                     ("esc", "esc"), ("tab", "tab"), ("←", "left"), ("↑", "up"), ("↓", "down"), ("→", "right"),
                     ("⌦", "delete"), ("⏎", "return")]
        } else {
            items = [("⌫", "backspace"), ("⏎", "return")]
        }
        items.append(("⌄", "hide"))
        for (title, action) in items {
            let b = UIButton(type: .system)
            b.setTitle(title, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 16, weight: .medium)
            b.tintColor = .white
            b.backgroundColor = UIColor.white.withAlphaComponent(0.1)
            b.layer.cornerRadius = 8
            b.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
            b.addAction(UIAction { [weak self, weak b] _ in
                guard let self, let b else { return }
                UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.4)
                if action == "hide" { _ = self.resignFirstResponder(); return }
                if action.hasPrefix("mod:") {
                    let m = String(action.dropFirst(4))
                    if self.activeMods.contains(m) { self.activeMods.remove(m); b.backgroundColor = UIColor.white.withAlphaComponent(0.1) }
                    else { self.activeMods.insert(m); b.backgroundColor = UIColor.systemPurple }
                    return
                }
                self.onKey?(action, Array(self.activeMods))
                self.clearMods()
            }, for: .touchUpInside)
            if action.hasPrefix("mod:") { modButtons[action] = b }
            stack.addArrangedSubview(b)
        }
        return bar
    }
}
