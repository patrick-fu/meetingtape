import Darwin
import Foundation
import MeetingTapeCore
import MeetingTapeTranscription
import Observation

struct MinutesDraftKey: Codable, Hashable, Sendable {
    let sessionID: UUID
    let parentID: UUID

    init?(sessionID: String, parentID: String) {
        guard let session = UUID(uuidString: sessionID), let parent = UUID(uuidString: parentID) else { return nil }
        self.sessionID = session
        self.parentID = parent
    }
}

struct MinutesDraft: Codable, Equatable, Sendable {
    let body: String
    let revision: UUID
}

private actor MinutesDraftFiles {
    let directory: URL
    private let maxBytes = 16 * 1_048_576

    private struct Record: Codable {
        let key: MinutesDraftKey
        let draft: MinutesDraft
    }

    init(directory: URL) { self.directory = directory }

    func load(_ key: MinutesDraftKey) throws -> MinutesDraft? {
        let file = location(key)
        do {
            let info = try FileManager.default.attributesOfItem(atPath: file.path)
            guard info[.type] as? FileAttributeType == .typeRegular,
                  (info[.size] as? NSNumber)?.intValue ?? Int.max <= maxBytes else {
                throw TranscriptionFailure("草稿文件的类型或大小无效。")
            }
            let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
            guard record.key == key else { throw TranscriptionFailure("草稿属于其他会议或版本。") }
            return record.draft
        } catch let error as CocoaError where [.fileReadNoSuchFile, .fileNoSuchFile].contains(error.code) {
            return nil
        }
    }

    func write(_ draft: MinutesDraft?, key: MinutesDraftKey, replacing revision: UUID?) throws {
        try TranscriptionStore.directory(directory)
        let file = location(key)
        let lock = try TranscriptionLock(file.appendingPathExtension("lock"))
        defer { withExtendedLifetime(lock) {} }
        let current = try load(key)
        guard current?.revision == revision else {
            throw TranscriptionFailure("磁盘草稿已被其他进程更新，当前修改留在内存中。")
        }
        if let draft {
            let data = try JSONEncoder().encode(Record(key: key, draft: draft))
            guard data.count <= maxBytes else { throw TranscriptionFailure("草稿超出暂存上限。") }
            let temporary = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
            let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { try? FileManager.default.removeItem(at: temporary) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard Darwin.rename(temporary.path, file.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } else if current != nil {
            try FileManager.default.removeItem(at: file)
        }
    }

    private func location(_ key: MinutesDraftKey) -> URL {
        directory.appendingPathComponent("\(key.sessionID.uuidString.lowercased())-\(key.parentID.uuidString.lowercased()).json")
    }
}

@Observable @MainActor
final class MinutesDraftStore {
    private(set) var drafts: [MinutesDraftKey: MinutesDraft] = [:]
    private(set) var errors: [MinutesDraftKey: String] = [:]
    private(set) var restoring: Set<MinutesDraftKey> = []
    private var loaded: Set<MinutesDraftKey> = []
    @ObservationIgnored private var persisted: [MinutesDraftKey: UUID] = [:]
    @ObservationIgnored private var pending: [MinutesDraftKey: UUID] = [:]
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var writer: Task<Bool, Never>?
    @ObservationIgnored private let files: MinutesDraftFiles

    init(directory: URL? = nil) {
        let root = directory ?? AppStoragePaths.defaultLibraryDirectory().appendingPathComponent("MeetingMinutesDrafts")
        files = MinutesDraftFiles(directory: root)
    }

    var error: String? { errors.values.sorted().first }

    func isRestored(_ key: MinutesDraftKey) -> Bool { loaded.contains(key) }

    func restore(_ key: MinutesDraftKey) async {
        guard !loaded.contains(key), restoring.insert(key).inserted else { return }
        defer { restoring.remove(key) }
        do {
            let draft = try await files.load(key)
            drafts[key] = draft
            persisted[key] = draft?.revision
            loaded.insert(key)
            errors.removeValue(forKey: key)
        } catch {
            errors[key] = "草稿读取失败。\(error.localizedDescription)"
        }
    }

    func update(_ key: MinutesDraftKey, body: String) {
        guard loaded.contains(key), body != drafts[key]?.body else { return }
        let draft = MinutesDraft(body: body, revision: UUID())
        drafts[key] = draft
        pending[key] = draft.revision
        schedule()
    }

    func discard(_ key: MinutesDraftKey, revision: UUID) {
        guard drafts[key]?.revision == revision else { return }
        drafts.removeValue(forKey: key)
        pending[key] = UUID()
        schedule()
    }

    func flush() async -> Bool {
        debounce?.cancel()
        debounce = nil
        if let writer { _ = await writer.value }
        while !pending.isEmpty {
            if let writer {
                if !(await writer.value) { return false }
            } else {
                let work = Task { await self.writePending() }
                writer = work
                if !(await work.value) { return false }
            }
        }
        return true
    }

    private func schedule() {
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(220)) }
            catch { return }
            _ = await self?.flush()
        }
    }

    private func writePending() async -> Bool {
        defer { writer = nil }
        var attempted: [MinutesDraftKey: UUID] = [:]
        while let (key, revision) = pending.first(where: { attempted[$0.key] != $0.value }) {
            attempted[key] = revision
            let draft = drafts[key]
            do {
                try await files.write(draft, key: key, replacing: persisted[key])
                persisted[key] = draft?.revision
                if pending[key] == revision { pending.removeValue(forKey: key) }
                errors.removeValue(forKey: key)
            } catch {
                errors[key] = "草稿暂存失败。\(error.localizedDescription)"
            }
        }
        return pending.isEmpty
    }
}
