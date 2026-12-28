import Accelerate
import AVFoundation
import CoreVideo
import IOSurface

/// Writes a device's screen, and its sound when it has some, to an MP4 file.
///
/// The frames are encoded again (H.264, in hardware) rather than copied as they come: a device that turns
/// mid-recording starts a new stream at the other size, which one MP4 track cannot hold. The video keeps the
/// size it started at, and a frame of another shape is fitted into it with black bars.
///
/// Every call may come from any thread; the work happens in order on the recorder's queue.
final class ScreenRecorder: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "ScreenRecorder")
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AVAssetWriterInput?
    private let canvas: (width: Int, height: Int)
    private var started = false
    private var finished = false
    private var lastVideoTime = CMTime.negativeInfinity
    /// The last frame written, written again as the file ends: frames come only when the screen changes, and
    /// a track that ended with the last of them would leave the end of the video without a picture.
    private var lastBuffer: CVPixelBuffer?
    private var audioFormat: CMAudioFormatDescription?
    /// Where the sound track has got to: the packets are laid end to end from the first frame, and the
    /// stretches with none (an emulator sends sound only while the device plays some) filled with silence.
    private var audioEnd: CMTime?
    /// How far a packet may be from where the track has got to and still go there; further ahead, silence
    /// fills the gap; further behind, it is dropped.
    private static let audioSlack = CMTime(value: 1, timescale: 10)

    /// `size` is the first frame's; `withAudio` adds a sound track for 48 kHz 16-bit stereo samples.
    init(url: URL, size: CGSize, withAudio: Bool) throws {
        self.url = url
        // H.264 wants even dimensions.
        let width = max(2, Int(size.width) & ~1), height = max(2, Int(size.height) & ~1)
        canvas = (width, height)
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                // About 4 bits per pixel per second: ~9 Mbit/s for a 1080 × 2160 phone.
                AVVideoAverageBitRateKey: width * height * 4,
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ])
        video.expectsMediaDataInRealTime = true
        // The default (600) gives frames that come within 1.7 ms of each other the same time.
        video.mediaTimeScale = 60_000
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        guard writer.canAdd(video) else { throw ShellError("无法写入视频") }
        writer.add(video)
        if withAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 160_000,
            ])
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audio = input
            } else {
                audio = nil
            }
        } else {
            audio = nil
        }
        guard writer.startWriting() else { throw writer.error ?? ShellError("无法开始写入 \(url.lastPathComponent)") }
    }

    /// A decoded frame (32-bit BGRA), at `time` on the host clock.
    func append(_ frame: CVPixelBuffer, at time: CMTime) {
        // On the track's own scale, so that a frame's time is one the file can tell from the last one's.
        let time = CMTimeConvertScale(time, timescale: video.mediaTimeScale, method: .roundTowardPositiveInfinity)
        queue.async { [self] in
            guard !finished, writer.status == .writing else { return }
            if !started {
                writer.startSession(atSourceTime: time)
                started = true
                audioEnd = time
            }
            guard time > lastVideoTime, video.isReadyForMoreMediaData else { return }
            let buffer: CVPixelBuffer
            if CVPixelBufferGetWidth(frame) == canvas.width, CVPixelBufferGetHeight(frame) == canvas.height,
               CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA {
                buffer = frame
            } else {
                guard let fitted = fit(frame) else { return }
                buffer = fitted
            }
            if adaptor.append(buffer, withPresentationTime: time) {
                lastVideoTime = time
                lastBuffer = buffer
            }
        }
    }

    /// 16-bit interleaved stereo samples at 48 kHz, the first of them at about `time` on the host clock.
    func appendAudio(_ samples: Data, at time: CMTime) {
        queue.async { [self] in
            guard !finished, started, audio != nil, let end = audioEnd else { return }
            let offset = CMTimeSubtract(time, end)
            if offset > Self.audioSlack {
                // A gap: no sound came for a while.
                appendSilence(until: time)
            } else if offset < CMTimeMultiply(Self.audioSlack, multiplier: -1) {
                // Ahead of the clock (a burst): laid down, it would run ahead of the picture.
                return
            }
            appendSamples(samples, at: audioEnd ?? time)
        }
    }

    /// Appends the samples at `time`, where the track has got to, waiting a moment for the writer to take them.
    private func appendSamples(_ samples: Data, at time: CMTime) {
        guard let audio, let buffer = makeAudioBuffer(samples, at: time) else { return }
        var waited = 0
        while !audio.isReadyForMoreMediaData, waited < 100, writer.status == .writing {
            usleep(10_000)
            waited += 1
        }
        guard audio.isReadyForMoreMediaData, audio.append(buffer) else { return }
        audioEnd = CMTimeAdd(time, CMTime(value: CMTimeValue(samples.count / 4), timescale: 48_000))
    }

    /// Silence from where the sound track has got to until `time`, in pieces of up to ten seconds.
    private func appendSilence(until time: CMTime) {
        while let end = audioEnd, end < time {
            let frames = min(Int((CMTimeGetSeconds(CMTimeSubtract(time, end)) * 48_000).rounded(.up)), 480_000)
            guard frames > 0 else { return }
            let before = audioEnd
            appendSamples(Data(count: frames * 4), at: end)
            // Not taken: give up rather than spin.
            if audioEnd == before { return }
        }
    }

    /// Ends the file at `time` (the last frame lasts until then) and returns once it is complete.
    func finish(at time: CMTime) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard !finished else { return continuation.resume(returning: false) }
                finished = true
                guard started, writer.status == .writing else {
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: url)
                    return continuation.resume(returning: false)
                }
                let time = CMTimeConvertScale(time, timescale: video.mediaTimeScale, method: .roundTowardPositiveInfinity)
                if time > lastVideoTime, let lastBuffer, video.isReadyForMoreMediaData,
                   adaptor.append(lastBuffer, withPresentationTime: time) {
                    lastVideoTime = time
                }
                // The sound lasts as long as the picture, silent at the end if the device was.
                appendSilence(until: lastVideoTime)
                video.markAsFinished()
                audio?.markAsFinished()
                writer.endSession(atSourceTime: lastVideoTime)
                writer.finishWriting { [writer] in
                    if writer.status != .completed { Log.error("recording failed: \(writer.error.map { "\($0)" } ?? "unknown")") }
                    continuation.resume(returning: writer.status == .completed)
                }
            }
        }
    }

    /// The frame scaled to fit the video's size, centred on black.
    private func fit(_ frame: CVPixelBuffer) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA,
              let pool = adaptor.pixelBufferPool else { return nil }
        var output: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output)
        guard let output else { return nil }
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        CVPixelBufferLockBaseAddress(output, [])
        defer {
            CVPixelBufferUnlockBaseAddress(output, [])
            CVPixelBufferUnlockBaseAddress(frame, .readOnly)
        }
        guard let source = CVPixelBufferGetBaseAddress(frame), let target = CVPixelBufferGetBaseAddress(output) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(output)
        var whole = vImage_Buffer(data: target, height: vImagePixelCount(canvas.height), width: vImagePixelCount(canvas.width), rowBytes: rowBytes)
        // Opaque black, in the buffer's B, G, R, A order.
        var black: [UInt8] = [0, 0, 0, 255]
        vImageBufferFill_ARGB8888(&whole, &black, vImage_Flags(kvImageNoFlags))
        let sourceWidth = CVPixelBufferGetWidth(frame), sourceHeight = CVPixelBufferGetHeight(frame)
        let scale = min(Double(canvas.width) / Double(sourceWidth), Double(canvas.height) / Double(sourceHeight))
        let width = max(1, Int(Double(sourceWidth) * scale)), height = max(1, Int(Double(sourceHeight) * scale))
        let x = (canvas.width - width) / 2, y = (canvas.height - height) / 2
        var src = vImage_Buffer(data: source, height: vImagePixelCount(sourceHeight), width: vImagePixelCount(sourceWidth),
                                rowBytes: CVPixelBufferGetBytesPerRow(frame))
        var dst = vImage_Buffer(data: target.advanced(by: y * rowBytes + x * 4), height: vImagePixelCount(height),
                                width: vImagePixelCount(width), rowBytes: rowBytes)
        vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
        return output
    }

    private func makeAudioBuffer(_ samples: Data, at time: CMTime) -> CMSampleBuffer? {
        if audioFormat == nil {
            var description = AudioStreamBasicDescription(
                mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil,
                                           magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &audioFormat)
        }
        let frames = samples.count / 4
        guard let audioFormat, frames > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: frames * 4, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: frames * 4, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        samples.withUnsafeBytes { bytes in
            _ = CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: frames * 4)
        }
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: audioFormat,
                                                             sampleCount: frames, presentationTimeStamp: time,
                                                             packetDescriptions: nil, sampleBufferOut: &buffer)
        return buffer
    }

    /// Now on the host clock, which frames and samples are stamped with.
    static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    /// "<name>_2026-11-14_10.32.15.<ext>" on the Desktop, as screenshots are named.
    static func desktopURL(name: String, extension ext: String) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH.mm.ss"
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        return desktop.appendingPathComponent("\(safe)_\(formatter.string(from: Date())).\(ext)")
    }
}

