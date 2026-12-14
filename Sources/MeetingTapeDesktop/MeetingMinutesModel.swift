import MeetingTapeCore
import Observation
import Foundation
import MeetingTapeTranscription

struct MinutesRun: Codable, Sendable {
    var sessionID: String
    var state: String
    var queuedAt = Date()
    var startedAt: Date?
    var finishedAt: Date?
    var sourceFingerprint: String
    var provider: String
    var model: String
    var versionID: String?
    var message: String?
}

private struct MinutesRunFiles {
    private let directory: URL
    init() {
        directory = AppStoragePaths.defaultLibraryDirectory().appendingPathComponent("MeetingMinutesRuns")
    }
    func load(_ sessionID: String) throws -> MinutesRun? {
        let file = try path(sessionID)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 <= 65536 else { throw TranscriptionFailure("纪要执行记录过大。") }
        let run = try JSONDecoder().decode(MinutesRun.self, from: Data(contentsOf: file))
        guard run.sessionID == sessionID else { throw TranscriptionFailure("纪要执行记录与录音不匹配。") }
        return run
    }
    func save(_ run: MinutesRun) throws {
        try TranscriptionStore.directory(directory)
        let path = try path(run.sessionID)
        try JSONEncoder().encode(run).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
    private func path(_ sessionID: String) throws -> URL {
        guard let id = UUID(uuidString: sessionID) else { throw TranscriptionFailure("纪要的录音标识无效。") }
        return directory.appendingPathComponent(id.uuidString.lowercased() + ".json")
    }
}

@Observable @MainActor
final class MeetingMinutesModel {
    private(set) var revision = 0
    private(set) var busySessionIDs: Set<String> = []
    private(set) var savingSessions: Set<String> = []
    func beginSaving(_ sessionID: String) -> Bool {
        guard acceptingAutomatic, savingSessions.insert(sessionID).inserted else { return false }
        notifyBusyIfChanged()
        return true
    }
    func endSaving(_ sessionID: String) {
        savingSessions.remove(sessionID)
        notifyBusyIfChanged()
    }
    private(set) var errors: [String: String] = [:]
    @ObservationIgnored let store = MeetingMinutesStore()
    @ObservationIgnored let terms = ConfirmedTermStore()
    @ObservationIgnored private let runs = MinutesRunFiles()
    @ObservationIgnored var onBusyChange: (() -> Void)?
    @ObservationIgnored private var lastReportedBusy: Bool?
    @ObservationIgnored private var jobs: [String: Task<MeetingMinutesVersion, any Error>] = [:] { didSet { notifyBusyIfChanged() } }
    @ObservationIgnored private var considered: Set<String> = []
    @ObservationIgnored private var persistenceFailures: Set<String> = []
    @ObservationIgnored private var committingSessions: Set<String> = []
    @ObservationIgnored private let captions: LiveCaptionModel
    @ObservationIgnored private var preparations: [String: Task<Void, Never>] = [:] { didSet { notifyBusyIfChanged() } }
    @ObservationIgnored private(set) var acceptingAutomatic = true
    @ObservationIgnored var onRecordingCompleted: ((String, Bool) -> Void)?
    @ObservationIgnored private var preserving = false

    init(transcription: TranscriptionModel, captions: LiveCaptionModel) {
        self.captions = captions
        transcription.onTasksChange = { [weak self] tasks in self?.considerAutomatic(tasks) }
    }

    var busy: Bool { !jobs.isEmpty || !preparations.isEmpty || !savingSessions.isEmpty }
    private func notifyBusyIfChanged() {
        let current = busy
        guard lastReportedBusy != current else { return }
        lastReportedBusy = current
        onBusyChange?()
    }
    func lastRun(_ sessionID: String) throws -> MinutesRun? {
        guard var run = try runs.load(sessionID) else { return nil }
        if jobs[sessionID] == nil, preparations[sessionID] == nil, ["queued", "running"].contains(run.state) {
            run.state = "interrupted"; run.finishedAt = Date(); try runs.save(run)
        }
        return run
    }
    func refresh() { revision += 1 }

