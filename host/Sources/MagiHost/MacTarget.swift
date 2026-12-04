import Foundation
import AppKit
import ScreenCaptureKit
import CoreImage
import CoreMedia
import ApplicationServices

/// This Mac's main display: ScreenCaptureKit for pixels, CGEvent for input.
///
/// Live viewers get hardware video (up to 60 fps); thumbnails and older apps get JPEG.
/// Threads: `setDemand` & co. arrive on hubQueue, stream reconfiguration runs in one serialized
/// async task, frames arrive on `captureQueue`. Everything they share sits behind `lock`.
final class MacTarget: NSObject, Target, SCStreamOutput, SCStreamDelegate {
    let id = "mac"
    private let captureQueue = DispatchQueue(label: "mac.capture", qos: .userInteractive)
    private let jpegQueue = DispatchQueue(label: "mac.jpeg", qos: .userInitiated)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let input = MacInput()

    /// What the capture callback needs to know about the current configuration.
    private struct Mode {
        var live = false
        var video = false
        var jpegInterval: TimeInterval = 0   // minimum spacing between JPEGs
        var jpegQuality: CGFloat = 0.5
        var jpegMaxWidth: CGFloat = 0        // 0 = as captured
    }

    private let lock = NSLock()
    private var mode = Mode()
    private var stream: SCStream?
    private var lastError = ""
    private var lastBuffer: CVPixelBuffer?
    private var frameCount = 0
    private var jpegBusy = false
    private var lastJPEG = Date.distantPast
    private var videoFailed = false
    private var encoder: VideoEncoder?

    // hubQueue only
    private var request = StreamRequest()
    private var applying = false
    private var applyAgain = false

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    var info: TargetInfo {
        let b = CGDisplayBounds(CGMainDisplayID())
        let screenOK = CGPreflightScreenCaptureAccess()
        let axOK = AXIsProcessTrusted()
        var status = "idle", detail = "本机"
        if !screenOK { status = "error"; detail = "需要“屏幕录制”权限" }
        else if !axOK { status = "error"; detail = "需要“辅助功能”权限" }
        let err = locked { lastError }
        if !err.isEmpty && screenOK { detail = err }
        return TargetInfo(id: id, kind: "mac", name: Host.current().localizedName ?? "Mac",
                          model: Self.modelName(), status: status, detail: detail,
                          width: b.width, height: b.height, connection: "local")
    }

