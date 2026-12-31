import CGtk
import Foundation

/// A decoded picture, as the texture GTK draws; textures may be made and let go of on any thread.
final class VideoFrame: @unchecked Sendable {
    let texture: OpaquePointer
    let width: Int, height: Int
    /// The same picture as GStreamer knows it, for recording.
    let bytes: OpaquePointer
    let caps: String

    /// Takes the texture and the bytes over.
    init(texture: OpaquePointer, bytes: OpaquePointer, width: Int, height: Int, colorimetry: String) {
        self.texture = texture
        self.bytes = bytes
        self.width = width
        self.height = height
        caps = "video/x-raw,format=I420,width=\(width),height=\(height),framerate=0/1,pixel-aspect-ratio=1/1"
            + (colorimetry.isEmpty ? "" : ",colorimetry=(string)\(colorimetry)")
    }

    deinit {
        g_object_unref(UnsafeMutableRawPointer(texture))
        g_bytes_unref(bytes)
    }
}

typealias ScrcpyFrame = VideoFrame
/// Microseconds on the device's clock: pictures are shown as they come.
typealias ScrcpyTime = Int64

struct HostClockMapper {
    mutating func hostTime(pts: Int64) -> ScrcpyTime { pts }
}

/// The few functions of GStreamer needed, looked up in the libraries as the app runs: every desktop has them, so
/// building needs no headers and a computer without them can still manage emulators.
struct GStreamer: @unchecked Sendable {
    typealias Object = UnsafeMutableRawPointer

    let launch: @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<GError>?>?) -> Object?
    let element: @convention(c) (Object, UnsafePointer<CChar>) -> Object?
    let setState: @convention(c) (Object, Int32) -> Int32
    let newBuffer: @convention(c) (UnsafeRawPointer, Int) -> Object?
    /// Takes the buffer over.
    let push: @convention(c) (Object, Object) -> Int32
    let pull: @convention(c) (Object, UInt64) -> Object?
    let buffer: @convention(c) (Object) -> Object?
    let caps: @convention(c) (Object) -> Object?
    let structure: @convention(c) (Object, UInt32) -> Object?
    let int: @convention(c) (Object, UnsafePointer<CChar>, UnsafeMutablePointer<Int32>) -> Int32
    let string: @convention(c) (Object, UnsafePointer<CChar>) -> UnsafePointer<CChar>?
    let size: @convention(c) (Object) -> Int
    let copy: @convention(c) (Object, Int, UnsafeMutableRawPointer, Int) -> Int
    let release: @convention(c) (Object) -> Void
    /// Shares the bytes.
    let wrap: @convention(c) (OpaquePointer) -> Object?
    let setCaps: @convention(c) (Object, Object) -> Void
    let parseCaps: @convention(c) (UnsafePointer<CChar>) -> Object?
    let end: @convention(c) (Object) -> Int32
    let bus: @convention(c) (Object) -> Object?
    /// The next message of these types, waited for so many nanoseconds.
    let message: @convention(c) (Object, UInt64, UInt32) -> Object?
    /// What a message says; nothing for one that the end was reached.
    let content: @convention(c) (Object) -> Object?
    let findFactory: @convention(c) (UnsafePointer<CChar>) -> Object?

    func has(_ element: String) -> Bool {
        guard let factory = findFactory(element) else { return false }
        g_object_unref(factory)
        return true
    }

    /// A pipeline from its description, not yet running.
    func pipeline(_ description: String) throws -> Object {
        var error: UnsafeMutablePointer<GError>?
        let pipeline = launch(description, &error)
        guard let error else {
            guard let pipeline else { throw ShellError("GStreamer 没有启动。") }
            return pipeline
        }
        defer { g_error_free(error) }
        if let pipeline { g_object_unref(pipeline) }
        throw ShellError(String(cString: error.pointee.message))
    }

    static let shared = Result { try GStreamer() }

    private init() throws {
        guard let library = dlopen("libgstapp-1.0.so.0", RTLD_NOW) else {
            throw ShellError("缺少播放视频用的 GStreamer。请安装 gstreamer1.0-plugins-base 和 gstreamer1.0-libav。")
        }
        func find<T>(_ name: String) throws -> T {
            guard let symbol = dlsym(library, name) else { throw ShellError("系统的 GStreamer 太旧，没有 \(name)。") }
            return unsafeBitCast(symbol, to: T.self)
        }
        launch = try find("gst_parse_launch")
        element = try find("gst_bin_get_by_name")
        setState = try find("gst_element_set_state")
        newBuffer = try find("gst_buffer_new_memdup")
        push = try find("gst_app_src_push_buffer")
        pull = try find("gst_app_sink_try_pull_sample")
        buffer = try find("gst_sample_get_buffer")
        caps = try find("gst_sample_get_caps")
        structure = try find("gst_caps_get_structure")
        int = try find("gst_structure_get_int")
        string = try find("gst_structure_get_string")
        size = try find("gst_buffer_get_size")
        copy = try find("gst_buffer_extract")
        release = try find("gst_mini_object_unref")
        wrap = try find("gst_buffer_new_wrapped_bytes")
        setCaps = try find("gst_app_src_set_caps")
        parseCaps = try find("gst_caps_from_string")
        end = try find("gst_app_src_end_of_stream")
        bus = try find("gst_element_get_bus")
        message = try find("gst_bus_timed_pop_filtered")
        content = try find("gst_message_get_structure")
        findFactory = try find("gst_element_factory_find")
        let start: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void = try find("gst_init")
        start(nil, nil)
    }
}

