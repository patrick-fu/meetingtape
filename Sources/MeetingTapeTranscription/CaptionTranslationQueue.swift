import Foundation

public enum CaptionTranslationJobState: String, Codable, Sendable {
    case queued, running, succeeded, failed, superseded, interrupted
    public var unfinished: Bool { self == .queued || self == .running || self == .interrupted || self == .failed }
}

public struct CaptionTranslationAttempt: Codable, Sendable, Equatable, Identifiable {
    public var id = UUID().uuidString.lowercased()
    public var startedAt: Date
    public var finishedAt: Date?
    public var queueSeconds: Double
    public var executionSeconds: Double?
    public var state: String = "running"
    public var usage: [String: Int]?
    public var producerID: String?
    public var receivedUptime: Double?
    public var displayedUptime: Double?
    public var displayedAt: Date?
    public var throttleSeconds: Double?
    public var retryWaitSeconds: Double?
}

public struct CaptionTranslationJob: Codable, Sendable, Equatable, Identifiable {
    public var id = UUID().uuidString.lowercased()
    public var versionID: String?
    public var runID: String
    public var segmentID: String
    public var revision: Int
    public var source: TranscriptSource
    public var input: String
    public var final: Bool
    public var targetLanguage: String
    public var provider: SubtitleTranslationProvider
    public var glossary: [String: String]?
    public var state: CaptionTranslationJobState = .queued
    public var queuedAt = Date()
    public var readyAt = Date()
    public var attempts: [CaptionTranslationAttempt] = []
    public var result: CaptionTranslation?
    public var message: String?
}

public struct CaptionTranslationVersion: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var parentID: String?
    public var createdAt = Date()
    public var segments: [LiveCaptionSegment]
    public var title: String
}

public struct TranslationFailure: LocalizedError, Sendable {
    public var message: String
    public var transient: Bool
    public var errorDescription: String? { message }
    public init(_ message: String, transient: Bool = false) { self.message = message; self.transient = transient }
    static func canRetry(_ error: any Error) -> Bool {
        if let failure = error as? TranslationFailure { return failure.transient }
        guard let error = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(error.code)
    }
}

