import AVFoundation
import CryptoKit
import Darwin
import Foundation

public struct TranscriptFileSignature: Equatable, Sendable {
    public var path: String
    public var dev: UInt64
    public var ino: UInt64
    public var ctimeSeconds: Int64
    public var ctimeNanoseconds: Int64
    public var mtimeSeconds: Int64
    public var mtimeNanoseconds: Int64
    public var size: Int64

    public static func from(_ info: stat, path: String) -> TranscriptFileSignature {
        TranscriptFileSignature(
            path: path,
            dev: UInt64(info.st_dev),
            ino: UInt64(info.st_ino),
            ctimeSeconds: Int64(info.st_ctimespec.tv_sec),
            ctimeNanoseconds: Int64(info.st_ctimespec.tv_nsec),
            mtimeSeconds: Int64(info.st_mtimespec.tv_sec),
            mtimeNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            size: Int64(info.st_size)
        )
    }

    public static func of(_ url: URL) -> TranscriptFileSignature? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return from(info, path: url.path)
    }
}

public final class TranscriptionLock {
    private let descriptor: Int32
    public init(_ path: URL, wait: Bool = false, shared: Bool = false) throws {
        descriptor = open(path.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw TranscriptionFailure("无法打开转写锁。") }
        if flock(descriptor, (shared ? LOCK_SH : LOCK_EX) | (wait ? 0 : LOCK_NB)) != 0 {
            close(descriptor)
            throw TranscriptionFailure("转写任务正在运行。")
        }
    }
    deinit { close(descriptor) }
    var inheritedHandle: FileHandle { FileHandle(fileDescriptor: descriptor, closeOnDealloc: false) }
}