/// Decodes the H.264 stream with GStreamer. The pictures stay as the decoder makes them (Y, U and V planes); GTK turns
/// them into colours as it draws, on the graphics processor where there is one.
final class H264Decoder {
    private let gst: GStreamer
    private let pipeline: GStreamer.Object
    private let source: GStreamer.Object
    private let running = Running()
    /// The SPS and PPS, which go in front of the picture after them.
    private var parameters = Data()

    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        var isOn: Bool { lock.withLock { value } }
        func stop() { lock.withLock { value = false } }
    }

    init(output: @escaping (VideoFrame, Int64) -> Void) throws {
        gst = try GStreamer.shared.get()
        // Threads for the slices of a picture, not for pictures: those would hold each one back by several.
        let description = """
            appsrc name=in is-live=true format=time do-timestamp=true caps="video/x-h264,stream-format=byte-stream,alignment=au" \
            ! h264parse ! avdec_h264 thread-type=slice ! video/x-raw,format=I420 ! appsink name=out sync=false max-buffers=3 drop=true
            """
        let pipeline: GStreamer.Object
        do { pipeline = try gst.pipeline(description) } catch {
            Log.error("no H.264 decoder: \(error)")
            throw ShellError("缺少 H.264 解码器。请安装 gstreamer1.0-plugins-bad 和 gstreamer1.0-libav。")
        }
        guard let source = gst.element(pipeline, "in"), let sink = gst.element(pipeline, "out") else {
            throw ShellError("无法启动视频解码器。")
        }
        self.pipeline = pipeline
        self.source = source
        _ = gst.setState(pipeline, 4)
        let gst = self.gst, running = self.running
        nonisolated(unsafe) let deliver = output, end = sink, whole = pipeline, start = source
        Thread.detachNewThread {
            Thread.current.name = "decoder"
            while running.isOn {
                guard let sample = gst.pull(end, 100_000_000) else {
                    // At once when it has stopped after an error.
                    Thread.sleep(forTimeInterval: 0.002)
                    continue
                }
                if let frame = Self.frame(of: sample, gst) { deliver(frame, 0) }
                gst.release(sample)
            }
            _ = gst.setState(whole, 1)
            for object in [end, start, whole] { g_object_unref(object) }
        }
    }

    deinit { running.stop() }

    /// The stream goes on with new parameter sets, which the decoder follows by itself.
    func reset() {}

    func configure(_ data: Data) { parameters = data }

    func decode(_ data: Data, pts: Int64) {
        let packet = parameters + data
        parameters = Data()
        guard let buffer = packet.withUnsafeBytes({ gst.newBuffer($0.baseAddress!, $0.count) }) else { return }
        let result = gst.push(source, buffer)
        if result != 0 { Log.debug("the decoder refused a picture (\(result))") }
    }

    private static func frame(of sample: GStreamer.Object, _ gst: GStreamer) -> VideoFrame? {
        var width: Int32 = 0, height: Int32 = 0
        guard let buffer = gst.buffer(sample), let caps = gst.caps(sample), let format = gst.structure(caps, 0),
              gst.int(format, "width", &width) != 0, gst.int(format, "height", &height) != 0 else { return nil }
        // GStreamer's own layout of I420: rows of whole 4 bytes, an even number of them.
        func round4(_ value: Int) -> Int { (value + 3) & ~3 }
        let lines = (Int(height) + 1) & ~1
        let luma = round4(Int(width)), chroma = round4((Int(width) + 1) / 2)
        let size = luma * lines + chroma * lines
        guard gst.size(buffer) == size, let bytes = g_malloc(gsize(size)) else {
            Log.error("unexpected picture: \(width) × \(height) in \(gst.size(buffer)) bytes")
            return nil
        }
        _ = gst.copy(buffer, 0, bytes, size)
        let colours = gst.string(format, "colorimetry").map { String(cString: $0) } ?? ""
        var kept: OpaquePointer?
        guard let texture = es_i420_texture(bytes, gsize(size), &kept, width, height, gsize(luma), gsize(chroma), gsize(luma * lines),
                                            gsize(luma * lines + chroma * lines / 2), Self.matrix(colours), colours.hasPrefix("1:") ? 1 : 0)
        else { kept.map { g_bytes_unref($0) }; return nil }
        return VideoFrame(texture: texture, bytes: kept!, width: Int(width), height: Int(height), colorimetry: colours)
    }

    /// How the planes make up colours, as ITU-T H.273 numbers it, from GStreamer's "bt709" or "range:matrix:transfer:primaries".
    private static func matrix(_ colorimetry: String) -> UInt32 {
        let fields = colorimetry.split(separator: ":")
        return colorimetry == "bt709" || (fields.count == 4 && fields[1] == "3") ? 1 : 6
    }
}
