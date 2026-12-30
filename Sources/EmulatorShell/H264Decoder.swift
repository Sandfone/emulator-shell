import AppKit
import CoreMedia
import VideoToolbox

/// What a mirrored device's stream hands to its sinks on the Mac; `Linux/VideoDecoder.swift` has the other.
typealias ScrcpyFrame = CVPixelBuffer
typealias ScrcpyTime = CMTime

/// Maps a stream's timestamps (microseconds on the device's clock) onto the host clock, anchored at the
/// first packet; re-anchored if they drift more than half a second from when packets arrive.
struct HostClockMapper {
    private var anchor: (pts: Int64, host: CMTime)?

    mutating func hostTime(pts: Int64) -> CMTime {
        let now = ScreenRecorder.now
        if let anchor {
            let time = CMTimeAdd(anchor.host, CMTime(value: pts - anchor.pts, timescale: 1_000_000))
            if abs(CMTimeGetSeconds(CMTimeSubtract(time, now))) < 0.5 { return time }
        }
        anchor = (pts, now)
        return now
    }

    mutating func reset() { anchor = nil }
}

/// Decodes the H.264 stream with VideoToolbox into IOSurface-backed BGRA frames, which Core Animation shows
/// as they are and the recorder encodes again.
final class H264Decoder {
    private let output: (CVPixelBuffer, CMTime) -> Void
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var clock = HostClockMapper()

    /// Throws where there is no decoder, which is on Linux only.
    init(output: @escaping (CVPixelBuffer, CMTime) -> Void) throws {
        self.output = output
    }

    deinit { invalidate() }

    func reset() {
        clock.reset()
    }

    /// A config packet: the SPS and PPS, Annex B.
    func configure(_ data: Data) {
        let units = Self.nalUnits(data)
        guard let sps = units.first(where: { ($0.first ?? 0) & 0x1F == 7 }),
              let pps = units.first(where: { ($0.first ?? 0) & 0x1F == 8 }) else { return }
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                let pointers = [spsBytes.bindMemory(to: UInt8.self).baseAddress!, ppsBytes.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else {
            Log.error("cannot read the stream's parameter sets (\(status))")
            return
        }
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: description) {
            format = description
            return
        }
        invalidate()
        format = description
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var session: VTDecompressionSession?
        let created = VTDecompressionSessionCreate(allocator: nil, formatDescription: description, decoderSpecification: nil,
                                                   imageBufferAttributes: attributes as CFDictionary,
                                                   outputCallback: nil, decompressionSessionOut: &session)
        guard created == noErr, let session else {
            Log.error("cannot start the video decoder (\(created))")
            return
        }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.session = session
    }

    func decode(_ data: Data, pts: Int64) {
        guard let session, let format else { return }
        // Annex B start codes become 4-byte lengths; parameter sets in the frame are left out.
        var avcc = Data(capacity: data.count + 16)
        for unit in Self.nalUnits(data) where ![7, 8].contains((unit.first ?? 0) & 0x1F) {
            var length = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
            avcc.append(unit)
        }
        guard !avcc.isEmpty else { return }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: avcc.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block else { return }
        avcc.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }
        let time = clock.hostTime(pts: pts)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var size = avcc.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return }
        let output = self.output
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, presentation, _ in
            guard status == noErr, let image else { return }
            output(image, presentation)
        }
        if status == kVTInvalidSessionErr { invalidate() }
    }

    private func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
    }

    /// The NAL units of Annex B data, without their start codes.
    static func nalUnits(_ data: Data) -> [Data] {
        var units: [Data] = []
        let bytes = [UInt8](data)
        var index = 0, start = -1
        while index + 2 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                if start >= 0 {
                    var end = index
                    if end > start, bytes[end - 1] == 0 { end -= 1 }
                    units.append(Data(bytes[start..<end]))
                }
                index += 3
                start = index
            } else {
                index += 1
            }
        }
        if start >= 0, start < bytes.count { units.append(Data(bytes[start...])) }
        return units
    }
}
