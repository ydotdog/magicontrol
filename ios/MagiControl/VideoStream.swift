import AVFoundation
import CoreMedia
import UIKit

/// The view the remote picture is drawn into when it arrives as video.
final class VideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

/// Decodes and shows one target's hardware video (H.264 / HEVC) with as little delay as possible:
/// every frame is handed to the system decoder the moment it arrives and shown immediately.
///
/// Created on the main thread; `receive` is called on the socket's receive queue.
final class VideoStream: @unchecked Sendable {
    let view: VideoView
    private let renderer: AVSampleBufferVideoRenderer
    private let lock = NSLock()
    private var format: CMVideoFormatDescription?
    private var lastSeq: UInt32 = 0
    private var waitingKey = true
    private var lastKeyRequest = Date.distantPast
    private var frames = 0

    /// Ask the host for a fresh key frame. Called on any thread.
    var requestKey: (() -> Void)?
    /// A key frame was accepted (the picture is, or is about to be, on screen). Main thread.
    var onKeyFrame: ((CGSize) -> Void)?

    @MainActor
    init() {
        view = VideoView()
        view.displayLayer.videoGravity = .resize
        view.isUserInteractionEnabled = false
        renderer = view.displayLayer.sampleBufferRenderer
    }

    /// Frames shown since the last call.
    func takeFrameCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = frames
        frames = 0
        return n
    }

    /// Start over from a key frame (after the app was in the background, or the picture broke).
    func reset() {
        lock.lock(); defer { lock.unlock() }
        renderer.flush()
        waitingKey = true
        lastKeyRequest = Date()
        requestKey?()
    }

    /// `payload` as described at `VideoPacket`.
    func receive(seq: UInt32, key: Bool, hevc: Bool, payload: Data) {
        lock.lock(); defer { lock.unlock() }
        var data = payload
        if key {
            guard let (fmt, rest) = VideoPacket.parseKey(payload, hevc: hevc) else { needKey(); return }
            format = fmt
            data = rest
            waitingKey = false
            let d = CMVideoFormatDescriptionGetDimensions(fmt)
            let size = CGSize(width: Int(d.width), height: Int(d.height))
            DispatchQueue.main.async { self.onKeyFrame?(size) }
        } else {
            // A frame is only decodable on top of the one before it.
            guard !waitingKey, seq == lastSeq &+ 1 else { needKey(); return }
        }
        lastSeq = seq
        if renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
            renderer.flush()
            if !key { needKey(); return }
        }
        guard let format, let sample = VideoPacket.sampleBuffer(data, format: format, key: key) else { needKey(); return }
        renderer.enqueue(sample)
        frames += 1
    }

    private func needKey() {
        waitingKey = true
        let now = Date()
        guard now.timeIntervalSince(lastKeyRequest) > 0.4 else { return }
        lastKeyRequest = now
        requestKey?()
    }
}
