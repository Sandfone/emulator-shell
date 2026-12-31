import CGtk
import Foundation

private let soundCaps = "audio/x-raw,format=S16LE,rate=48000,channels=2,layout=interleaved"

/// Plays a device's sound: 16-bit stereo at 48 kHz, as it comes. Runs only while there is something to hear, so that the
/// computer's output can rest.
final class SoundPlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "SoundPlayer")
    private var pipeline: (whole: GStreamer.Object, source: GStreamer.Object)?
    private var failed = false, playing = false
    private var lastSound = DispatchTime.now()

    func play(_ samples: Data) { queue.async { self.push(samples) } }
    func stop() { queue.async { self.close() } }
    deinit { close() }

    private func push(_ samples: Data) {
        // Nothing but the faintest noise, which some players leave in their silence.
        let silent = samples.withUnsafeBytes { $0.bindMemory(to: Int16.self).allSatisfy { abs(Int($0)) < 4 } }
        if !silent { lastSound = .now() } else if DispatchTime.now() > lastSound + .seconds(2) { return rest() }
        guard !failed, !silent || playing else { return }
        guard let gst = try? GStreamer.shared.get(), let (whole, source) = pipeline ?? open(gst) else { return }
        if !playing {
            _ = gst.setState(whole, 4)
            playing = true
        }
        if let buffer = samples.withUnsafeBytes({ gst.newBuffer($0.baseAddress!, $0.count) }) { _ = gst.push(source, buffer) }
    }

    /// Late sound is dropped rather than queued, so it never lags the picture by more than this.
    private func open(_ gst: GStreamer) -> (whole: GStreamer.Object, source: GStreamer.Object)? {
        let input = "appsrc name=in is-live=true do-timestamp=true format=time max-time=80000000 leaky-type=downstream caps=\"\(soundCaps)\" ! audioconvert ! audioresample ! "
        do {
            let whole = try gst.has("pulsesink")
                ? gst.pipeline(input + "pulsesink buffer-time=60000 latency-time=10000 sync=false") : gst.pipeline(input + "autoaudiosink")
            guard let source = gst.element(whole, "in") else { throw ShellError("no input") }
            pipeline = (whole, source)
        } catch {
            Log.error("cannot play sound: \(error)")
            failed = true
        }
        return pipeline
    }

    private func rest() {
        guard playing, let pipeline, let gst = try? GStreamer.shared.get() else { return }
        _ = gst.setState(pipeline.whole, 2)
        playing = false
    }

    private func close() {
        guard let (whole, source) = pipeline, let gst = try? GStreamer.shared.get() else { return }
        _ = gst.setState(whole, 1)
        g_object_unref(source)
        g_object_unref(whole)
        (pipeline, playing) = (nil, false)
    }
}

/// Writes a device's screen, and its sound when it has some, to an MP4 file. As on the Mac the pictures are encoded again:
/// a device that turns goes on in another size, which one track cannot hold, so the video keeps the size it started at
/// and a picture of another shape is fitted into it with black bars.
final class ScreenRecorder: @unchecked Sendable {
    let url: URL
    private let gst: GStreamer
    private let pipeline: GStreamer.Object, video: GStreamer.Object, audio: GStreamer.Object?
    private let lock = NSLock()
    private var caps = ""
    private var last: VideoFrame?
    private var finished = false

