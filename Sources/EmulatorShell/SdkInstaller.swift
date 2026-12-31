#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import Observation

/// Installs the SDK parts this app needs (cmdline-tools, the emulator, platform-tools) into the default SDK
/// folder, from the zips Google's SDK repository lists, as sdkmanager would lay them out: each in its folder
/// with the `package.xml` sdkmanager writes, so sdkmanager and Android Studio see them as installed.
@MainActor
@Observable
final class SdkInstaller {
    struct Component: Identifiable, Equatable {
        enum Status: Equatable {
            case pending, installed, installing, failed(String)
            /// Bytes so far, and bytes a second when known.
            case downloading(received: Int64, speed: Double?)
        }

        /// The repository path, e.g. `cmdline-tools;latest`.
        let id: String
        let title: String
        let detail: String
        var status: Status = .pending
        var archive: Archive?

        /// Where it goes in the SDK folder.
        var folder: String { id.replacingOccurrences(of: ";", with: "/") }
    }

    /// One download from the repository, for this computer.
    struct Archive: Equatable {
        let url: URL
        let size: Int64
        let sha1: String
        let revision: [String]
        let displayName: String
        let license: String
        let typeDetails: String
    }

    enum Phase: Equatable { case idle, installing, failed, done }

    /// `EMULATOR_SHELL_SDK_REPOSITORY` names another one, for trying the installer without downloading an SDK.
    static let repository = URL(string: ProcessInfo.processInfo.environment["EMULATOR_SHELL_SDK_REPOSITORY"]
        ?? "https://dl.google.com/android/repository/repository2-3.xml")!

    private(set) var components: [Component] = [
        Component(id: "cmdline-tools;latest", title: "命令行工具", detail: "cmdline-tools，新建设备和下载系统镜像用"),
        Component(id: "emulator", title: "模拟器", detail: "emulator"),
        Component(id: "platform-tools", title: "平台工具", detail: "platform-tools，连接手机用的 adb"),
    ]
    private(set) var phase: Phase = .idle
    private(set) var loadingManifest = false
    /// Why the list of downloads could not be read.
    private(set) var manifestError: String?
    /// License texts by id, from the repository.
    private(set) var licenses: [String: String] = [:]
    /// Called once every part is in place.
    @ObservationIgnored var onInstalled: (() -> Void)?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastSample: (time: Date, bytes: Int64)?
    /// The parts this run downloads, for the overall progress and "第 2 步，共 3 步".
    private var runParts: [String] = []

    /// Where everything goes: the default folder, which `Sdk.root` falls back to.
    var target: URL { Sdk.defaultRoot }

    init() {
        refreshStatuses()
    }

    var isInstalling: Bool { phase == .installing }
    var hasManifest: Bool { components.allSatisfy { $0.archive != nil } }

    /// Bytes still to download, once the repository has been read.
    var remainingBytes: Int64? {
        guard hasManifest else { return nil }
        return components.filter { $0.status != .installed }.reduce(0) { $0 + ($1.archive?.size ?? 0) }
    }

    /// 0...1 over the parts this run downloads, counting a part being unpacked as done.
    var overallProgress: Double {
        let todo = components.filter { runParts.contains($0.id) }
        let total = todo.reduce(Int64(0)) { $0 + ($1.archive?.size ?? 0) }
        guard total > 0 else { return 0 }
        let done = todo.reduce(Int64(0)) { sum, component in
            switch component.status {
            case .installed, .installing: sum + (component.archive?.size ?? 0)
            case let .downloading(received, _): sum + received
            default: sum
            }
        }
        return min(1, Double(done) / Double(total))
    }

    func refreshStatuses() {
        guard !isInstalling else { return }
        for index in components.indices {
            let installed = FileManager.default.fileExists(atPath: target.appendingPathComponent(components[index].folder).appendingPathComponent("source.properties").path)
            if installed {
                if components[index].status != .installed { components[index].status = .installed }
            } else if components[index].status == .installed {
                components[index].status = .pending
            }
        }
    }

    // MARK: - Repository

    /// Reads which zips to download and their sizes (for the page and the license link).
    func loadManifest() {
        guard !loadingManifest, !hasManifest else { return }
        Task { await fetchManifest() }
    }

    private func fetchManifest() async {
        guard !hasManifest else { return }
        loadingManifest = true
        defer { loadingManifest = false }
        do {
            try parse(try await Download.data(from: Self.repository))
            manifestError = nil
        } catch {
            Log.error("cannot read the SDK repository: \(error)")
            manifestError = Self.describe(error)
        }
    }

