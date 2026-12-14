import AVFoundation
import CoreMedia
import VideoToolbox

/// Decodes Annex-B H.264 frames (one access unit each, as the goggles produce them:
/// [SPS PPS IDR] once per second, otherwise [AUD slice]) with a VTDecompressionSession
/// and shows every decoded picture at once on an AVSampleBufferDisplayLayer.
///
/// Decoding ourselves (instead of handing compressed frames to the layer) matters for
/// latency: the goggles' SPS has no VUI bitstream_restriction, so a decoder that may
/// reorder frames holds several back "in case". VideoToolbox without temporal
/// processing emits each picture in decode order as soon as it is decoded.
final class H264Decoder {
    private let layer: AVSampleBufferDisplayLayer
    private var sps: [UInt8] = []
    private var pps: [UInt8] = []
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var imageFormat: CMVideoFormatDescription?
    private var waitForKeyframe = true

    private(set) var framesDecoded = 0

    // Goggles -> on screen delay of the frames shown since the last takeDelay()
    private let delayLock = NSLock()
    private var delaySum: UInt64 = 0
    private var delayMax: UInt64 = 0
    private var delayCount = 0

    /// Average and worst delay (ms) since the last call, nil if nothing was measured.
    func takeDelay() -> (avg: Int, max: Int)? {
        delayLock.lock(); defer { delayLock.unlock() }
        guard delayCount > 0 else { return nil }
        let r = (Int(delaySum / UInt64(delayCount) / 1000), Int(delayMax / 1000))
        delaySum = 0; delayMax = 0; delayCount = 0
        return r
    }

    private func recordDelay(since sentAt: UInt64) {
        let now = nowMicros()
        guard now >= sentAt else { return }
        let d = now - sentAt
        guard d < 5_000_000 else { return }
        delayLock.lock()
        delaySum += d; delayCount += 1; delayMax = max(delayMax, d)
        delayLock.unlock()
    }
    private(set) var videoSize = CGSize.zero

    init(layer: AVSampleBufferDisplayLayer) {
        self.layer = layer
    }

    /// Drop state after a reconnect so we restart cleanly at the next keyframe.
    func reset() {
        waitForKeyframe = true
        invalidateSession()
        layer.flush()
    }

    private func invalidateSession() {
        if let s = session {
            VTDecompressionSessionInvalidate(s)
        }
        session = nil
    }

    private func makeSession(_ format: CMVideoFormatDescription) -> VTDecompressionSession? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var s: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &s)
        guard status == noErr, let session = s else { return nil }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return session
    }

    /// Wraps a decoded picture in a sample buffer the layer shows immediately.
    private func display(_ image: CVImageBuffer) {
        if imageFormat == nil || !CMVideoFormatDescriptionMatchesImageBuffer(imageFormat!, imageBuffer: image) {
            var f: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &f)
            imageFormat = f
        }
        guard let fmt = imageFormat else { return }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
                                                       formatDescription: fmt, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr,
              let sample = sample else { return }
        Self.setDisplayImmediately(sample)
        layer.enqueue(sample)
    }

    /// `sentAt`: when the frame left the goggles, in `nowMicros()` time, if known.
    func decode(frame: [UInt8], sentAt: UInt64? = nil) {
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
            invalidateSession()
        }
        guard let format = format, !units.isEmpty else { return }
        if waitForKeyframe {
            guard isKeyframe else { return }
            waitForKeyframe = false
        }
        guard let sample = makeSample(units: units, format: format) else { return }
        if session == nil { session = makeSession(format) }
        guard let session = session else { return }

        var decodeFailed = false
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
                                                       flags: [._1xRealTimePlayback],
                                                       infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            guard let self = self else { return }
            if status == noErr, let image = image {
                self.display(image)
                if let sentAt = sentAt { self.recordDelay(since: sentAt) }
                self.framesDecoded += 1
            } else {
                decodeFailed = true
            }
        }
        if status != noErr || decodeFailed {
            // e.g. kVTInvalidSessionErr after the app was in the background: start over
            if status == kVTInvalidSessionErr { invalidateSession() }
            waitForKeyframe = true
        }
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

        return sample
    }

    private static func setDisplayImmediately(_ sample: CMSampleBuffer) {
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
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