public actor CaptionTranslationQueue {
    private let sessionID: String
    private let store: LiveCaptionStore
    private let translator: @Sendable (CaptionTranslationJob) async throws -> CaptionTranslation
    private var update: @Sendable (LiveCaptionArchive) async -> Void
    public nonisolated let runID = UUID().uuidString.lowercased()
    private var worker: Task<Void, Never>?
    private var request: Task<CaptionTranslation, any Error>?
    private var activeJobID: String?
    private var lastDraft: ContinuousClock.Instant?
    private var stopped = false
    private var wakeRevision = 0
    private var persistenceFailure: String?
    private var throttleWaits: [String: Double] = [:]

    public init(sessionID: String, store: LiveCaptionStore, translator: CaptionTranslate? = nil, update: @escaping @Sendable (LiveCaptionArchive) async -> Void = { _ in }) {
        self.sessionID = sessionID; self.store = store; self.update = update
        if let translator { self.translator = { try await translator($0.input, $0.targetLanguage, $0.provider) } }
        else { self.translator = { try await TextTranslation.translate($0.input, target: $0.targetLanguage, provider: $0.provider, credential: nil, requestID: $0.attempts.last?.id, glossary: $0.glossary ?? [:]) } }
    }

    func observe(_ update: @escaping @Sendable (LiveCaptionArchive) async -> Void) { self.update = update }

    func receive(mode: RecognitionMode, connection: CaptionConnection, segments: [LiveCaptionSegment], observations: [CaptionRecognitionObservation] = [], inputs: [LiveCaptionSegment], options: SubtitleOptions) async throws -> LiveCaptionArchive {
        guard !stopped else { throw CancellationError() }
        let value = try await store.updateConnection(sessionID, mode: mode, connection: connection, segments: segments, observations: observations, translationInputs: inputs, options: options, runID: runID)
        wakeRevision += 1
        if let activeJobID, value.translationJobs.first(where: { $0.id == activeJobID })?.state == .superseded { request?.cancel() }
        await update(value)
        startWorker()
        return value
    }

    @discardableResult public func complete(parentID: String? = nil, operationID: String = UUID().uuidString.lowercased(), includeCompleted: Bool = false) async throws -> String {
        guard !stopped else { throw CancellationError() }
        let value = try await store.beginTranslationCompletion(sessionID, parentID: parentID, operationID: operationID, runID: runID, includeCompleted: includeCompleted)
        persistenceFailure = nil
        wakeRevision += 1
        await update(value)
        startWorker()
        return operationID
    }

    public func drain() async throws {
        while let worker { await worker.value }
        if let persistenceFailure { throw TranslationFailure(persistenceFailure) }
        try await store.flush(sessionID)
    }

    public func preserveUnfinished() async throws {
        stopped = true
        let value = try await store.interruptTranslations(sessionID, runID: runID)
        request?.cancel()
        await update(value)
    }

    private func startWorker() {
        guard !stopped, worker == nil else { return }
        worker = Task { await self.work() }
    }

    private func work() async {
        defer { worker = nil; request = nil; activeJobID = nil }
        while !stopped {
            do {
                let observedWake = wakeRevision
                guard let archive = try await store.load(sessionID) else { return }
                let pending = archive.translationJobs.filter { $0.runID == runID && $0.state == .queued }
                let pendingIDs = Set(pending.map(\.id))
                throttleWaits = throttleWaits.filter { pendingIDs.contains($0.key) }
                if pending.isEmpty { if observedWake != wakeRevision { continue }; return }
                let now = Date()
                let draftReady = lastDraft.map { $0.duration(to: .now) >= .seconds(1) } ?? true
                let ready = pending.filter { $0.readyAt <= now && ($0.final || draftReady) }
                guard let next = ready.sorted(by: { $0.final != $1.final ? $0.final : $0.queuedAt < $1.queuedAt }).first else {
                    let blocked = pending.filter { !$0.final && $0.readyAt <= now && !draftReady }.map(\.id)
                    let waited = ContinuousClock.now
                    try await Task.sleep(for: .milliseconds(50))
                    let elapsed = waited.duration(to: .now).secondsValue
                    for id in blocked { throttleWaits[id, default: 0] += elapsed }
                    continue
                }
                guard let job = try await store.startTranslation(sessionID, id: next.id, runID: runID, throttleSeconds: throttleWaits.removeValue(forKey: next.id) ?? 0) else { continue }
                if !job.final { lastDraft = .now }
                activeJobID = job.id
                let translator = self.translator
                let began = ContinuousClock.now
                let task = Task { try await translator(job) }
                request = task
                do {
                    var response = try await task.value
                    let receivedAt = Date(), receivedUptime = ProcessInfo.processInfo.systemUptime
                    if response.state == .sameLanguage { response.text = job.input }
                    let elapsed = began.duration(to: .now).secondsValue
                    let value = try await store.finishTranslation(sessionID, job: job, response: response, elapsed: elapsed, receivedAt: receivedAt, receivedUptime: receivedUptime)
                    await update(value)
                } catch {
                    let elapsed = began.duration(to: .now).secondsValue
                    let value = try await store.failTranslation(sessionID, job: job, error: error, elapsed: elapsed, receivedAt: Date(), cancelled: task.isCancelled || Task.isCancelled)
                    await update(value)
                }
                activeJobID = nil; request = nil
            } catch {
                persistenceFailure = "译文任务未保存：\(error.localizedDescription)"
                if var value = try? await store.load(sessionID) {
                    value.message = persistenceFailure
                    await update(value)
                }
                return
            }
        }
    }
}

extension Duration {
    var secondsValue: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

extension LiveCaptionArchive {
    var hasCoverageGaps: Bool {
        let used = Set(coverage.filter { $0.state == "enabled" }.map(\.feature))
        return coverage.contains { used.contains($0.feature) && ($0.state == "disabled" || $0.state == "unknown") && $0.end > $0.start }
    }
    public func viewingTranslationVersion(_ id: String?) -> Self {
        guard let id, let version = translationVersions.first(where: { $0.id == id }) else { return self }
        var value = self
        value.segments = version.segments
        value.translationJobs = translationJobs.filter { $0.versionID == id }
        value.translationVersions = []
        value.refreshCompletion()
        return value
    }