/// An emulator's recording, fed by the screen and sound streams the window already has open: asking the
/// emulator for frames of another size as well would make it scale twice. Lives as long as its session;
/// `start` and `stop` come from the main thread, frames and sound from the streams' threads.
///
/// A frame's pixels last only for the call that hands them over, and the encoder reads them later, so each
/// is copied (RGBA to BGRA) into a buffer of the recording's own.
final class EmulatorRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var box: RecorderBox?
    private var clock = HostClockMapper()
    private var buffers: (pool: CVPixelBufferPool, width: Int, height: Int)?
    /// For a foldable: whether it is closed, which shows the outer display. Frames of the other display keep
    /// coming for a moment after it folds; they are left out, as the window leaves them out.
    private var folded: Bool?
    /// While a foldable folds or unfolds: no frames are recorded (see `setHolding`).
    private var holding = false

    var isRecording: Bool { lock.withLock { box != nil } }

    /// Starts a recording to `url`; its file is made with the next frame, whose size the video keeps.
    func start(url: URL, withAudio: Bool, folded: Bool?) {
        lock.withLock {
            box = RecorderBox(url: url, withAudio: withAudio)
            clock.reset()
            self.folded = folded
        }
    }

    /// Ends the recording, if one runs, and returns it to be finished.
    func stop() -> RecorderBox? {
        lock.withLock {
            defer { box = nil; buffers = nil }
            return box
        }
    }

    func setFolded(_ folded: Bool) {
        lock.withLock { if self.folded != nil { self.folded = folded } }
    }

    /// Holds the recording at its last frame, e.g. while the window plays a fold.
    func setHolding(_ holding: Bool) {
        lock.withLock { self.holding = holding }
    }

    /// A frame from the screen stream.
    func append(_ frame: RawFrame) {
        lock.lock()
        guard let box, !holding, folded.map({ $0 == frame.folded }) ?? true,
              let buffer = makeBuffer(width: frame.width, height: frame.height) else { return lock.unlock() }
        // The emulator stamps frames when it makes them, which spaces them more evenly than their arrival.
        let time = frame.timestampUs > 0 ? clock.hostTime(pts: Int64(frame.timestampUs)) : ScreenRecorder.now
        lock.unlock()
        Self.copy(frame.pixels, width: frame.width, height: frame.height, rowBytes: frame.width * 4, swapsRedAndBlue: true, into: buffer)
        box.append(buffer, at: time)
    }

    /// The frame shown now (BGRA, read where it is), which starts the file at once: another comes only when
    /// the screen changes.
    func append(_ surface: IOSurface) {
        lock.lock()
        guard let box, let buffer = makeBuffer(width: surface.width, height: surface.height) else { return lock.unlock() }
        lock.unlock()
        surface.lock(options: .readOnly, seed: nil)
        Self.copy(surface.baseAddress, width: surface.width, height: surface.height, rowBytes: surface.bytesPerRow,
                  swapsRedAndBlue: false, into: buffer)
        surface.unlock(options: .readOnly, seed: nil)
        box.append(buffer, at: ScreenRecorder.now)
    }

    /// A packet from the sound stream: 16-bit interleaved stereo at 48 kHz. They come every 10 ms or so while
    /// the device plays something and hardly at all otherwise; the recorder fills the gaps with silence.
    func appendAudio(_ samples: Data) {
        let frames = samples.count / 4
        guard frames > 0, let box = lock.withLock({ box }) else { return }
        // When the packet began, judging by its arrival.
        box.appendAudio(samples, at: CMTimeSubtract(ScreenRecorder.now, CMTime(value: CMTimeValue(frames), timescale: 48_000)))
    }

    /// A buffer of the frame's size from a pool kept for that size; called with the lock held.
    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if buffers?.width != width || buffers?.height != height {
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ] as CFDictionary, &pool)
            guard let pool else { return nil }
            buffers = (pool, width, height)
        }
        var buffer: CVPixelBuffer?
        guard let pool = buffers?.pool else { return nil }
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }

    private static func copy(_ pixels: UnsafeRawPointer, width: Int, height: Int, rowBytes: Int, swapsRedAndBlue: Bool,
                             into buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let target = CVPixelBufferGetBaseAddress(buffer) else { return }
        var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: pixels), height: vImagePixelCount(height),
                                   width: vImagePixelCount(width), rowBytes: rowBytes)
        var destination = vImage_Buffer(data: target, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                        rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        // Alpha forced opaque, as on screen: the guest framebuffer's is not meaningful.
        let order: [UInt8] = swapsRedAndBlue ? [2, 1, 0, 3] : [0, 1, 2, 3]
        let opaque: [UInt8] = [0, 0, 0, 255]
        vImagePermuteChannelsWithMaskedInsert_ARGB8888(&source, &destination, order, 0x1, opaque, vImage_Flags(kvImageNoFlags))
    }
}