    static func modelName() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        let raw = String(cString: buf)
        if raw.hasPrefix("MacBookAir") || raw.hasPrefix("Mac15,12") || raw.hasPrefix("Mac15,13") { return "MacBook Air" }
        if raw.hasPrefix("MacBookPro") { return "MacBook Pro" }
        return raw.isEmpty ? "Mac" : raw
    }

    // MARK: streaming

    func setDemand(_ r: StreamRequest) {
        request = r
        scheduleApply()
    }

    /// Reconfigurations never overlap: a change that arrives while one is running is applied after it.
    private func scheduleApply() {
        if applying { applyAgain = true; return }
        applying = true
        let r = request
        Task {
            await self.apply(r)
            hubQueue.async {
                self.applying = false
                if self.applyAgain { self.applyAgain = false; self.scheduleApply() }
            }
        }
    }

    func requestKeyframe() {
        guard let enc = locked({ encoder }) else { return }
        enc.requestKeyframe()
        // The screen may be perfectly still (ScreenCaptureKit then sends nothing): re-encode the
        // last picture so a viewer who just joined is not left waiting for something to move.
        captureQueue.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, enc.keyframePending, let pb = self.locked({ self.lastBuffer }) else { return }
            enc.encode(pb)
        }
    }

    func reportCongestion() { locked { encoder }?.reportCongestion() }

    private struct Plan {
        var width = 0, height = 0, fps = 1
        var mode = Mode()
        var video: VideoEncoder.Settings?
    }

    private func plan(_ r: StreamRequest) -> Plan {
        let b = CGDisplayBounds(CGMainDisplayID())
        var p = Plan()
        var maxWidth: CGFloat = 560
        let useVideo = r.demand == .live && r.video && !locked { videoFailed }
        if r.demand == .live {
            p.mode.live = true
            if useVideo {
                let bitrate: Int
                switch r.quality {
                case .low: maxWidth = 1280; p.fps = 30; bitrate = 2_500_000
                case .balanced: maxWidth = 1728; p.fps = 60; bitrate = 6_000_000
                case .high: maxWidth = 2880; p.fps = 60; bitrate = 14_000_000
                }
                // HEVC needs noticeably fewer bits for the same sharpness.
                p.video = VideoEncoder.Settings(hevc: r.hevc, fps: p.fps, maxBitrate: r.hevc ? bitrate * 3 / 4 : bitrate)
                p.mode.video = true
                // JPEG only to keep thumbnails fresh — unless an older app is watching live too.
                p.mode.jpegInterval = r.jpegLive ? 1.0 / 30 : 1
                p.mode.jpegQuality = 0.5
                p.mode.jpegMaxWidth = r.jpegLive ? 1470 : 640
            } else {
                switch r.quality {
                case .low: maxWidth = 1024; p.fps = 24; p.mode.jpegQuality = 0.4
                case .balanced: maxWidth = 1470; p.fps = 30; p.mode.jpegQuality = 0.5
                case .high: maxWidth = 2200; p.fps = 30; p.mode.jpegQuality = 0.65
                }
            }
        }
        let scale = min(maxWidth / b.width, 2.0)
        p.width = Int((b.width * scale).rounded(.down)) & ~1
        p.height = Int((b.height * scale).rounded(.down)) & ~1
        return p
    }

    private func streamConfig(_ p: Plan) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.width = p.width
        cfg.height = p.height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: Int32(p.fps))
        cfg.showsCursor = true
        // Buffers are handed on without waiting, so depth only keeps the stream from stalling while
        // the encoder and the "last frame" slot each hold one.
        cfg.queueDepth = 5
        cfg.colorSpaceName = CGColorSpace.sRGB
        if p.mode.video {
            // What the video encoder wants; saves a colour conversion per frame.
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        } else {
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
        }
        return cfg
    }

    private func fail(_ message: String) {
        locked { lastError = message }
        Hub.shared.targetChanged()
    }

    private func apply(_ r: StreamRequest) async {
        if r.demand == .none {
            let (s, enc) = locked { () -> (SCStream?, VideoEncoder?) in
                let out = (stream, encoder)
                stream = nil; encoder = nil; lastBuffer = nil; mode = Mode()
                return out
            }
            enc?.invalidate()
            if let s {
                try? await s.stopCapture()
                Log.info("mac capture stopped")
            }
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            Log.info("screen capture permission missing")
            Hub.shared.targetChanged()
            return
        }
        let p = plan(r)
        let cfg = streamConfig(p)
        // Publish the new mode before frames in the new format can arrive.
        let existing = locked { () -> SCStream? in
            mode = p.mode
            lastBuffer = nil
            if let v = p.video {
                if let e = encoder { e.update(v) } else {
                    encoder = VideoEncoder(name: "mac", settings: v) { [weak self] f in
                        guard let self else { return }
                        Hub.shared.publish(Frame(targetId: self.id, data: f.payload, live: true, kind: .video(key: f.key, hevc: f.hevc)))
                    }
                }
                encoder?.requestKeyframe()
            } else if let e = encoder {
                e.invalidate()
                encoder = nil
            }
            return stream
        }
        do {
            if let s = existing {
                try await s.updateConfiguration(cfg)
            } else {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                    fail("找不到显示器"); return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
                try await s.startCapture()
                locked { stream = s }
            }
            if !locked({ lastError }).isEmpty { fail("") }
            Log.info("mac capture \(cfg.width)x\(cfg.height)@\(p.fps) demand=\(r.demand)\(p.mode.video ? " video" : "")")
            await captureStill(cfg)
        } catch {
            Log.info("mac capture error \(error)")
            fail("截屏失败：\(error.localizedDescription)")
        }
    }

    /// SCStream only emits frames when pixels change, so grab one immediately.
    private func captureStill(_ cfg: SCStreamConfiguration) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { return }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            let ci = CIImage(cgImage: img)
            captureQueue.async {
                let (m, haveFrame, enc) = self.locked { (self.mode, self.lastBuffer != nil, self.encoder) }
                self.encodeJPEG(ci, m)
                // A still screen right after (re)configuring: seed the video with this picture.
                if m.video, !haveFrame, let enc, let pb = self.pixelBuffer(from: ci, width: cfg.width, height: cfg.height) {
                    self.locked { if self.lastBuffer == nil { self.lastBuffer = pb } }
                    enc.encode(pb)
                }
            }
        } catch {
            Log.info("still capture failed \(error)")
        }
    }

    private func pixelBuffer(from image: CIImage, width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &pb) == kCVReturnSuccess,
              let pb else { return nil }
        ciContext.render(image, to: pb)
        return pb
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer else { return }
        let now = Date()
        lock.lock()
        let m = mode
        let enc = encoder
        lastBuffer = pb
        frameCount += 1
        let n = frameCount
        let wantJPEG = !jpegBusy && now.timeIntervalSince(lastJPEG) >= m.jpegInterval
        if wantJPEG { jpegBusy = true; lastJPEG = now }
        lock.unlock()

        if m.video, let enc {
            if enc.encode(pb) {
                scheduleRefine(after: n, pass: 1)
            } else {
                videoBroke()
            }
        }
        // JPEG is encoded off the capture queue, newest frame wins: a slow encode skips frames
        // instead of delaying them (and the video).
        if wantJPEG {
            let image = CIImage(cvPixelBuffer: pb)
            jpegQueue.async {
                self.encodeJPEG(image, m)
                self.locked { self.jpegBusy = false }
            }
        }
    }

    /// The encoder spends few bits on the first frame after a change. If nothing else moves, feed it
    /// the same picture a few more times so text turns sharp instead of staying soft.
    private func scheduleRefine(after n: Int, pass: Int) {
        captureQueue.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            let (count, pb, enc, m) = self.locked { (self.frameCount, self.lastBuffer, self.encoder, self.mode) }
            guard count == n, m.video, let pb, let enc else { return }
            enc.encode(pb)
            if pass < 4 { self.scheduleRefine(after: n, pass: pass + 1) }
        }
    }

    /// Hardware video is unavailable: carry on with JPEG so the picture never just stops.
    private func videoBroke() {
        let first = locked { () -> Bool in
            if videoFailed { return false }
            videoFailed = true
            return true
        }
        guard first else { return }
        Log.info("mac video encoder unavailable, falling back to JPEG")
        hubQueue.async { self.scheduleApply() }
    }

    private func encodeJPEG(_ source: CIImage, _ m: Mode) {
        var image = source
        if m.jpegMaxWidth > 0, image.extent.width > m.jpegMaxWidth {
            let k = m.jpegMaxWidth / image.extent.width
            image = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
        }
        let opts: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): m.jpegQuality
        ]
        guard let data = ciContext.jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: opts) else { return }
        Hub.shared.publish(Frame(targetId: id, data: data, live: m.live && !m.video))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.info("mac stream stopped: \(error)")
        locked { if self.stream === stream { self.stream = nil; self.lastBuffer = nil } }
        // Restart if still wanted (e.g. after display change / sleep).
        hubQueue.asyncAfter(deadline: .now() + 2) {
            if self.request.demand != .none { self.scheduleApply() }
        }
    }

    // MARK: input

    func handleInput(_ e: [String: Any]) {
        input.handle(e)
    }

    func screenshot(_ done: @escaping (Data?, String?) -> Void) {
        guard CGPreflightScreenCaptureAccess() else { done(nil, "需要“屏幕录制”权限"); return }
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                    done(nil, "找不到显示器"); return
                }
                let cfg = SCStreamConfiguration()
                let scale = CGFloat(NSScreen.main?.backingScaleFactor ?? 2)
                cfg.width = Int(CGFloat(display.width) * scale)
                cfg.height = Int(CGFloat(display.height) * scale)
                cfg.showsCursor = false
                cfg.colorSpaceName = CGColorSpace.sRGB
                let img = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg)
                let rep = NSBitmapImageRep(cgImage: img)
                done(rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92]), nil)
            } catch {
                done(nil, error.localizedDescription)
            }
        }
    }

    func control(_ action: String) {
        switch action {
        case "requestPermissions":
            DispatchQueue.main.async { Permissions.request() }
        default: break
        }
    }
}

enum Permissions {
    static func request() {
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            AXIsProcessTrustedWithOptions(opts)
        }
    }
}