    mutating func enqueueTranslations(_ inputs: [LiveCaptionSegment], options: SubtitleOptions, runID: String, glossary: [String: String]) {
        for raw in inputs where !raw.text.isEmpty {
            guard !translationJobs.contains(where: { $0.versionID == nil && $0.segmentID == raw.id && $0.revision == raw.revision && $0.targetLanguage == options.targetLanguage && $0.provider == options.provider }) else { continue }
            for i in translationJobs.indices where translationJobs[i].versionID == nil && translationJobs[i].segmentID == raw.id && !translationJobs[i].final && [.queued, .running].contains(translationJobs[i].state) {
                translationJobs[i].state = .superseded
            }
            translationJobs.append(CaptionTranslationJob(runID: runID, segmentID: raw.id, revision: raw.revision, source: raw.source, input: raw.text, final: raw.final, targetLanguage: options.targetLanguage, provider: options.provider, glossary: glossary))
        }
    }

    mutating func projectTranslations() {
        var jobs: [TranslationProjectionKey: CaptionTranslationJob] = [:]
        for job in translationJobs { jobs[TranslationProjectionKey(versionID: job.versionID, segmentID: job.segmentID, revision: job.revision)] = job }
        for i in segments.indices { Self.projectTranslation(into: &segments[i], versionID: nil, jobs: jobs) }
        for v in translationVersions.indices {
            for i in translationVersions[v].segments.indices {
                var segment = translationVersions[v].segments[i]
                Self.projectTranslation(into: &segment, versionID: translationVersions[v].id, jobs: jobs)
                translationVersions[v].segments[i] = segment
            }
        }
    }

    private static func projectTranslation(into segment: inout LiveCaptionSegment, versionID: String?, jobs: [TranslationProjectionKey: CaptionTranslationJob]) {
        guard let job = jobs[TranslationProjectionKey(versionID: versionID, segmentID: segment.id, revision: segment.revision)] else { return }
        if job.state == .succeeded, let result = job.result { segment.translation = result; return }
        guard job.state != .superseded else { return }
        let old = segment.translation?.targetLanguage == job.targetLanguage ? segment.translation?.text : nil
        let state: CaptionTranslationState = job.state == .failed ? .failed : job.state == .interrupted ? .interrupted : .pending
        segment.translation = CaptionTranslation(targetLanguage: job.targetLanguage, text: old, state: state, provider: job.provider.rawValue)
    }

    mutating func refreshCompletion() {
        partial = connections.contains { $0.state == "failed" || $0.state == "cancelled" } || hasCoverageGaps || segments.contains { $0.translation?.state == .failed || $0.translation?.state == .interrupted }
        complete = !partial && connections.allSatisfy(\.complete) && segments.allSatisfy { $0.final && $0.translation?.state != .pending }
        message = connections.contains { $0.state == "failed" } ? "部分音源字幕连接失败，录音继续。" : nil
        if message == nil, segments.contains(where: { $0.translation?.state == .failed || $0.translation?.state == .interrupted }) { message = "部分译文未完成，已保留取得的字幕。" }
    }
}

private struct TranslationProjectionKey: Hashable {
    var versionID: String?
    var segmentID: String
    var revision: Int
}

extension LiveCaptionStore {
    func startTranslation(_ sessionID: String, id: String, runID: String, throttleSeconds: Double = 0) throws -> CaptionTranslationJob? {
        try withSessionLock(sessionID, shared: false, createDirectory: true) {
            guard let entry = try loadEntryLocked(sessionID), let i = entry.archive.translationJobs.firstIndex(where: { $0.id == id && $0.runID == runID && $0.state == .queued }) else { return nil }
            let previous = entry.archive
            let previousMaxObserved = entry.maxObservedRevision
            let previousDirty = entry.dirty
            let previousPending = entry.pendingMutations
            entry.archive.translationJobs[i].state = .running
            let began = Date(), job = entry.archive.translationJobs[i]
            var attempt = CaptionTranslationAttempt(startedAt: began, queueSeconds: max(0, began.timeIntervalSince(job.readyAt) - throttleSeconds))
            attempt.throttleSeconds = throttleSeconds
            attempt.retryWaitSeconds = job.attempts.last?.finishedAt.map { max(0, min(began, job.readyAt).timeIntervalSince($0)) } ?? 0
            entry.archive.translationJobs[i].attempts.append(attempt)
            entry.bumpUpdateRevision()
            entry.dirty = true
            do {
                try flushEntryImmediatelyLocked(sessionID)
            } catch {
                entry.archive = previous
                entry.maxObservedRevision = previousMaxObserved
                entry.dirty = previousDirty
                entry.pendingMutations = previousPending
                entry.rebuildIndices()
                if previousDirty { ensureScheduledFlushTask(for: sessionID) }
                throw error
            }
            return entry.archive.translationJobs[i]
        }
    }

