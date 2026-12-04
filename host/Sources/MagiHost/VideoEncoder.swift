import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

/// One compressed frame, ready to be put on the wire after the frame header.
///
/// `payload` layout:
///   key frames only: [u8 count] then count × ([u16 length, big endian][parameter set bytes])
///   AVCC/HVCC sample data (NAL units with 4-byte length prefixes), exactly as VideoToolbox emits it
struct EncodedVideo {
    let payload: Data
    let key: Bool
    let hevc: Bool
}

/// Hardware H.264/HEVC encoder tuned for remote control: no frame reordering, no look-ahead, key frames
/// only on request, and a bitrate that backs off when a viewer reports congestion (AIMD).
///
/// Thread-safe: `encode` may be called from any single producer queue; output arrives on a
/// VideoToolbox thread in encode order.
final class VideoEncoder {
    struct Settings: Equatable {
        var hevc: Bool
        var fps: Int
        var maxBitrate: Int      // bits per second
        var minBitrate: Int = 400_000
    }

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var sessionGen = 0
    private var settings: Settings
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var forceKey = true
    private var bitrate = 0
    private var appliedBitrate = 0
    private var lastDecrease = Date.distantPast
    private var lastIncrease = Date()
    private var lastKeyAt = Date.distantPast
    private var failures = 0
    private let onFrame: (EncodedVideo) -> Void
    private let name: String

    init(name: String, settings: Settings, onFrame: @escaping (EncodedVideo) -> Void) {
        self.name = name
        self.settings = settings
        self.onFrame = onFrame
        self.bitrate = Self.startBitrate(settings)
    }

    deinit { if let s = session { VTCompressionSessionInvalidate(s) } }

    /// Start at the ceiling: the first key frame is large, and a tight budget right after it makes
    /// the encoder drop the following frames. Congestion reports bring the rate down if needed.
    private static func startBitrate(_ s: Settings) -> Int { max(s.minBitrate, s.maxBitrate) }

    var currentBitrate: Int { lock.lock(); defer { lock.unlock() }; return bitrate }

