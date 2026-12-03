import Foundation
import AppKit
import ScreenCaptureKit
import CoreImage
import CoreMedia
import ApplicationServices

/// This Mac's main display: ScreenCaptureKit for pixels, CGEvent for input.
final class MacTarget: NSObject, Target, SCStreamOutput, SCStreamDelegate {
    let id = "mac"
    private let captureQueue = DispatchQueue(label: "mac.capture", qos: .userInteractive)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var stream: SCStream?
    private var demand: StreamDemand = .none
    private var quality: StreamQuality = .balanced
    private var jpegQuality: CGFloat = 0.5
    private var encoding = false
    private var statusOverride: String?
    private var lastError = ""
    private let input = MacInput()
    private var generation = 0

    var info: TargetInfo {
        let b = CGDisplayBounds(CGMainDisplayID())
        let screenOK = CGPreflightScreenCaptureAccess()
        let axOK = AXIsProcessTrusted()
        var status = "idle", detail = "本机"
        if !screenOK { status = "error"; detail = "需要“屏幕录制”权限" }
        else if !axOK { status = "error"; detail = "需要“辅助功能”权限" }
        if !lastError.isEmpty && screenOK { detail = lastError }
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

    func setDemand(_ d: StreamDemand, quality q: StreamQuality) {
        demand = d
        quality = q
        generation += 1
        let gen = generation
        Task { await self.applyDemand(d, quality: q, generation: gen) }
    }

    private func streamConfig(_ d: StreamDemand, _ q: StreamQuality) -> SCStreamConfiguration {
        let b = CGDisplayBounds(CGMainDisplayID())
        let maxWidth: CGFloat
        let fps: Int32
        switch (d, q) {
        case (.live, .low): maxWidth = 1024; fps = 24; jpegQuality = 0.4
        case (.live, .balanced): maxWidth = 1470; fps = 30; jpegQuality = 0.5
        case (.live, .high): maxWidth = 2200; fps = 30; jpegQuality = 0.65
        default: maxWidth = 560; fps = 1; jpegQuality = 0.5
        }
        let scale = min(maxWidth / b.width, 2.0)
        let cfg = SCStreamConfiguration()
        cfg.width = Int((b.width * scale).rounded(.down)) & ~1
        cfg.height = Int((b.height * scale).rounded(.down)) & ~1
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        cfg.showsCursor = true
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.queueDepth = 4
        cfg.colorSpaceName = CGColorSpace.sRGB
        return cfg
    }

    private func applyDemand(_ d: StreamDemand, quality q: StreamQuality, generation gen: Int) async {
        if d == .none {
            if let s = stream {
                stream = nil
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
        let cfg = streamConfig(d, q)
        do {
            if let s = stream {
                try await s.updateConfiguration(cfg)
            } else {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                    lastError = "找不到显示器"; Hub.shared.targetChanged(); return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
                try await s.startCapture()
                guard gen == generation else { try? await s.stopCapture(); return }
                stream = s
            }
            lastError = ""
            Log.info("mac capture \(cfg.width)x\(cfg.height) demand=\(d)")
            await captureStill(cfg)
        } catch {
            lastError = "截屏失败：\(error.localizedDescription)"
            Log.info("mac capture error \(error)")
            Hub.shared.targetChanged()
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
            captureQueue.async { self.encode(ci) }
        } catch {
            Log.info("still capture failed \(error)")
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer else { return }
        if encoding { return } // drop frames rather than queue them
        encode(CIImage(cvPixelBuffer: pb))
    }

    private func encode(_ image: CIImage) {
        encoding = true
        defer { encoding = false }
        let opts: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): jpegQuality
        ]
        guard let data = ciContext.jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: opts) else { return }
        Hub.shared.publish(Frame(targetId: id, jpeg: data, live: demand == .live))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.info("mac stream stopped: \(error)")
        hubQueue.async {
            if self.stream === stream { self.stream = nil }
            // Restart if still wanted (e.g. after display change / sleep).
            let d = self.demand, q = self.quality
            if d != .none {
                hubQueue.asyncAfter(deadline: .now() + 2) { self.setDemand(d, quality: q) }
            }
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