public struct TranscriptionStore: Sendable {
    public let root: URL
    public init(root: URL? = nil) throws {
        self.root = root ?? ProcessInfo.processInfo.environment["MEETINGTAPE_TRANSCRIPTION_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MeetingTape/transcription")
        try Self.directory(self.root)
        try Self.directory(self.root.appendingPathComponent("tasks"))
    }
    public static func directory(_ path: URL) throws {
        var info = stat()
        if lstat(path.path, &info) != 0 {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard lstat(path.path, &info) == 0 else {
                throw TranscriptionFailure("转写目录必须由当前用户拥有且仅自己可访问。")
            }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw TranscriptionFailure("转写目录必须由当前用户拥有且仅自己可访问。")
        }
    }
    public func taskDirectory(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw TranscriptionFailure("无效转写任务 ID。") }
        return root.appendingPathComponent("tasks/" + id)
    }
    public func settings() throws -> TranscriptionSettings {
        let path = root.appendingPathComponent("settings.json")
        guard FileManager.default.fileExists(atPath: path.path) else { return TranscriptionSettings() }
        let value: TranscriptionSettings = try read(path)
        guard value.schemaVersion == 1 else { throw TranscriptionFailure("转写设置版本不兼容。") }
        return value
    }
    public func saveSettings(_ value: TranscriptionSettings) throws {
        guard !value.models.isEmpty, Set(value.models).count == value.models.count,
              ["low-memory", "standard"].contains(value.profile) else { throw TranscriptionFailure("请选择模型与有效版本。") }
        let lock = try TranscriptionLock(root.appendingPathComponent("settings.lock"), wait: true)
        defer { withExtendedLifetime(lock) {} }
        var current = try settings()
        current.models = value.models; current.automatic = value.automatic; current.profile = value.profile
        current.recognitionMode = value.recognitionMode
        try write(current, to: root.appendingPathComponent("settings.json"))
    }
    public func activate(_ installation: LocalInstallation) throws {
        let lock = try TranscriptionLock(root.appendingPathComponent("settings.lock"), wait: true)
        defer { withExtendedLifetime(lock) {} }
        var current = try settings(); current.installations[installation.family] = installation
        try write(current, to: root.appendingPathComponent("settings.json"))
    }
    public func task(_ id: String) throws -> TranscriptionTask {
        let value: TranscriptionTask = try read(taskDirectory(id).appendingPathComponent("task.json"))
        guard [1, 2].contains(value.schemaVersion), UUID(uuidString: value.id) == UUID(uuidString: id),
              value.duration.isFinite, value.duration > 0, value.duration <= 5 * 3600,
              !value.runs.isEmpty, Set(value.runs.map(\.model)).count == value.runs.count,
              value.runs.allSatisfy({ Set($0.sources.map(\.source)) == Set(value.recognitionMode.sources) }) else {
            throw TranscriptionFailure("转写任务版本或音源记录不兼容，原文件已保留。")
        }
        return value
    }
    public func save(_ task: TranscriptionTask) throws { try write(task, to: taskDirectory(task.id).appendingPathComponent("task.json")) }
    public func tasks() throws -> [TranscriptionTask] {
        try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("tasks"), includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .compactMap { try? task($0.lastPathComponent) }
            .sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt }
    }
    public func result(_ task: String, model: TranscriptModel) throws -> TranscriptResult {
        try resultWithSignatures(task, model: model).result
    }
    public func resultWithSignatures(_ task: String, model: TranscriptModel) throws -> (result: TranscriptResult, signatures: [TranscriptFileSignature?]) {
        let snapshot = try self.task(task)
        guard let run = snapshot.runs.first(where: { $0.model == model }) else { throw TranscriptionFailure("此任务没有所选模型。") }
        var segments: [TranscriptSegment] = []
        var unavailableSources: [TranscriptSource] = []
        var signatures: [TranscriptFileSignature?] = []
        signatures.reserveCapacity(run.sources.count * 2)
        var found = false
        for source in run.sources {
            var unavailable = false
            var loaded: TranscriptResult?
            for partial in [false, true] {
                let path = try resultPath(task, model: model, source: source.source, partial: partial)
                if loaded != nil {
                    signatures.append(TranscriptFileSignature.of(path))
                    continue
                }
                let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                if fd < 0 {
                    signatures.append(nil)
                    if !partial && source.state == .succeeded { unavailable = true }
                    continue
                }
                defer { close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0 else {
                    signatures.append(nil)
                    unavailable = true
                    continue
                }
                let signature = TranscriptFileSignature.from(info, path: path.path)
                signatures.append(signature)
                do {
                    guard info.st_size <= 32 * 1024 * 1024 else { throw TranscriptionFailure("转写数据过大。") }
                    let data = try Self.readAll(fd: fd, expectedSize: Int(info.st_size))
                    let value: TranscriptResult = partial
                        ? try JSONDecoder().decode(LocalProgress.self, from: data).result
                        : try JSONDecoder().decode(TranscriptResult.self, from: data)
                    guard value.model == model, value.revision == run.revision, Set(value.segments.map(\.id)).count == value.segments.count, value.segments.allSatisfy({
                        $0.source == source.source && $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start && $0.end <= snapshot.duration + 0.1
                    }) else { throw TranscriptionFailure("转写正文与音源记录不匹配，原文件已保留。") }
                    loaded = value
                } catch { unavailable = true }
            }
            if unavailable { unavailableSources.append(source.source) }
            if let loaded { found = true; segments.append(contentsOf: loaded.segments) }
        }
        guard found else { throw TranscriptionFailure("正文缺失或不可读取，原文件已保留。") }
        segments.sort { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
        let value = TranscriptResult(model: model, revision: run.revision, segments: segments, partial: run.state != .succeeded || !unavailableSources.isEmpty, unavailableSources: unavailableSources)
        return (value, signatures)
    }
    private static func readAll(fd: Int32, expectedSize: Int) throws -> Data {
        var data = Data()
        data.reserveCapacity(max(0, expectedSize))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw TranscriptionFailure("无法读取转写文件。") }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
            guard data.count <= 32 * 1024 * 1024 else { throw TranscriptionFailure("转写数据过大。") }
        }
        return data
    }
    static func resultPrefix(_ model: TranscriptModel, source: TranscriptSource) -> String {
        source == .merged ? model.rawValue : model.rawValue + "." + source.rawValue
    }
    public func resultPath(_ task: String, model: TranscriptModel, source: TranscriptSource, partial: Bool = false) throws -> URL {
        try taskDirectory(task).appendingPathComponent(Self.resultPrefix(model, source: source) + (partial ? ".partial.json" : ".json"))
    }
    public func touchChangeStamp() {
        let stampURL = root.appendingPathComponent(".change-stamp")
        let payload = Data("\(UUID().uuidString)\n".utf8)
        do {
            try payload.write(to: stampURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stampURL.path)
        } catch {}
    }
    public func write<T: Encodable>(_ value: T, to path: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        if path.deletingLastPathComponent().standardizedFileURL != root.standardizedFileURL {
            touchChangeStamp()
        }
    }
    public func read<T: Decodable>(_ path: URL) throws -> T {
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        guard let size = attributes[.size] as? NSNumber, size.intValue <= 32 * 1024 * 1024 else { throw TranscriptionFailure("转写数据过大。") }
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: path))
    }
    public static func fingerprint(_ path: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: path); defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public static func recordingActive() -> Bool {
        let path = ProcessInfo.processInfo.environment["MEETINGTAPE_STATE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MeetingTape")
        guard FileManager.default.fileExists(atPath: path.appendingPathComponent("session.lock").path) else { return false }
        if let lock = try? TranscriptionLock(path.appendingPathComponent("session.lock"), shared: true) { withExtendedLifetime(lock) {}; return false }
        return true
    }
}

public enum TranscriptionHelper {
    public static func executableURL() -> URL? {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/meetingtape")
        if FileManager.default.isExecutableFile(atPath: helper.path) {
            return helper
        }
        return Bundle.main.executableURL
    }
}