    /// Changes codec / frame rate / bitrate ceiling. A codec change restarts the stream with a key frame.
    func update(_ s: Settings) {
        lock.lock()
        let old = settings
        settings = s
        if old.hevc != s.hevc { teardownLocked() }
        if old.maxBitrate != s.maxBitrate { bitrate = Self.startBitrate(s) }
        bitrate = min(max(bitrate, s.minBitrate), s.maxBitrate)
        if let session, old.fps != s.fps {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: s.fps as CFNumber)
        }
        lock.unlock()
    }

    /// The next encoded frame will be a key frame (a new viewer joined, or one fell behind).
    func requestKeyframe() {
        lock.lock(); forceKey = true; lock.unlock()
    }

    /// True while a requested key frame has not been produced yet.
    var keyframePending: Bool { lock.lock(); defer { lock.unlock() }; return forceKey }

    /// A viewer could not keep up: cut the bitrate (at most once a second).
    func reportCongestion() {
        lock.lock()
        let now = Date()
        if now.timeIntervalSince(lastDecrease) > 1 {
            lastDecrease = now
            lastIncrease = now
            let next = max(settings.minBitrate, bitrate * 7 / 10)
            if next != bitrate {
                bitrate = next
                Log.info("[\(name)] video bitrate ↓ \(bitrate / 1000) kbps")
            }
        }
        lock.unlock()
    }

    func invalidate() {
        lock.lock(); teardownLocked(); forceKey = true; lock.unlock()
    }

    private func teardownLocked() {
        if let s = session {
            // Invalidating waits for frames still being encoded, and their output handler takes
            // `lock` — so never do it while holding the lock.
            session = nil
            DispatchQueue.global(qos: .utility).async { VTCompressionSessionInvalidate(s) }
        }
        sessionGen += 1
        width = 0; height = 0
    }

    /// Encodes one frame. Returns false if the encoder could not be set up (caller should fall back).
    @discardableResult
    func encode(_ pb: CVPixelBuffer) -> Bool {
        lock.lock()
        let w = Int32(CVPixelBufferGetWidth(pb)), h = Int32(CVPixelBufferGetHeight(pb))
        if session == nil || w != width || h != height {
            teardownLocked()
            guard createSessionLocked(w, h) else {
                failures += 1
                lock.unlock()
                return false
            }
            forceKey = true
        }
        guard let session else { lock.unlock(); return false }

        // Additive increase: creep back up after 2 s without congestion.
        let now = Date()
        if bitrate < settings.maxBitrate, now.timeIntervalSince(lastIncrease) > 2, now.timeIntervalSince(lastDecrease) > 4 {
            lastIncrease = now
            bitrate = min(settings.maxBitrate, bitrate + max(bitrate / 8, 150_000))
        }
        if bitrate != appliedBitrate {
            appliedBitrate = bitrate
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        }

        var props: CFDictionary?
        // Never emit key frames back to back: each one costs a burst of bits.
        if forceKey, now.timeIntervalSince(lastKeyAt) > 0.25 {
            forceKey = false
            lastKeyAt = now
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }
        let gen = sessionGen
        let hevc = settings.hevc
        lock.unlock()

        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts,
                                                     duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sb in
            guard let self, status == noErr, let sb, CMSampleBufferDataIsReady(sb) else { return }
            self.emit(sb, gen: gen, hevc: hevc)
        }
        if status != noErr {
            lock.lock()
            failures += 1
            Log.info("[\(name)] video encode failed \(status)")
            teardownLocked()
            forceKey = true
            lock.unlock()
            return false
        }
        return true
    }

    private func createSessionLocked(_ w: Int32, _ h: Int32) -> Bool {
        let codec = settings.hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var created: VTCompressionSession?
        // Low-latency rate control: one frame in, one frame out, bitrate held tightly — made for this.
        var lowLatency = true
        var spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        var st = VTCompressionSessionCreate(allocator: nil, width: w, height: h, codecType: codec,
                                            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                                            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                            compressionSessionOut: &created)
        if st != noErr || created == nil {
            lowLatency = false
            spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
            st = VTCompressionSessionCreate(allocator: nil, width: w, height: h, codecType: codec,
                                            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                                            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                            compressionSessionOut: &created)
        }
        guard st == noErr, let s = created else {
            Log.info("[\(name)] cannot create \(settings.hevc ? "HEVC" : "H.264") encoder \(w)x\(h): \(st)")
            return false
        }
        func set(_ k: CFString, _ v: CFTypeRef) { VTSessionSetProperty(s, key: k, value: v) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel,
            settings.hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 36_000 as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 3_600 as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, settings.fps as CFNumber)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        if !lowLatency {
            set(kVTCompressionPropertyKey_MaxFrameDelayCount, 0 as CFNumber)
        }
        VTCompressionSessionPrepareToEncodeFrames(s)
        appliedBitrate = bitrate
        session = s
        width = w; height = h
        Log.info("[\(name)] video encoder \(settings.hevc ? "HEVC" : "H.264") \(w)x\(h) \(bitrate / 1000) kbps\(lowLatency ? " low-latency" : "")")
        return true
    }

    private func emit(_ sb: CMSampleBuffer, gen: Int, hevc: Bool) {
        guard let block = CMSampleBufferGetDataBuffer(sb) else { return }
        var notSync = false
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = arr.first {
            notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        }
        let key = !notSync
        let length = CMBlockBufferGetDataLength(block)

        lock.lock()
        let current = gen == sessionGen
        lock.unlock()
        guard current else { return }

        var out = Data(capacity: length + 256)
        if key {
            guard let fmt = CMSampleBufferGetFormatDescription(sb), let sets = Self.parameterSets(fmt, hevc: hevc) else { return }
            out.append(UInt8(sets.count))
            for s in sets {
                withUnsafeBytes(of: UInt16(s.count).bigEndian) { out.append(contentsOf: $0) }
                out.append(s)
            }
        }
        let header = out.count
        out.count = header + length
        let copied = out.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress! + header)
        }
        guard copied == noErr else { return }
        onFrame(EncodedVideo(payload: out, key: key, hevc: hevc))
    }

    static func parameterSets(_ fmt: CMFormatDescription, hevc: Bool) -> [Data]? {
        var count = 0
        var out: [Data] = []
        func get(_ i: Int, _ ptr: inout UnsafePointer<UInt8>?, _ size: inout Int, _ n: inout Int) -> OSStatus {
            hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: &n, nalUnitHeaderLengthOut: nil)
                 : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: &n, nalUnitHeaderLengthOut: nil)
        }
        var p: UnsafePointer<UInt8>?
        var size = 0
        guard get(0, &p, &size, &count) == noErr, count > 0 else { return nil }
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var sz = 0, n = 0
            guard get(i, &ptr, &sz, &n) == noErr, let ptr else { return nil }
            out.append(Data(bytes: ptr, count: sz))
        }
        return out
    }
}