    func generate(sessionID: String, parentID: String? = nil) async throws -> MeetingMinutesVersion {
        if let job = jobs[sessionID] { return try await job.value }
        let settings = try TextModelConfiguration().load()
        guard settings.configured else { throw TranscriptionFailure("请先在设置中选择纪要模型。") }
        let sources = try MeetingMinutesSources.load(sessionID)
        guard !sources.citations.isEmpty else { throw TranscriptionFailure("还没有可用于生成纪要的转写正文。") }
        let fingerprint = try MeetingMinutesGenerator.fingerprint(sources.citations)
        let queued = MinutesRun(sessionID: sessionID, state: "queued", sourceFingerprint: fingerprint, provider: settings.provider.rawValue, model: settings.connection.model)
        try runs.save(queued)
        errors.removeValue(forKey: sessionID); persistenceFailures.remove(sessionID)
        let previous = Array(jobs.values)
        busySessionIDs.insert(sessionID)
        let job = Task { [self] in
            var run = queued
            do {
                for previous in previous { _ = try? await previous.value }
                try Task.checkCancellation()
                run.state = "running"; run.startedAt = Date(); try runs.save(run)
                let glossary = try terms.effective(recordingID: sessionID)
                let version = try await MeetingMinutesGenerator.generate(sessionID: sessionID, citations: sources.citations, partial: sources.partial, provider: settings.provider.rawValue, model: settings.connection.model, language: settings.language, confirmedTerms: glossary.terms, missingIntervals: sources.missingIntervals) { system, user in
                    try await TextModelClient.generate(system: system, user: user, settings: settings)
                }
                try Task.checkCancellation()
                committingSessions.insert(sessionID)
                defer { committingSessions.remove(sessionID) }
                let stored = try await store.append(version, parentID: parentID)
                run.state = "succeeded"; run.versionID = stored.id; run.finishedAt = Date()
                try runs.save(run)
                return stored
            } catch {
                if Task.isCancelled { throw CancellationError() }
                run.state = error is CancellationError ? "interrupted" : "failed"
                run.message = error.localizedDescription; run.finishedAt = Date()
                do { try runs.save(run) }
                catch { persistenceFailures.insert(sessionID) }
                throw error
            }
        }
        jobs[sessionID] = job
        defer { jobs.removeValue(forKey: sessionID); busySessionIDs.remove(sessionID); revision += 1 }
        do { return try await job.value }
        catch is CancellationError { errors.removeValue(forKey: sessionID); throw CancellationError() }
        catch { errors[sessionID] = error.localizedDescription; throw error }
    }

    func edit(sessionID: String, body: String, parentID: String, draftRevision: UUID? = nil) async throws -> MeetingMinutesVersion {
        let version = try await store.edit(sessionID: sessionID, body: body, parentID: parentID, draftRevision: draftRevision)
        revision += 1
        return version
    }

    func relinkCitation(sessionID: String, parentID: String, index: Int, to citation: TranscriptCitation) async throws -> MeetingMinutesVersion {
        let version = try await store.relinkCitation(sessionID: sessionID, parentID: parentID, index: index, to: citation)
        revision += 1
        return version
    }

    @discardableResult func cancel(_ sessionID: String) -> Bool {
        guard jobs[sessionID] != nil || preparations[sessionID] != nil else { return true }
        guard !committingSessions.contains(sessionID) else { errors[sessionID] = "纪要正在保存。"; return false }
        do {
            guard var run = try runs.load(sessionID) else { throw TranscriptionFailure("纪要执行记录不存在。") }
            guard ["queued", "running"].contains(run.state) else { return true }
            run.state = "interrupted"; run.finishedAt = Date(); try runs.save(run)
            preparations[sessionID]?.cancel(); jobs[sessionID]?.cancel(); return true
        } catch { errors[sessionID] = error.localizedDescription; persistenceFailures.insert(sessionID); return false }
    }

    func prepareForExit(preserve: Bool) -> Bool {
        acceptingAutomatic = false
        preserving = preserve
        if preserve {
            var saved = true
            for sessionID in Set(jobs.keys).union(preparations.keys) { if !cancel(sessionID) { saved = false } }
            return saved
        }
        return true
    }

    func resumeAfterCancelledExit() { acceptingAutomatic = true; preserving = false }