    func finishTranslation(_ sessionID: String, job: CaptionTranslationJob, response: CaptionTranslation, elapsed: Double, receivedAt: Date = Date(), receivedUptime: Double = ProcessInfo.processInfo.systemUptime) throws -> LiveCaptionArchive {
        try changeTranslation(sessionID, job: job) { current in
            if let a = current.attempts.indices.last {
                current.attempts[a].finishedAt = receivedAt; current.attempts[a].executionSeconds = elapsed
                current.attempts[a].usage = response.usage; current.attempts[a].state = "succeeded"
                current.attempts[a].producerID = CaptionObservationClock.producerID
                current.attempts[a].receivedUptime = receivedUptime
            }
            guard current.state == .running else { return }
            current.state = .succeeded; current.result = response; current.message = nil
        }
    }

    func failTranslation(_ sessionID: String, job: CaptionTranslationJob, error: any Error, elapsed: Double, receivedAt: Date = Date(), cancelled: Bool = false) throws -> LiveCaptionArchive {
        let cancelled = cancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
        return try changeTranslation(sessionID, job: job) { current in
            if let a = current.attempts.indices.last {
                current.attempts[a].finishedAt = receivedAt; current.attempts[a].executionSeconds = elapsed
                current.attempts[a].state = cancelled ? "cancelled" : "failed"
            }
            guard current.state == .running else { return }
            if cancelled { current.state = .interrupted }
            else if TranslationFailure.canRetry(error), current.attempts.count < 3 {
                current.state = .queued
                current.readyAt = Date().addingTimeInterval(current.attempts.count == 1 ? 0.5 : 1)
            } else { current.state = .failed }
            current.message = error.localizedDescription
        }
    }

    private func changeTranslation(_ sessionID: String, job: CaptionTranslationJob, change: (inout CaptionTranslationJob) -> Void) throws -> LiveCaptionArchive {
        try withSessionLock(sessionID, shared: false, createDirectory: true) {
            guard let entry = try loadEntryLocked(sessionID), let i = entry.archive.translationJobs.firstIndex(where: { $0.id == job.id && $0.attempts.last?.id == job.attempts.last?.id }) else { throw TranscriptionFailure("译文任务不存在。") }
            let previous = entry.archive
            let previousMaxObserved = entry.maxObservedRevision
            let previousDirty = entry.dirty
            let previousPending = entry.pendingMutations
            change(&entry.archive.translationJobs[i])
            entry.archive.projectTranslations(); entry.archive.refreshCompletion(); entry.bumpUpdateRevision()
            entry.dirty = true
            do {
                try flushEntryImmediatelyLocked(sessionID)
            } catch {
                entry.archive = previous
                entry.maxObservedRevision = previousMaxObserved
                entry.dirty = previousDirty
                entry.pendingMutations = previousPending
                entry.rebuildIndices()
                if previousDirty { ensureScheduledFlushTask(for: sessionID) }
                throw error
            }
            for segment in entry.archive.segments { entry.segmentByID[segment.id] = segment }
            return entry.archive
        }
    }

