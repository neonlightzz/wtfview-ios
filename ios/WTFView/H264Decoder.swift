import AVFoundation
import CoreMedia

/// Turns Annex-B H.264 frames (one access unit each, as the goggles produce them:
/// [SPS PPS IDR] once per second, otherwise [AUD slice]) into CMSampleBuffers
/// for an AVSampleBufferDisplayLayer, displayed immediately for minimum latency.
final class H264Decoder {
    private let layer: AVSampleBufferDisplayLayer
    private var sps: [UInt8] = []
    private var pps: [UInt8] = []
    private var format: CMVideoFormatDescription?
    private var waitForKeyframe = true

    private(set) var framesDecoded = 0
    private(set) var videoSize = CGSize.zero

    init(layer: AVSampleBufferDisplayLayer) {
        self.layer = layer
    }

    /// Drop state after a reconnect so we restart cleanly at the next keyframe.
    func reset() {
        waitForKeyframe = true
        layer.flush()
    }

    func decode(frame: [UInt8]) {
        if layer.status == .failed || layerNeedsFlush() {
            layer.flush()
            waitForKeyframe = true
        }

        var units: [ArraySlice<UInt8>] = []
        var isKeyframe = false
        for nal in Self.nalUnits(in: frame) {
            guard let header = nal.first else { continue }
            switch header & 0x1F {
            case 7:
                if !nal.elementsEqual(sps) { sps = Array(nal); format = nil }
            case 8:
                if !nal.elementsEqual(pps) { pps = Array(nal); format = nil }
            case 5:
                isKeyframe = true
                units.append(nal)
            case 1:
                units.append(nal)
            default:
                break   // AUD (9), SEI (6), ...
            }
        }
        if format == nil && !sps.isEmpty && !pps.isEmpty {
            format = makeFormat()
        }
        guard let format = format, !units.isEmpty else { return }
        if waitForKeyframe {
            guard isKeyframe else { return }
            waitForKeyframe = false
        }
        guard let sample = makeSample(units: units, format: format) else { return }
        layer.enqueue(sample)
        framesDecoded += 1
    }

    private func layerNeedsFlush() -> Bool {
        if #available(iOS 14.0, *) { return layer.requiresFlushToResumeDecoding }
        return false
    }

    private func makeFormat() -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { s in
            pps.withUnsafeBufferPointer { p -> OSStatus in
                let pointers = [s.baseAddress!, p.baseAddress!]
                let sizes = [s.count, p.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc)
            }
        }
        guard status == noErr, let desc = desc else { return nil }
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        videoSize = CGSize(width: Int(dims.width), height: Int(dims.height))
        waitForKeyframe = true
        return desc
    }

    /// Annex-B NAL units -> one AVCC (4-byte length prefixed) sample.
    private func makeSample(units: [ArraySlice<UInt8>], format: CMVideoFormatDescription) -> CMSampleBuffer? {
        let total = units.reduce(0) { $0 + 4 + $1.count }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: total,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: total, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block = block else { return nil }

        var offset = 0
        for unit in units {
            var length = UInt32(unit.count).bigEndian
            guard CMBlockBufferReplaceDataBytes(with: &length, blockBuffer: block, offsetIntoDestination: offset, dataLength: 4) == kCMBlockBufferNoErr else { return nil }
            offset += 4
            let ok = unit.withUnsafeBytes { raw -> Bool in
                CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: offset, dataLength: unit.count) == kCMBlockBufferNoErr
            }
            guard ok else { return nil }
            offset += unit.count
        }

        var sample: CMSampleBuffer?
        var size = total
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample = sample else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    /// Splits an Annex-B buffer on 00 00 01 / 00 00 00 01 start codes.
    static func nalUnits(in data: [UInt8]) -> [ArraySlice<UInt8>] {
        var result: [ArraySlice<UInt8>] = []
        let n = data.count
        var i = 0
        var start = -1
        while i + 2 < n {
            if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
                if start >= 0 {
                    var end = i
                    if end > start && data[end - 1] == 0 { end -= 1 }   // 4-byte start code
                    if end > start { result.append(data[start..<end]) }
                }
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        if start >= 0 && start < n { result.append(data[start..<n]) }
        return result
    }
}
