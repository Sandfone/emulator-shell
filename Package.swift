// swift-tools-version: 6.0
import Foundation
import PackageDescription

/// The macOS SDK of the selected developer tools, for the link. SwiftPM links through clang with `--sysroot`,
/// from which clang does not read the SDK's version, so the binary records the deployment target (15.0) as the
/// SDK it was built with, and AppKit draws the app as it did on macOS 15. With `-isysroot` it records the SDK's.
let sdkPath: String? = {
    let developer = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
        ?? (try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link"))
    guard let developer else { return nil }
    return ["Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk", "SDKs/MacOSX.sdk"]
        .map { "\(developer)/\($0)" }
        .first { FileManager.default.fileExists(atPath: "\($0)/SDKSettings.json") }
}()

// One app per system from the same folder: the protocol, AVDs, adb and pairing are shared, windows are not. Linux
// leaves out the files listed here, the Mac `Linux/`.
#if os(Linux)
let excluded = [
    "AppDelegate", "ClipboardSync", "DeviceAudio", "DeviceChrome", "DeviceControls", "DeviceManager",
    "DeviceSession", "DeviceShellView", "DeviceSkin", "DeviceView", "FoldAnimation", "FramePipeline",
    "GuestLogWatch", "H264Decoder", "KeyMapping", "ManagerViews", "MorePanel", "NetworkControls", "PairingSheet", "PeerDiscovery",
    "PeerViews", "PhysicalDevices", "PhysicalMorePanel", "PhysicalViews", "RemoteHosts", "RemoteScripts",
    "RemoteShell", "RemoteViews", "ScreenRecorder", "SdkInstaller", "SdkOnboardingViews", "TvRemote",
    "ZoomAnimation", "main",
].map { "\($0).swift" }
let platformTargets: [Target] = [.systemLibrary(name: "CGtk", pkgConfig: "libadwaita-1", providers: [.apt(["libadwaita-1-dev"])])]
let platformDependencies: [Target.Dependency] = ["CGtk", .product(name: "Crypto", package: "swift-crypto")]
let platformPackages: [Package.Dependency] = [.package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"6.0.0")]
// Swift 6.1's libswiftObservation.so names a function for fatal threading errors that no library exports.
let linkerSettings: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "--allow-shlib-undefined"])]
#else
let excluded = ["Linux"]
let linkerSettings: [LinkerSetting] = sdkPath.map { [.unsafeFlags(["-Xclang-linker", "-isysroot", "-Xclang-linker", $0])] } ?? []
let platformTargets: [Target] = []
let platformDependencies: [Target.Dependency] = []
let platformPackages: [Package.Dependency] = []
#endif

let package = Package(
    name: "EmulatorShell",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/grpc/grpc-swift-2.git", from: "2.4.4"),
        .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", from: "2.11.0"),
        .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", from: "2.5.0"),
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.30.0"),
        // Already there for gRPC: certificates of our own for the connections between Emulator Shells.
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.29.0"),
    ] + platformPackages,
    targets: [
        .executableTarget(
            name: "EmulatorShell",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ] + platformDependencies,
            exclude: excluded,
            linkerSettings: linkerSettings,
            plugins: [
                .plugin(name: "GRPCProtobufGenerator", package: "grpc-swift-protobuf"),
            ]
        ),
        .testTarget(name: "EmulatorShellTests", dependencies: ["EmulatorShell"]),
    ] + platformTargets,
    swiftLanguageModes: [.v5]
)