    func interruptTranslations(_ sessionID: String, runID: String) throws -> LiveCaptionArchive {
        try withSessionLock(sessionID, shared: false, createDirectory: true) {
            let (entry, isNew) = try loadOrCreateEntryLocked(sessionID)
            let key = try normalizedID(sessionID)
            let previous = entry.archive
            let previousMaxObserved = entry.maxObservedRevision
            let previousDirty = entry.dirty
            let previousPending = entry.pendingMutations
            entry.archive.schemaVersion = 3
            if !entry.archive.translationSealedRuns.contains(runID) { entry.archive.translationSealedRuns.append(runID) }
            for i in entry.archive.translationJobs.indices where entry.archive.translationJobs[i].runID == runID && [.queued, .running].contains(entry.archive.translationJobs[i].state) { entry.archive.translationJobs[i].state = .interrupted }
            for i in entry.archive.connections.indices where !["completed", "cancelled", "failed"].contains(entry.archive.connections[i].state) { entry.archive.connections[i].state = "cancelled" }
            entry.archive.projectTranslations(); entry.archive.refreshCompletion(); entry.bumpUpdateRevision()
            entry.dirty = true
            commitEntry(entry, for: key)
            do {
                try flushEntryImmediatelyLocked(sessionID)
            } catch {
                if isNew {
                    removeEntry(for: key)
                } else {
                    entry.archive = previous
                    entry.maxObservedRevision = previousMaxObserved
                    entry.dirty = previousDirty
                    entry.pendingMutations = previousPending
                    entry.rebuildIndices()
                    if previousDirty { ensureScheduledFlushTask(for: sessionID) }
                }
                throw error
            }
            return entry.archive
        }
    }

    func beginTranslationCompletion(_ sessionID: String, parentID: String?, operationID: String, runID: String, includeCompleted: Bool) throws -> LiveCaptionArchive {
        try withSessionLock(sessionID, shared: false, createDirectory: true) {
            guard UUID(uuidString: operationID) != nil, let entry = try loadEntryLocked(sessionID) else { throw TranscriptionFailure("没有可补齐的字幕归档。") }
            if entry.archive.translationVersions.contains(where: { $0.id == operationID }) { return entry.archive }
            if let parentID, !entry.archive.translationVersions.contains(where: { $0.id == parentID }) { throw TranscriptionFailure("原字幕版本不存在。") }
            let parent = entry.archive.viewingTranslationVersion(parentID)
            var lineage: [String?] = [parentID]
            var ancestor = parentID
            while let id = ancestor, let version = entry.archive.translationVersions.first(where: { $0.id == id }), !lineage.contains(version.parentID) {
                lineage.append(version.parentID); ancestor = version.parentID
            }
            var jobs: [CaptionTranslationJob] = []
            for segment in parent.segments {
                guard includeCompleted || segment.translation?.state == .pending || segment.translation?.state == .failed || segment.translation?.state == .interrupted else { continue }
                guard var job = lineage.lazy.compactMap({ ancestor in entry.archive.translationJobs.last { $0.versionID == ancestor && $0.segmentID == segment.id && $0.revision == segment.revision } }).first, !job.input.isEmpty else { continue }
                job.id = UUID().uuidString.lowercased(); job.versionID = operationID; job.runID = runID
                job.state = .queued; job.attempts = []; job.result = nil; job.message = nil; job.queuedAt = Date(); job.readyAt = Date()
                job.glossary = try ConfirmedTermStore().effective(recordingID: sessionID).glossary(target: job.targetLanguage)
                jobs.append(job)
            }
            guard !jobs.isEmpty else { throw TranscriptionFailure("此版本没有可恢复的翻译输入。") }
            guard entry.archive.translationVersions.count < 100, entry.archive.translationJobs.count + jobs.count <= 60_000 else {
                throw TranscriptionFailure("实时字幕已达到单次文本上限，已有归档已保留。")
            }
            let previous = entry.archive
            let previousMaxObserved = entry.maxObservedRevision
            let previousDirty = entry.dirty
            let previousPending = entry.pendingMutations
            entry.archive.translationVersions.append(CaptionTranslationVersion(id: operationID, parentID: parentID, segments: parent.segments, title: "字幕译文 \(entry.archive.translationVersions.count + 2)"))
            entry.archive.translationJobs += jobs
            entry.archive.schemaVersion = 3; entry.archive.projectTranslations(); entry.bumpUpdateRevision()
            entry.dirty = true
            do {
                try flushEntryImmediatelyLocked(sessionID)
            } catch {
                entry.archive = previous
                entry.maxObservedRevision = previousMaxObserved
                entry.dirty = previousDirty
                entry.pendingMutations = previousPending
                entry.rebuildIndices()
                if previousDirty { ensureScheduledFlushTask(for: sessionID) }
                throw error
            }
            return entry.archive
        }
    }
}