    func finish(preserve: Bool) async -> Bool {
        let prepared = prepareForExit(preserve: preserve)
        if preserve { return prepared }
        for preparation in Array(preparations.values) { await preparation.value }
        for job in Array(jobs.values) { _ = try? await job.value }
        return prepared && persistenceFailures.isEmpty
    }

    func recordingCompleted(sessionID: String, at date: Date) {
        onRecordingCompleted?(sessionID, acceptingAutomatic)
        guard acceptingAutomatic, let settings = try? TextModelConfiguration().load(), settings.automatic,
              settings.configured, let since = settings.automaticSince, date >= since,
              (try? TranscriptionStore().settings().automatic) == false else { return }
        prepareAutomatic(sessionID, settings: settings)
    }

    private func considerAutomatic(_ tasks: [TranscriptionTask]) {
        guard acceptingAutomatic, let settings = try? TextModelConfiguration().load(), settings.automatic, settings.configured, let since = settings.automaticSince else { return }
        let eligible = tasks.filter { $0.finished && $0.sessionID != nil && (ISO8601Timestamp.date(from: $0.createdAt) ?? .distantPast) >= since }
        for id in Set(eligible.compactMap(\.sessionID)) where !considered.contains(id) && jobs[id] == nil {
            guard !tasks.contains(where: { $0.sessionID == id && !$0.finished }) else { continue }
            prepareAutomatic(id, settings: settings)
        }
    }

    private func prepareAutomatic(_ sessionID: String, settings: TextModelSettings) {
        guard !considered.contains(sessionID), preparations[sessionID] == nil, jobs[sessionID] == nil else { return }
        considered.insert(sessionID)
        do {
            guard try runs.load(sessionID) == nil, try store.readSnapshot(sessionID: sessionID).isEmpty else { return }
            try runs.save(MinutesRun(sessionID: sessionID, state: "queued", sourceFingerprint: "", provider: settings.provider.rawValue, model: settings.connection.model))
        } catch { errors[sessionID] = error.localizedDescription; revision += 1; return }
        busySessionIDs.insert(sessionID)
        preparations[sessionID] = Task {
            defer { preparations.removeValue(forKey: sessionID); busySessionIDs.remove(sessionID); revision += 1 }
            do {
                try await captions.waitForSources(sessionID)
                try Task.checkCancellation()
                guard !preserving else { return }
                let current = try TextModelConfiguration().load()
                guard current.automatic, current.configured else { _ = cancel(sessionID); return }
                _ = try await generate(sessionID: sessionID)
            } catch is CancellationError { }
            catch {
                if var run = try? runs.load(sessionID), ["queued", "running"].contains(run.state) {
                    run.state = "failed"; run.message = error.localizedDescription; run.finishedAt = Date()
                    do { try runs.save(run) } catch { persistenceFailures.insert(sessionID) }
                }
                errors[sessionID] = error.localizedDescription; revision += 1
            }
        }
        revision += 1
    }
}

struct MinutesReviewSources: Sendable {
    let current: [TranscriptCitation]
    let currentByID: [String: TranscriptCitation]

    init(item: RecordingItem, task: TranscriptionTask?) throws {
        let active = try MeetingMinutesSources.forReview(item.snapshot.sessionID, recordingPath: item.id,
                                                        legacyTaskIDs: item.legacyTaskIDs ?? [], expected: task).citations
        let mainID = task.map { $0.id + ":" + $0.primaryModel.rawValue }
        let preferred = active.filter { $0.versionID == mainID }
        current = preferred.isEmpty ? active : preferred
        currentByID = Dictionary(active.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func alternatives(for old: TranscriptCitation) -> [TranscriptCitation] {
        let candidates = current.filter {
            $0.source == old.source && $0.start <= old.end && old.start <= $0.end
        }.sorted {
            let first = abs($0.start - old.start) + abs($0.end - old.end)
            let second = abs($1.start - old.start) + abs($1.end - old.end)
            if first == second {
                if $0.start == $1.start { return $0.id < $1.id }
                return $0.start < $1.start
            }
            return first < second
        }
        if candidates.isEmpty, let original = currentByID[old.id] { return [original] }
        return Array(candidates.prefix(5))
    }
}