/// Turns the JPEGs of an MJPEG stream into pixel buffers the video encoder can take
/// (hardware JPEG decode straight to 4:2:0, no RGB round trip).
final class JPEGDecoder {
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private var size: (Int32, Int32) = (0, 0)

    deinit { if let s = session { VTDecompressionSessionInvalidate(s) } }

    /// Pixel size from the JPEG's start-of-frame marker.
    static func dimensions(_ d: Data) -> (Int32, Int32)? {
        d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> (Int32, Int32)? in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            guard n > 4, b[0] == 0xFF, b[1] == 0xD8 else { return nil }
            var i = 2
            while i + 9 < n {
                guard b[i] == 0xFF else { i += 1; continue }
                let m = b[i + 1]
                if m == 0xFF { i += 1; continue }
                if m == 0xD8 || m == 0x01 || (m >= 0xD0 && m <= 0xD7) { i += 2; continue }
                let len = Int(b[i + 2]) << 8 | Int(b[i + 3])
                if m >= 0xC0 && m <= 0xCF && m != 0xC4 && m != 0xC8 && m != 0xCC {
                    let h = Int32(b[i + 5]) << 8 | Int32(b[i + 6])
                    let w = Int32(b[i + 7]) << 8 | Int32(b[i + 8])
                    return w > 0 && h > 0 ? (w, h) : nil
                }
                if m == 0xDA { return nil }
                i += 2 + len
            }
            return nil
        }
    }

    func decode(_ jpeg: Data) -> CVPixelBuffer? {
        guard let dim = Self.dimensions(jpeg) else { return nil }
        if session == nil || dim != size {
            if let s = session { VTDecompressionSessionInvalidate(s); session = nil }
            var fmt: CMFormatDescription?
            guard CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_JPEG, width: dim.0, height: dim.1,
                                                 extensions: nil, formatDescriptionOut: &fmt) == noErr, let fmt else { return nil }
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            var s: VTDecompressionSession?
            guard VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: nil,
                                               imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                               decompressionSessionOut: &s) == noErr, let s else { return nil }
            session = s
            format = fmt
            size = dim
        }
        guard let session, let format else { return nil }
        var block: CMBlockBuffer?
        let count = jpeg.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: count, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = jpeg.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: count) }
        guard copied == noErr else { return nil }
        var sb: CMSampleBuffer?
        var sampleSize = count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &sampleSize, sampleBufferOut: &sb) == noErr, let sb else { return nil }
        var result: CVPixelBuffer?
        // No async flag: the handler runs before this call returns.
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr { result = image }
        }
        if st != noErr || result == nil {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        return result
    }
}