    private func parse(_ data: Data) throws {
        let document = try XMLDocument(data: data)
        func elements(_ path: String, in node: XMLNode) -> [XMLElement] {
            ((try? node.nodes(forXPath: path)) ?? []).compactMap { $0 as? XMLElement }
        }
        func text(_ path: String, in node: XMLNode) -> String? {
            elements(path, in: node).first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for license in elements("//license", in: document) {
            if let id = license.attribute(forName: "id")?.stringValue { licenses[id] = license.stringValue }
        }
        let stable = elements("//channel", in: document).first { $0.stringValue == "stable" }?.attribute(forName: "id")?.stringValue ?? "channel-0"
        #if os(macOS)
        let system = "macosx"
        #else
        let system = "linux"
        #endif
        #if arch(arm64)
        let arch = "aarch64"
        #else
        let arch = "x64"
        #endif
        for index in components.indices {
            let id = components[index].id
            let package = elements("//remotePackage", in: document).first {
                $0.attribute(forName: "path")?.stringValue == id
                    && (elements("channelRef", in: $0).first?.attribute(forName: "ref")?.stringValue ?? stable) == stable
            }
            guard let package else { throw InstallError("SDK 仓库里没有 \(id)") }
            let archive = elements("archives/archive", in: package).first {
                text("host-os", in: $0) == system && [nil, arch].contains(text("host-arch", in: $0))
            }
            guard let archive, let name = text("complete/url", in: archive), let url = URL(string: name, relativeTo: Self.repository),
                  let size = text("complete/size", in: archive).flatMap({ Int64($0) }), let sha1 = text("complete/checksum", in: archive)
            else { throw InstallError("SDK 仓库里没有适用于\(HostPlatform.computer)的 \(id)") }
            let revision = ["major", "minor", "micro", "preview"].compactMap { text("revision/\($0)", in: package) }
            let typeDetails = elements("type-details", in: package).first?
                .attribute(forName: "xsi:type")?.stringValue?.split(separator: ":").last.map(String.init) ?? "genericDetailsType"
            components[index].archive = Archive(
                url: url.absoluteURL, size: size, sha1: sha1.lowercased(), revision: revision,
                displayName: text("display-name", in: package) ?? id,
                license: elements("uses-license", in: package).first?.attribute(forName: "ref")?.stringValue ?? "android-sdk-license",
                typeDetails: typeDetails)
        }
    }

    // MARK: - Installing

    /// (current, total) steps of this run, counting from 1.
    var step: (current: Int, total: Int) {
        let todo = components.filter { runParts.contains($0.id) }
        let done = todo.filter { $0.status == .installed }.count
        return (min(done + 1, max(todo.count, 1)), todo.count)
    }

    func install() {
        guard !isInstalling else { return }
        phase = .installing
        runParts = components.filter { $0.status != .installed }.map(\.id)
        for index in components.indices where components[index].status != .installed {
            components[index].status = .pending
        }
        task = Task { await run() }
    }

    /// Stops the download; parts already in place stay.
    func cancel() {
        task?.cancel()
    }

    private func run() async {
        await fetchManifest()
        guard hasManifest else {
            phase = .failed
            if let index = components.firstIndex(where: { $0.status != .installed }) {
                components[index].status = .failed(manifestError ?? "读不到 SDK 仓库")
            }
            return
        }
        for index in components.indices where components[index].status != .installed {
            do {
                try await install(index)
                components[index].status = .installed
            } catch is CancellationError {
                reset()
                return
            } catch {
                // A stopped download has an error of its own.
                if Task.isCancelled { return reset() }
                Log.error("cannot install \(components[index].id): \(error)")
                components[index].status = .failed(Self.describe(error))
                phase = .failed
                return
            }
        }
        try? FileManager.default.removeItem(at: target.appendingPathComponent(".emulator-shell-install"))
        phase = .done
        onInstalled?()
    }

    private func reset() {
        for index in components.indices where components[index].status != .installed {
            components[index].status = .pending
        }
        phase = .idle
    }

    private func install(_ index: Int) async throws {
        let component = components[index]
        guard let archive = component.archive else { throw InstallError("没有 \(component.id) 的下载地址") }
        let fileManager = FileManager.default
        // A scratch folder in the SDK folder, so the unpacked part is moved into place without copying.
        let work = target.appendingPathComponent(".emulator-shell-install/\(UUID().uuidString)")
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }

        components[index].status = .downloading(received: 0, speed: nil)
        lastSample = nil
        let zip = work.appendingPathComponent(archive.url.lastPathComponent)
        try await Download.file(from: archive.url, to: zip) { [weak self] received in
            Task { @MainActor in self?.downloaded(received, index: index) }
        }
        try Task.checkCancellation()

        components[index].status = .installing
        guard try await Self.sha1(of: zip) == archive.sha1 else { throw InstallError("下载的文件校验不通过，请重试") }
        let unpacked = work.appendingPathComponent("unpacked")
        try await Self.unzip(zip, into: unpacked)
        let top = try fileManager.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: nil)
            .filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "__MACOSX" }
        guard top.count == 1, let content = top.first else { throw InstallError("\(component.id) 的压缩包结构不对") }
        try Self.packageXml(for: archive, path: component.id, license: licenses[archive.license] ?? "")
            .write(to: content.appendingPathComponent("package.xml"), atomically: true, encoding: .utf8)

        let destination = target.appendingPathComponent(component.folder)
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Something half there (no source.properties) goes to the Trash rather than being overwritten.
        if fileManager.fileExists(atPath: destination.path) {
            try moveToTrash(destination)
        }
        try fileManager.moveItem(at: content, to: destination)
    }

    private func downloaded(_ received: Int64, index: Int) {
        guard case let .downloading(_, oldSpeed) = components[index].status else { return }
        let now = Date()
        var speed = oldSpeed
        if let last = lastSample {
            let interval = now.timeIntervalSince(last.time)
            guard interval >= 0.5 else { return }
            let current = Double(received - last.bytes) / interval
            speed = oldSpeed.map { $0 * 0.7 + current * 0.3 } ?? current
        }
        lastSample = (now, received)
        components[index].status = .downloading(received: received, speed: speed)
    }

    // MARK: - Helpers

    /// The `package.xml` sdkmanager leaves in each package it installs.
    static func packageXml(for archive: Archive, path: String, license: String) -> String {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        let revision = zip(["major", "minor", "micro", "preview"], archive.revision)
            .map { "      <\($0)>\($1)</\($0)>" }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <ns2:repository xmlns:ns2="http://schemas.android.com/repository/android/common/02" xmlns:ns5="http://schemas.android.com/repository/android/generic/02">
          <license id="\(archive.license)" type="text">\(escape(license))</license>
          <localPackage path="\(path)" obsolete="false">
            <type-details xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:type="ns5:\(archive.typeDetails)" />
            <revision>
        \(revision)
            </revision>
            <display-name>\(escape(archive.displayName))</display-name>
            <uses-license ref="\(archive.license)" />
          </localPackage>
        </ns2:repository>

        """
    }

    private static func sha1(of file: URL) async throws -> String {
        try await Task.detached {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hash = Insecure.SHA1()
            while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
                try Task.checkCancellation()
                hash.update(data: chunk)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }

    /// `unzip` keeps the executable bits and symbolic links the emulator's zip relies on.
    private static func unzip(_ zip: URL, into folder: URL) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-q", "-o", zip.path, "-d", folder.path]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { process in
                    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    try? errors.fileHandleForReading.close()
                    if process.terminationStatus == 0 {
                        continuation.resume()
                    } else if process.terminationReason == .uncaughtSignal {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: InstallError("解压失败：\(message.trimmingCharacters(in: .whitespacesAndNewlines))"))
                    }
                }
                do { try process.run() } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            process.terminate()
        }
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? InstallError { return error.message }
        #if canImport(Darwin)
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet: return "没有网络连接"
            case .networkConnectionLost: return "网络连接中断"
            case .timedOut: return "连接超时"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return "连不上 dl.google.com"
            default: return error.localizedDescription
            }
        }
        #endif
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError { return "磁盘空间不足" }
        return error.localizedDescription
    }
}

struct InstallError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

#if canImport(Darwin)
private func moveToTrash(_ url: URL) throws { try FileManager.default.trashItem(at: url, resultingItemURL: nil) }

/// A download to a file, reporting the bytes received so far. Cancelling the task stops it.
private final class Download: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let progress: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?
    private var statusError: Error?

    private init(destination: URL, progress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    static func data(from url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw InstallError("SDK 仓库返回了 HTTP \(http.statusCode)") }
        return data
    }

    static func file(from url: URL, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let download = Download(destination: destination, progress: progress)
        let session = URLSession(configuration: .default, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                download.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is gone once this returns, so it moves now.
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            statusError = InstallError("下载失败：HTTP \(http.statusCode)")
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error ?? statusError ?? moveError {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
        continuation = nil
    }
}
#else
/// Downloads with curl: Foundation's networking would have to be linked in with a libcurl of its own.
private enum Download {
    static func data(from url: URL) async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("emulator-shell-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try await self.file(from: url, to: file) { _ in }
        return try Data(contentsOf: file)
    }

    static func file(from url: URL, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = ["--fail", "--silent", "--location", "--proto", "=https,file", "--connect-timeout", "20",
                             "--speed-time", "60", "--speed-limit", "1", "--output", destination.path, url.absoluteString]
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let watch = Task.detached {
            while !Task.isCancelled {
                try? await Task.pause(for: .milliseconds(500))
                if let size = try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int { progress(Int64(size)) }
            }
        }
        defer { watch.cancel() }
        let status = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch { continuation.resume(throwing: InstallError("缺少下载用的 curl")) }
            }
        } onCancel: { if process.isRunning { process.terminate() } }
        try Task.checkCancellation()
        // curl's exit codes.
        switch status {
        case 0: return
        case 6, 7: throw InstallError("连不上 \(url.host ?? "下载服务器")")
        case 22: throw InstallError("服务器拒绝了下载")
        case 23: throw InstallError("写入失败，磁盘空间可能不足")
        case 28: throw InstallError("连接超时")
        case 18, 52, 55, 56: throw InstallError("网络连接中断")
        default: throw InstallError("下载失败（curl \(status)）")
        }
    }
}
#endif