    init(url: URL, first frame: VideoFrame, withAudio: Bool) throws {
        self.url = url
        gst = try GStreamer.shared.get()
        guard gst.has("mp4mux") else { throw ShellError("缺少保存 MP4 用的 gstreamer1.0-plugins-good。") }
        // Quality rather than a bit rate: pictures come only when the screen changes.
        let encoder = gst.has("x264enc") ? "x264enc tune=zerolatency speed-preset=veryfast pass=qual quantizer=20 key-int-max=240"
            : gst.has("openh264enc") ? "openh264enc bitrate=\(frame.width * frame.height * 4) gop-size=240" : ""
        guard !encoder.isEmpty else { throw ShellError("缺少录屏用的 H.264 编码器。请安装 gstreamer1.0-plugins-ugly。") }
        // The file's writer takes the tracks in turns and one may be still for long, so nothing limits what waits for it.
        let waiting = "queue max-size-buffers=0 max-size-bytes=0 max-size-time=0"
        var description = """
            appsrc name=video is-live=true do-timestamp=true format=time ! queue leaky=upstream max-size-buffers=30 max-size-bytes=0 max-size-time=0 \
            ! videoscale add-borders=true ! video/x-raw,width=\(max(2, frame.width & ~1)),height=\(max(2, frame.height & ~1)),pixel-aspect-ratio=1/1 \
            ! \(encoder) ! h264parse ! \(waiting) ! mux. mp4mux name=mux faststart=true ! filesink name=file
            """
        if withAudio {
            description += " appsrc name=audio is-live=true do-timestamp=true format=time caps=\"\(soundCaps)\" ! \(waiting)"
                + " ! audiorate tolerance=100000000 ! audioconvert ! avenc_aac bitrate=128000 ! aacparse ! \(waiting) ! mux."
        }
        pipeline = try gst.pipeline(description)
        guard let video = gst.element(pipeline, "video"), let file = gst.element(pipeline, "file") else { throw ShellError("无法开始录屏。") }
        self.video = video
        audio = withAudio ? gst.element(pipeline, "audio") : nil
        es_set_string(file, "location", url.path)
        g_object_unref(file)
        // It takes nothing before it runs.
        _ = gst.setState(pipeline, 4)
        push(frame)
    }

    func append(_ frame: VideoFrame) { lock.withLock { if !finished { push(frame) } } }

    func appendAudio(_ samples: Data) {
        lock.withLock {
            guard !finished, let audio, let buffer = samples.withUnsafeBytes({ gst.newBuffer($0.baseAddress!, $0.count) }) else { return }
            _ = gst.push(audio, buffer)
        }
    }

    private func push(_ frame: VideoFrame) {
        if frame.caps != caps, let parsed = gst.parseCaps(frame.caps) {
            caps = frame.caps
            gst.setCaps(video, parsed)
            gst.release(parsed)
        }
        last = frame
        if let buffer = gst.wrap(frame.bytes) { _ = gst.push(video, buffer) }
    }

    /// Completes the file; whether it was. Takes a moment, so not for the main thread unless the app is quitting.
    func finish() -> Bool {
        lock.withLock {
            guard !finished else { return false }
            finished = true
            // Pictures come only when the screen changes: without the last one again the video would end with that change.
            if let last { push(last) }
            last = nil
            _ = gst.end(video)
            if let audio { _ = gst.end(audio) }
            var complete = false
            if let bus = gst.bus(pipeline) {
                // GST_MESSAGE_EOS and GST_MESSAGE_ERROR.
                if let message = gst.message(bus, 10_000_000_000, 3) {
                    complete = gst.content(message) == nil
                    gst.release(message)
                }
                g_object_unref(bus)
            }
            _ = gst.setState(pipeline, 1)
            for object in [video, audio, pipeline].compactMap({ $0 }) { g_object_unref(object) }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if !complete || size == 0 {
                Log.error("the recording could not be completed (\(size) bytes)")
                try? FileManager.default.removeItem(at: url)
            }
            return complete && size > 0
        }
    }

    /// Saves what is on a device's screen.
    static func screenshot(_ name: String, serial: String) async throws -> URL {
        let png = try await Adb.screenshotPNG(serial: serial)
        guard let texture = png.withUnsafeBytes({ es_texture_decode($0.baseAddress, gsize($0.count)) }).map(Texture.init(taking:)) else {
            throw ShellError("设备没有给出图片")
        }
        // An app that forbids screenshots comes through black.
        guard !texture.isBlack else { throw ShellError("画面是全黑的：当前应用可能不允许截屏") }
        let url = file(name, "png")
        try png.write(to: url)
        return url
    }

    /// A new file in the folder the desktop keeps pictures or videos in.
    static func file(_ name: String, _ kind: String) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH.mm.ss"
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let special = g_get_user_special_dir(kind == "png" ? G_USER_DIRECTORY_PICTURES : G_USER_DIRECTORY_VIDEOS)
        let folder = special.map { URL(fileURLWithPath: String(cString: $0)) } ?? FileManager.default.homeDirectoryForCurrentUser
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(safe)_\(formatter.string(from: Date())).\(kind)")
    }
}
