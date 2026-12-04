import CoreMedia
import Foundation

/// Turns video frames as MagiHost sends them into something the system decoder accepts.
///
/// Payload of a key frame: `[u8 count]` + count × (`[u16 length][parameter set]`), then the frame
/// as NAL units with 4-byte length prefixes. Other frames: just the NAL units.
enum VideoPacket {
    static func parseKey(_ d: Data, hevc: Bool) -> (CMVideoFormatDescription, Data)? {
        guard let count = d.first, count > 0 else { return nil }
        var i = d.startIndex + 1
        var bytes: [UInt8] = []
        var ranges: [(Int, Int)] = []
        for _ in 0..<count {
            guard i + 2 <= d.endIndex else { return nil }
            let n = Int(d[i]) << 8 | Int(d[i + 1])
            i += 2
            guard n > 0, i + n <= d.endIndex else { return nil }
            ranges.append((bytes.count, n))
            bytes.append(contentsOf: d[i..<i + n])
            i += n
        }
        guard i < d.endIndex else { return nil }
        var fmt: CMVideoFormatDescription?
        let status: OSStatus = bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return -1 }
            let pointers = ranges.map { base + $0.0 }
            let sizes = ranges.map { $0.1 }
            if hevc {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
            }
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
        }
        guard status == noErr, let fmt else { return nil }
        return (fmt, d[i...])
    }

    static func sampleBuffer(_ data: Data, format: CMVideoFormatDescription, key: Bool) -> CMSampleBuffer? {
        let n = data.count
        guard n > 4 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: n, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: n, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { return nil }
        let copied = data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: n)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var size = n
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if let all = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(all) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFMutableDictionary.self)
            let yes = Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            // Don't wait for a presentation time: this is a live screen, show it now.
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), yes)
            if !key {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), yes)
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DependsOnOthers).toOpaque(), yes)
            }
        }
        return sample
    }
}
