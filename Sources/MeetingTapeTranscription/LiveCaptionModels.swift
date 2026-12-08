import Darwin
import Foundation

public struct LiveCaptionSegment: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var start: Double
    public var end: Double
    public var text: String
    public var final: Bool
    public var source: TranscriptSource = .merged
    public var connectionID: String?
    public var revision = 0
    public var translation: CaptionTranslation?

    public var targetText: String? {
        guard let translation else { return nil }
        return translation.state == .sameLanguage && !text.isEmpty ? text : translation.text
    }
    public var plainText: String {
        [text.isEmpty ? nil : text, translation?.state != .sameLanguage || text.isEmpty ? translation?.text : nil].compactMap { $0 }.joined(separator: "\n")
    }
}

public struct LiveCaptionArchive: Codable, Sendable, Equatable {
    public var schemaVersion = 1
    public var sessionID: String
    public var provider = "volc.seedasr.sauc.duration"
    public var segments: [LiveCaptionSegment] = []
    public var complete = false
    public var partial = false
    public var message: String?
    public var recognitionMode: RecognitionMode = .merged
    public var coverage: [CaptionCoverage] = []
    public var connections: [CaptionConnection] = []
    public var updateRevision = 0
    public var translationJobs: [CaptionTranslationJob] = []
    public var translationVersions: [CaptionTranslationVersion] = []
    public var translationSealedRuns: [String] = []
    public var recognitionObservations: [CaptionRecognitionObservation] = []

    public init(sessionID: String) { self.sessionID = sessionID }
}

extension LiveCaptionSegment {
    private enum CodingKeys: String, CodingKey { case id, start, end, text, final, source, connectionID, revision, translation }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        start = try c.decode(Double.self, forKey: .start); end = try c.decode(Double.self, forKey: .end)
        text = try c.decode(String.self, forKey: .text); final = try c.decode(Bool.self, forKey: .final)
        source = try c.decodeIfPresent(TranscriptSource.self, forKey: .source) ?? .merged
        connectionID = try c.decodeIfPresent(String.self, forKey: .connectionID)
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        translation = try c.decodeIfPresent(CaptionTranslation.self, forKey: .translation)
    }
}

extension LiveCaptionArchive {
    private enum CodingKeys: String, CodingKey { case schemaVersion, sessionID, provider, segments, complete, partial, message, recognitionMode, coverage, connections, updateRevision, translationJobs, translationVersions, translationSealedRuns, recognitionObservations }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        sessionID = try c.decode(String.self, forKey: .sessionID); provider = try c.decode(String.self, forKey: .provider)
        segments = try c.decode([LiveCaptionSegment].self, forKey: .segments)
        complete = try c.decode(Bool.self, forKey: .complete); partial = try c.decode(Bool.self, forKey: .partial)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        recognitionMode = try c.decodeIfPresent(RecognitionMode.self, forKey: .recognitionMode) ?? .merged
        coverage = try c.decodeIfPresent([CaptionCoverage].self, forKey: .coverage) ?? []
        connections = try c.decodeIfPresent([CaptionConnection].self, forKey: .connections) ?? []
        updateRevision = try c.decodeIfPresent(Int.self, forKey: .updateRevision) ?? 0
        translationJobs = try c.decodeIfPresent([CaptionTranslationJob].self, forKey: .translationJobs) ?? []
        translationVersions = try c.decodeIfPresent([CaptionTranslationVersion].self, forKey: .translationVersions) ?? []
        translationSealedRuns = try c.decodeIfPresent([String].self, forKey: .translationSealedRuns) ?? []
        recognitionObservations = try c.decodeIfPresent([CaptionRecognitionObservation].self, forKey: .recognitionObservations) ?? []
    }
}

struct ObservationSidecarEntry: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case observation = "obs"
        case displayAck = "ack"
        case translationAck = "tack"
    }
    var kind: Kind
    var observation: CaptionRecognitionObservation?
    var segmentID: String?
    var revision: Int?
    var producerID: String?
    var jobID: String?
    var attemptID: String?
    var displayedUptime: Double?
    var displayedAt: Date?
}

struct ObservationLookupKey: Hashable {
    var segmentID: String
    var revision: Int
}

struct DiskFileIdentity: Equatable, Sendable {
    var dev: UInt64
    var ino: UInt64
    var ctimeSec: Int64
    var ctimeNsec: Int64
    var mtimeSec: Int64
    var mtimeNsec: Int64
    var size: Int64

    static func from(_ info: stat) -> DiskFileIdentity {
        DiskFileIdentity(
            dev: UInt64(info.st_dev),
            ino: UInt64(info.st_ino),
            ctimeSec: Int64(info.st_ctimespec.tv_sec),
            ctimeNsec: Int64(info.st_ctimespec.tv_nsec),
            mtimeSec: Int64(info.st_mtimespec.tv_sec),
            mtimeNsec: Int64(info.st_mtimespec.tv_nsec),
            size: Int64(info.st_size)
        )
    }

    static func of(_ url: URL) -> DiskFileIdentity? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return from(info)
    }
}

struct SessionDiskState: Equatable, Sendable {
    var main: DiskFileIdentity?
    var sidecar: DiskFileIdentity?
}

struct PendingTranslationEnqueue {
    var inputs: [LiveCaptionSegment]
    var options: SubtitleOptions
    var runID: String
    var glossary: [String: String]
}

enum PendingCaptionMutation {
    case recordControls(time: Double, mode: RecognitionMode, options: SubtitleOptions, newObserver: Bool)
    case updateConnection(mode: RecognitionMode, connection: CaptionConnection, segments: [LiveCaptionSegment], translationBatches: [PendingTranslationEnqueue])
    case translationAck(jobID: String, attemptID: String, producerID: String, uptime: Double, date: Date)
}

public actor LiveCaptionStore {
    public typealias ScheduledFlushErrorHandler = @Sendable (_ sessionID: String, _ errorMessage: String?) -> Void

    private final class FlushErrorCallbackBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: ScheduledFlushErrorHandler?

        func set(_ handler: ScheduledFlushErrorHandler?) {
            lock.lock()
            self.handler = handler
            lock.unlock()
        }

        func invoke(sessionID: String, errorMessage: String?) {
            lock.lock()
            let current = handler
            lock.unlock()
            current?(sessionID, errorMessage)
        }
    }

    private let directory: URL
    private let flushInterval: Duration
    private let flushErrorCallback = FlushErrorCallbackBox()
    private var cache: [String: CachedSession] = [:]
    private var flushTasks: [String: Task<Void, Never>] = [:]
    public private(set) var persistedBytesWritten: Int64 = 0
    public private(set) var mainJSONWriteCount = 0
    public private(set) var sidecarAppendCount = 0
    public private(set) var lastScheduledFlushError: String?
    public private(set) var scheduledFlushErrors: [String: String] = [:]

    public nonisolated func setScheduledFlushErrorHandler(_ handler: ScheduledFlushErrorHandler?) {
        flushErrorCallback.set(handler)
    }

    final class CachedSession {
        var archive: LiveCaptionArchive
        var maxObservedRevision: Int
        var dirty = false
        var persistedOnDisk = false
        var diskState: SessionDiskState
        var pendingMutations: [PendingCaptionMutation] = []
        var segmentByID: [String: LiveCaptionSegment] = [:]
        var observationIDs: Set<String> = []
        var observationIndicesByKey: [ObservationLookupKey: [Int]] = [:]
        var syncedObservationIDs: Set<String> = []
        var hasUnsyncedLegacyInlineObservations = false
        var syncedSegmentsByID: [String: LiveCaptionSegment] = [:]
        var externallyLoadedSegmentIDs: Set<String> = []
        var lastFlushedAt: ContinuousClock.Instant?

        init(archive: LiveCaptionArchive, persistedOnDisk: Bool, diskState: SessionDiskState = SessionDiskState(),
             syncedObservationIDs: Set<String> = [], hasUnsyncedLegacyInlineObservations: Bool = false,
             syncedSegmentsByID: [String: LiveCaptionSegment] = [:],
             externallyLoadedSegmentIDs: Set<String> = []) {
            self.archive = archive
            self.maxObservedRevision = archive.updateRevision
            self.persistedOnDisk = persistedOnDisk
            self.diskState = diskState
            self.syncedObservationIDs = syncedObservationIDs
            self.hasUnsyncedLegacyInlineObservations = hasUnsyncedLegacyInlineObservations
            self.syncedSegmentsByID = syncedSegmentsByID
            self.externallyLoadedSegmentIDs = externallyLoadedSegmentIDs
            rebuildIndices()
        }

        func bumpUpdateRevision() {
            archive.updateRevision = max(archive.updateRevision, maxObservedRevision) + 1
            maxObservedRevision = archive.updateRevision
        }

        func rebuildIndices() {
            segmentByID.removeAll(keepingCapacity: true)
            segmentByID.reserveCapacity(archive.segments.count)
            for segment in archive.segments { segmentByID[segment.id] = segment }

            observationIDs.removeAll(keepingCapacity: true)
            observationIDs.reserveCapacity(archive.recognitionObservations.count)
            observationIndicesByKey.removeAll(keepingCapacity: true)
            for (index, observation) in archive.recognitionObservations.enumerated() {
                observationIDs.insert(observation.id)
                observationIndicesByKey[ObservationLookupKey(segmentID: observation.segmentID, revision: observation.revision), default: []].append(index)
            }
        }

        func recordPending(_ mutation: PendingCaptionMutation, isStaleSnapshot: Bool = false) {
            switch mutation {
            case let .recordControls(time, mode, options, newObserver):
                if !newObserver, let last = pendingMutations.last,
                   case let .recordControls(prevTime, prevMode, prevOptions, prevNewObserver) = last,
                   !prevNewObserver, prevMode == mode, prevOptions == options, time >= prevTime {
                    pendingMutations[pendingMutations.count - 1] = .recordControls(time: time, mode: mode, options: options, newObserver: false)
                    return
                }
                pendingMutations.append(mutation)
            case let .updateConnection(mode, connection, segments, translationBatches):
                if !isStaleSnapshot,
                   let idx = pendingMutations.lastIndex(where: {
                       if case let .updateConnection(_, existingConn, _, _) = $0 {
                           return existingConn.id == connection.id
                       }
                       return false
                   }) {
                    if case let .updateConnection(_, _, prevSegments, prevBatches) = pendingMutations[idx] {
                        let prevHasUnsyncedFinal = segments.isEmpty && prevSegments.contains { segment in
                            guard segment.final else { return false }
                            guard let synced = syncedSegmentsByID[segment.id] else { return true }
                            return !LiveCaptionStore.segmentContentMatches(synced, segment)
                        }
                        if !prevHasUnsyncedFinal {
                            var mergedBatches = prevBatches
                            for batch in translationBatches where batch.options.translation && !batch.inputs.isEmpty {
                                if let lastIdx = mergedBatches.indices.last,
                                   mergedBatches[lastIdx].options == batch.options,
                                   mergedBatches[lastIdx].runID == batch.runID {
                                    for input in batch.inputs {
                                        if let existingIdx = mergedBatches[lastIdx].inputs.firstIndex(where: { $0.id == input.id && $0.revision == input.revision }) {
                                            mergedBatches[lastIdx].inputs[existingIdx] = input
                                        } else {
                                            mergedBatches[lastIdx].inputs.append(input)
                                        }
                                    }
                                    mergedBatches[lastIdx].glossary = batch.glossary
                                } else {
                                    mergedBatches.append(batch)
                                }
                            }
                            // Preserve the caller's raw incoming `segments` (never expanded with
                            // preserved on-disk finalized segments) so replaying an empty final
                            // frame against newer disk state cannot resurrect replaced utterances.
                            pendingMutations[idx] = .updateConnection(
                                mode: mode,
                                connection: connection,
                                segments: segments,
                                translationBatches: mergedBatches
                            )
                            return
                        }
                    }
                }
                pendingMutations.append(mutation)
            case let .translationAck(jobID, attemptID, _, _, _):
                if pendingMutations.contains(where: {
                    if case let .translationAck(j, a, _, _, _) = $0 { return j == jobID && a == attemptID }
                    return false
                }) {
                    return
                }
                pendingMutations.append(mutation)
            }
        }
    }

    public init(directory: URL? = nil, flushInterval: Duration = .seconds(3)) {
        let library = ProcessInfo.processInfo.environment["MEETINGTAPE_LIBRARY_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MeetingTape")
        self.directory = directory ?? library.appendingPathComponent("LiveCaptions")
        self.flushInterval = flushInterval
    }

    deinit {
        for task in flushTasks.values {
            task.cancel()
        }
    }

    public func load(_ sessionID: String) throws -> LiveCaptionArchive? {
        let key = try normalizedID(sessionID)
        let mainPath = try file(sessionID)
        if cache[key] == nil, !FileManager.default.fileExists(atPath: mainPath.path) {
            return nil
        }
        return try withSessionLock(sessionID, shared: true, createDirectory: false) {
            try loadEntryLocked(sessionID)?.archive
        }
    }

    public nonisolated func readSnapshot(_ sessionID: String) throws -> LiveCaptionArchive? {
        let mainPath = try file(sessionID)
        guard FileManager.default.fileExists(atPath: mainPath.path) else { return nil }
        return try withSessionLock(sessionID, shared: true, createDirectory: false) {
            try readSnapshotDetailedLocked(sessionID)?.archive
        }
    }

    private struct DiskSnapshot {
        var archive: LiveCaptionArchive
        var diskState: SessionDiskState
        var syncedObservationIDs: Set<String>
        var hasUnsyncedLegacyInlineObservations: Bool
    }

    nonisolated func withSessionLock<T>(_ sessionID: String, shared: Bool = false, createDirectory: Bool = true, _ body: () throws -> T) throws -> T {
        if createDirectory {
            try ensureDirectory()
        } else {
            var dirInfo = stat()
            guard stat(directory.path, &dirInfo) == 0 else {
                return try body()
            }
        }
        let lockPath = try lockFile(sessionID)
        let fd = open(lockPath.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if !createDirectory && (errno == ENOENT || errno == EACCES || errno == EROFS) {
                return try body()
            }
            throw TranscriptionFailure("无法获取实时字幕会话锁（\(String(cString: strerror(errno)))）。")
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        _ = fchmod(fd, 0o600)
        let mode = shared ? LOCK_SH : LOCK_EX
        while flock(fd, mode) != 0 {
            if errno == EINTR { continue }
            throw TranscriptionFailure("无法锁定实时字幕会话（\(String(cString: strerror(errno)))）。")
        }
        return try body()
    }

    private nonisolated func currentDiskStateLocked(_ sessionID: String) throws -> SessionDiskState {
        SessionDiskState(
            main: DiskFileIdentity.of(try file(sessionID)),
            sidecar: DiskFileIdentity.of(try sidecarFile(sessionID))
        )
    }

    private nonisolated func readSnapshotDetailedLocked(_ sessionID: String) throws -> DiskSnapshot? {
        let path = try file(sessionID)
        guard let mainIdentity = DiskFileIdentity.of(path) else { return nil }
        guard mainIdentity.size <= 16 * 1_048_576 else { throw TranscriptionFailure("实时字幕文件过大。") }
        var value = try JSONDecoder().decode(LiveCaptionArchive.self, from: Data(contentsOf: path))
        guard UUID(uuidString: value.sessionID) == UUID(uuidString: sessionID) else { throw TranscriptionFailure("实时字幕文件与录音不匹配。") }
        let inlineObservationIDs = Set(value.recognitionObservations.map(\.id))
        var syncedObservationIDs: Set<String> = []

        let sidecar = try sidecarFile(sessionID)
        let sidecarIdentity = DiskFileIdentity.of(sidecar)
        if let sidecarIdentity {
            guard sidecarIdentity.size <= 64 * 1_048_576 else { throw TranscriptionFailure("实时字幕观测文件过大。") }
            let raw = try Data(contentsOf: sidecar)
            if !raw.isEmpty {
                var knownIndex: [String: Int] = [:]
                knownIndex.reserveCapacity(value.recognitionObservations.count)
                var byKey: [ObservationLookupKey: [Int]] = [:]
                for (index, item) in value.recognitionObservations.enumerated() {
                    knownIndex[item.id] = index
                    byKey[ObservationLookupKey(segmentID: item.segmentID, revision: item.revision), default: []].append(index)
                }

                struct LineSpan {
                    var start: Int
                    var end: Int
                }
                var nonEmptyLines: [LineSpan] = []
                var lineStart = 0
                for index in 0..<raw.count {
                    if raw[index] == 0x0A {
                        if index > lineStart { nonEmptyLines.append(LineSpan(start: lineStart, end: index)) }
                        lineStart = index + 1
                    }
                }
                if lineStart < raw.count {
                    nonEmptyLines.append(LineSpan(start: lineStart, end: raw.count))
                }

                let decoder = JSONDecoder()
                for (lineIndex, span) in nonEmptyLines.enumerated() {
                    let slice = raw.subdata(in: span.start..<span.end)
                    let entry: ObservationSidecarEntry
                    do {
                        entry = try decoder.decode(ObservationSidecarEntry.self, from: slice)
                    } catch {
                        if lineIndex == nonEmptyLines.count - 1 {
                            // Crash mid-write tail truncation: tolerate and preserve all prior records.
                            break
                        }
                        throw TranscriptionFailure("实时字幕观测文件损坏。")
                    }
                    switch entry.kind {
                    case .observation:
                        guard let obs = entry.observation else { continue }
                        syncedObservationIDs.insert(obs.id)
                        if knownIndex[obs.id] == nil, value.recognitionObservations.count < 60_000 {
                            let newIndex = value.recognitionObservations.count
                            value.recognitionObservations.append(obs)
                            knownIndex[obs.id] = newIndex
                            byKey[ObservationLookupKey(segmentID: obs.segmentID, revision: obs.revision), default: []].append(newIndex)
                        }
                    case .displayAck:
                        guard let segmentID = entry.segmentID, let revision = entry.revision,
                              let producerID = entry.producerID, let uptime = entry.displayedUptime,
                              uptime.isFinite, uptime >= 0,
                              let indices = byKey[ObservationLookupKey(segmentID: segmentID, revision: revision)] else { continue }
                        for index in indices {
                            let item = value.recognitionObservations[index]
                            if item.producerID == producerID, item.displayedUptime == nil, uptime >= item.receivedUptime {
                                value.recognitionObservations[index].displayedUptime = uptime
                                value.recognitionObservations[index].displayedAt = entry.displayedAt
                            }
                        }
                    case .translationAck:
                        guard let jobID = entry.jobID, let attemptID = entry.attemptID,
                              let producerID = entry.producerID, let uptime = entry.displayedUptime,
                              uptime.isFinite, uptime >= 0 else { continue }
                        if let jobIndex = value.translationJobs.firstIndex(where: { $0.id == jobID }),
                           let attemptIndex = value.translationJobs[jobIndex].attempts.lastIndex(where: { $0.id == attemptID }) {
                            let item = value.translationJobs[jobIndex].attempts[attemptIndex]
                            if item.producerID == producerID, item.displayedUptime == nil,
                               let received = item.receivedUptime, uptime >= received {
                                value.translationJobs[jobIndex].attempts[attemptIndex].displayedUptime = uptime
                                value.translationJobs[jobIndex].attempts[attemptIndex].displayedAt = entry.displayedAt
                            }
                        }
                    }
                }
            }
        }

        try Self.validate(value)
        let hasUnsyncedLegacy = !inlineObservationIDs.isSubset(of: syncedObservationIDs)
        return DiskSnapshot(
            archive: value,
            diskState: SessionDiskState(main: mainIdentity, sidecar: sidecarIdentity),
            syncedObservationIDs: syncedObservationIDs,
            hasUnsyncedLegacyInlineObservations: hasUnsyncedLegacy
        )
    }

    func loadEntryLocked(_ sessionID: String) throws -> CachedSession? {
        let key = try normalizedID(sessionID)
        let diskState = try currentDiskStateLocked(sessionID)
        if let cached = cache[key] {
            if cached.diskState == diskState {
                return cached
            }
            if let loaded = try readSnapshotDetailedLocked(sessionID) {
                let previousCachedRevision = max(cached.maxObservedRevision, cached.archive.updateRevision)
                let diskRevision = loaded.archive.updateRevision
                let previousSyncedByID = cached.syncedSegmentsByID
                let previousExternalIDs = cached.externallyLoadedSegmentIDs
                var nextExternalIDs: Set<String> = []
                var nextSyncedByID: [String: LiveCaptionSegment] = [:]
                nextSyncedByID.reserveCapacity(loaded.archive.segments.count)
                for segment in loaded.archive.segments {
                    nextSyncedByID[segment.id] = segment
                    if let synced = previousSyncedByID[segment.id],
                       !previousExternalIDs.contains(segment.id),
                       Self.segmentContentMatches(synced, segment) {
                        continue
                    }
                    nextExternalIDs.insert(segment.id)
                }
                cached.archive = loaded.archive
                cached.maxObservedRevision = max(previousCachedRevision, diskRevision)
                cached.persistedOnDisk = true
                cached.diskState = loaded.diskState
                cached.syncedObservationIDs = loaded.syncedObservationIDs
                cached.hasUnsyncedLegacyInlineObservations = loaded.hasUnsyncedLegacyInlineObservations
                cached.syncedSegmentsByID = nextSyncedByID
                cached.externallyLoadedSegmentIDs = nextExternalIDs
                cached.rebuildIndices()
                if cached.dirty {
                    if !cached.pendingMutations.isEmpty {
                        try replayPendingMutationsLocked(cached.pendingMutations, into: cached, sessionID: sessionID)
                    }
                    cached.archive.updateRevision = max(cached.archive.updateRevision, max(diskRevision, previousCachedRevision) + 1)
                    cached.maxObservedRevision = cached.archive.updateRevision
                }
                return cached
            } else {
                // Disk file was removed externally; keep dirty unpersisted entry or drop clean stale entry.
                cached.diskState = diskState
                cached.persistedOnDisk = false
                cached.syncedSegmentsByID.removeAll(keepingCapacity: true)
                if !cached.dirty {
                    flushTasks.removeValue(forKey: key)?.cancel()
                    cache.removeValue(forKey: key)
                    return nil
                }
                return cached
            }
        }
        guard let loaded = try readSnapshotDetailedLocked(sessionID) else { return nil }
        let entry = CachedSession(
            archive: loaded.archive,
            persistedOnDisk: true,
            diskState: loaded.diskState,
            syncedObservationIDs: loaded.syncedObservationIDs,
            hasUnsyncedLegacyInlineObservations: loaded.hasUnsyncedLegacyInlineObservations,
            syncedSegmentsByID: Self.segmentsByID(loaded.archive.segments),
            externallyLoadedSegmentIDs: Set(loaded.archive.segments.map(\.id))
        )
        cache[key] = entry
        return entry
    }

    func loadOrCreateEntryLocked(_ sessionID: String) throws -> (entry: CachedSession, isNew: Bool) {
        if let existing = try loadEntryLocked(sessionID) { return (existing, false) }
        return (CachedSession(archive: LiveCaptionArchive(sessionID: sessionID), persistedOnDisk: false), true)
    }

    func commitEntry(_ entry: CachedSession, for key: String) {
        cache[key] = entry
    }

    func removeEntry(for key: String) {
        flushTasks.removeValue(forKey: key)?.cancel()
        cache.removeValue(forKey: key)
    }

    public func save(_ value: LiveCaptionArchive) throws {
        try Self.validate(value)
        let key = try normalizedID(value.sessionID)
        guard value.segments.count <= 20_000, value.translationJobs.count <= 60_000, value.translationVersions.count <= 100 else {
            throw TranscriptionFailure("实时字幕已达到单次文本上限，已有归档已保留。")
        }

        let mainData = try encodeMainArchive(value)
        try withSessionLock(value.sessionID, shared: false, createDirectory: true) {
            let sidecarPath = try sidecarFile(value.sessionID)
            if !value.recognitionObservations.isEmpty {
                let encoder = JSONEncoder()
                var lines = Data()
                lines.reserveCapacity(value.recognitionObservations.count * 256)
                for obs in value.recognitionObservations {
                    lines.append(try encoder.encode(ObservationSidecarEntry(kind: .observation, observation: obs)))
                    lines.append(0x0A)
                }
                try lines.write(to: sidecarPath, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecarPath.path)
                persistedBytesWritten += Int64(lines.count)
                sidecarAppendCount += 1
            }

            let path = try file(value.sessionID)
            try mainData.write(to: path, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
            persistedBytesWritten += Int64(mainData.count)
            mainJSONWriteCount += 1

            if value.recognitionObservations.isEmpty, FileManager.default.fileExists(atPath: sidecarPath.path) {
                try? FileManager.default.removeItem(at: sidecarPath)
            }

            let newDiskState = try currentDiskStateLocked(value.sessionID)
            flushTasks.removeValue(forKey: key)?.cancel()
            let entry = CachedSession(
                archive: value,
                persistedOnDisk: true,
                diskState: newDiskState,
                syncedObservationIDs: Set(value.recognitionObservations.map(\.id)),
                hasUnsyncedLegacyInlineObservations: false,
                syncedSegmentsByID: Self.segmentsByID(value.segments)
            )
            entry.lastFlushedAt = .now
            cache[key] = entry
            clearScheduledFlushError(for: key, sessionID: value.sessionID)
        }
    }

    public func flush(_ sessionID: String) throws {
        let key = try normalizedID(sessionID)
        guard let entry = cache[key], entry.dirty else { return }
        try withSessionLock(sessionID, shared: false, createDirectory: true) {
            try flushKeyLocked(key, sessionID: sessionID)
        }
    }

    public func flushAll() throws {
        var firstError: (any Error)?
        for key in Array(cache.keys) {
            guard let entry = cache[key], entry.dirty else { continue }
            do {
                try withSessionLock(entry.archive.sessionID, shared: false, createDirectory: true) {
                    try flushKeyLocked(key, sessionID: entry.archive.sessionID)
                }
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    public func recordControls(_ sessionID: String, at time: Double, mode: RecognitionMode, options: SubtitleOptions, newObserver: Bool = false) throws {
        try recordControls(sessionID, at: time, mode: mode, options: options, newObserver: newObserver, flushImmediately: false)
    }

    public func recordControls(_ sessionID: String, at time: Double, mode: RecognitionMode, options: SubtitleOptions, newObserver: Bool, flushImmediately: Bool) throws {
        guard time.isFinite, time >= 0, time <= 172800 else { throw TranscriptionFailure("字幕覆盖时间无效。") }
        let key = try normalizedID(sessionID)
        try withSessionLock(sessionID, shared: false, createDirectory: true) {
            let (entry, isNew) = try loadOrCreateEntryLocked(sessionID)
            let previousSchema = entry.archive.schemaVersion
            let previousMode = entry.archive.recognitionMode
            let previousPartial = entry.archive.partial
            let previousComplete = entry.archive.complete
            let previousCoverage = entry.archive.coverage

            let mutated = Self.applyRecordControlsMutation(to: &entry.archive, at: time, mode: mode, options: options, newObserver: newObserver)
            let archiveChanged = isNew || !entry.persistedOnDisk || mutated
                || entry.archive.schemaVersion != previousSchema
                || entry.archive.recognitionMode != previousMode
                || entry.archive.coverage != previousCoverage
                || entry.archive.partial != previousPartial
                || entry.archive.complete != previousComplete

            if !archiveChanged {
                if flushImmediately && entry.dirty {
                    try flushKeyLocked(key, sessionID: sessionID)
                }
                return
            }

            entry.bumpUpdateRevision()
            entry.dirty = true
            entry.recordPending(.recordControls(time: time, mode: mode, options: options, newObserver: newObserver))
            commitEntry(entry, for: key)

            let structuralChange = flushImmediately || isNew || !entry.persistedOnDisk || newObserver
                || mode != previousMode
                || entry.archive.coverage.count != previousCoverage.count
                || entry.archive.partial != previousPartial
                || entry.archive.complete != previousComplete
            if structuralChange {
                try flushKeyLocked(key, sessionID: sessionID)
            } else {
                try scheduleThrottledFlushLocked(for: key, sessionID: sessionID)
            }
        }
    }

    @discardableResult
    private static func applyRecordControlsMutation(to archive: inout LiveCaptionArchive, at time: Double, mode: RecognitionMode, options: SubtitleOptions, newObserver: Bool) -> Bool {
        var changed = false
        let newSchema = max(3, archive.schemaVersion)
        if archive.schemaVersion != newSchema { archive.schemaVersion = newSchema; changed = true }
        if archive.recognitionMode != mode { archive.recognitionMode = mode; changed = true }
        for source in mode.sources {
            for feature in ["transcription", "translation"] {
                let enabled = feature == "transcription" ? options.transcription : options.translation
                let state = enabled ? "enabled" : "disabled"
                let target = feature == "translation" ? options.targetLanguage : nil
                if let last = archive.coverage.lastIndex(where: { $0.source == source && $0.feature == feature }) {
                    guard time >= archive.coverage[last].end else { continue }
                    if newObserver, time > archive.coverage[last].end {
                        archive.coverage.append(CaptionCoverage(id: UUID().uuidString.lowercased(), start: archive.coverage[last].end, end: time, source: source, feature: feature, state: "unknown", targetLanguage: nil))
                        archive.coverage.append(CaptionCoverage(id: UUID().uuidString.lowercased(), start: time, end: time, source: source, feature: feature, state: state, targetLanguage: target))
                        changed = true
                        continue
                    }
                    if archive.coverage[last].end != time {
                        archive.coverage[last].end = time
                        changed = true
                    }
                    if archive.coverage[last].state == state && archive.coverage[last].targetLanguage == target { continue }
                } else if time > 0 {
                    archive.coverage.append(CaptionCoverage(id: UUID().uuidString.lowercased(), start: 0, end: time, source: source, feature: feature, state: "unknown", targetLanguage: nil))
                    changed = true
                }
                archive.coverage.append(CaptionCoverage(id: UUID().uuidString.lowercased(), start: time, end: time, source: source, feature: feature, state: state, targetLanguage: target))
                changed = true
            }
        }
        let nextPartial = archive.partial || archive.hasCoverageGaps
        if archive.partial != nextPartial { archive.partial = nextPartial; changed = true }
        if archive.partial, archive.complete { archive.complete = false; changed = true }
        return changed
    }

    func updateConnection(_ sessionID: String, mode: RecognitionMode, connection: CaptionConnection, segments: [LiveCaptionSegment], observations: [CaptionRecognitionObservation] = [], translationInputs: [LiveCaptionSegment] = [], options: SubtitleOptions? = nil, runID: String = "") throws -> LiveCaptionArchive {
        let key = try normalizedID(sessionID)
        return try withSessionLock(sessionID, shared: false, createDirectory: true) {
            let (entry, isNew) = try loadOrCreateEntryLocked(sessionID)
            let previousConnection = entry.archive.connections.first(where: { $0.id == connection.id })
            if let sealed = previousConnection,
               ["completed", "cancelled", "failed"].contains(sealed.state),
               !["completed", "cancelled", "failed"].contains(connection.state) {
                return entry.archive
            }
            if entry.archive.translationSealedRuns.contains(runID) { return entry.archive }

            // Incremental O(incoming) validation of incoming segments and observations.
            for segment in segments {
                guard Self.isValidSegment(segment) else {
                    throw TranscriptionFailure("实时字幕文件与录音不匹配或时间无效。")
                }
            }
            var newObservations: [CaptionRecognitionObservation] = []
            if !observations.isEmpty {
                var batchIDs: Set<String> = []
                for obs in observations {
                    guard Self.isValidObservation(obs) else {
                        throw TranscriptionFailure("实时字幕文件与录音不匹配或时间无效。")
                    }
                    if !entry.observationIDs.contains(obs.id), batchIDs.insert(obs.id).inserted {
                        newObservations.append(obs)
                    }
                }
                guard entry.archive.recognitionObservations.count + newObservations.count <= 60_000 else {
                    throw TranscriptionFailure("实时字幕文件与录音不匹配或时间无效。")
                }
            }

            // Unified monotonic merge: distinguish stale/late snapshots from authoritative
            // forward snapshots so stale prefixes never delete higher-progress drafts/finals,
            // while authoritative updates (e.g. Doubao full-text final frames or normal draft
            // retractions) cleanly replace the connection's segments without duplicating old ones.
            let merged = try Self.mergeConnectionSegments(
                existingSegments: entry.archive.segments,
                existingByID: entry.segmentByID,
                existingConnection: previousConnection,
                incomingConnection: connection,
                incoming: segments,
                strictCrossConnection: true,
                externallyLoadedSegmentIDs: entry.externallyLoadedSegmentIDs
            )

            // Filter out stale translation inputs whose corresponding segment was rejected as stale.
            let effectiveTranslationInputs: [LiveCaptionSegment]
            if translationInputs.isEmpty {
                effectiveTranslationInputs = []
            } else {
                effectiveTranslationInputs = translationInputs.filter { input in
                    if let existing = entry.segmentByID[input.id],
                       existing.connectionID == connection.id,
                       Self.shouldKeepExistingSegment(existing, over: input) {
                        return false
                    }
                    return true
                }
            }

            // Validate glossary/translation inputs before mutating state.
            let glossary: [String: String]
            if let options, options.translation, !effectiveTranslationInputs.isEmpty {
                for input in effectiveTranslationInputs {
                    guard input.text.utf8.count <= 65536 else {
                        throw TranscriptionFailure("实时字幕文件与录音不匹配或时间无效。")
                    }
                }
                glossary = try ConfirmedTermStore().effective(recordingID: sessionID).glossary(target: options.targetLanguage)
            } else {
                glossary = [:]
            }

            // Append new observations to append-only JSONL sidecar first (O(1) append under session lock).
            if !newObservations.isEmpty {
                let sidecarRecords = newObservations.map { ObservationSidecarEntry(kind: .observation, observation: $0) }
                try appendSidecarEntriesLocked(sidecarRecords, sessionID: sessionID, entry: entry)
            }

            let previousComplete = entry.archive.complete
            let previousPartial = entry.archive.partial
            let previousMessage = entry.archive.message

            let effectiveConnection = previousConnection.map {
                Self.mergeConnectionRecord(existing: $0, incoming: connection, isStaleSnapshot: merged.isStaleSnapshot)
            } ?? connection

            entry.archive.schemaVersion = max(3, entry.archive.schemaVersion)
            entry.archive.recognitionMode = mode
            entry.archive.segments = merged.allSegments
            if let index = entry.archive.connections.firstIndex(where: { $0.id == connection.id }) {
                entry.archive.connections[index] = effectiveConnection
            } else {
                entry.archive.connections.append(effectiveConnection)
            }

            if !newObservations.isEmpty {
                for obs in newObservations {
                    let idx = entry.archive.recognitionObservations.count
                    entry.archive.recognitionObservations.append(obs)
                    entry.observationIDs.insert(obs.id)
                    entry.syncedObservationIDs.insert(obs.id)
                    entry.observationIndicesByKey[ObservationLookupKey(segmentID: obs.segmentID, revision: obs.revision), default: []].append(idx)
                }
            }

            var pendingTranslationBatches: [PendingTranslationEnqueue] = []
            if let options, options.translation, !effectiveTranslationInputs.isEmpty {
                entry.archive.schemaVersion = 3
                entry.archive.enqueueTranslations(effectiveTranslationInputs, options: options, runID: runID, glossary: glossary)
                guard entry.archive.translationJobs.count <= 60_000 else {
                    throw TranscriptionFailure("实时字幕已达到单次文本上限，已有归档已保留。")
                }
                pendingTranslationBatches.append(PendingTranslationEnqueue(
                    inputs: effectiveTranslationInputs,
                    options: options,
                    runID: runID,
                    glossary: glossary
                ))
            }
            if !entry.archive.translationJobs.isEmpty {
                entry.archive.projectTranslations()
            }
            entry.archive.refreshCompletion()
            entry.bumpUpdateRevision()

            // Keep segmentByID synchronized with current segments.
            entry.segmentByID.removeAll(keepingCapacity: true)
            for segment in entry.archive.segments { entry.segmentByID[segment.id] = segment }
            if !entry.externallyLoadedSegmentIDs.isEmpty {
                for id in merged.clearedExternalSegmentIDs {
                    entry.externallyLoadedSegmentIDs.remove(id)
                }
                entry.externallyLoadedSegmentIDs = entry.externallyLoadedSegmentIDs.filter { entry.segmentByID[$0] != nil }
            }

            entry.dirty = true
            entry.recordPending(.updateConnection(
                mode: mode,
                connection: merged.isStaleSnapshot ? connection : effectiveConnection,
                segments: segments,
                translationBatches: pendingTranslationBatches
            ), isStaleSnapshot: merged.isStaleSnapshot)
            commitEntry(entry, for: key)

            let connectionChanged = previousConnection == nil
                || previousConnection?.state != effectiveConnection.state
                || previousConnection?.complete != effectiveConnection.complete
                || ["completed", "cancelled", "failed"].contains(effectiveConnection.state)
            let completionStateChanged = entry.archive.complete != previousComplete
                || entry.archive.partial != previousPartial
                || entry.archive.message != previousMessage
            let shouldFlushImmediately = isNew || !entry.persistedOnDisk || merged.hasNewFinalSegment || connectionChanged || completionStateChanged

            if shouldFlushImmediately {
                try flushKeyLocked(key, sessionID: sessionID)
            } else {
                try scheduleThrottledFlushLocked(for: key, sessionID: sessionID)
            }
            return entry.archive
        }
    }

    private struct MergedConnectionSegments {
        var allSegments: [LiveCaptionSegment]
        var clearedExternalSegmentIDs: [String]
        var hasNewFinalSegment: Bool
        var isStaleSnapshot: Bool
    }

    private nonisolated static func segmentsByID(_ segments: [LiveCaptionSegment]) -> [String: LiveCaptionSegment] {
        var map: [String: LiveCaptionSegment] = [:]
        map.reserveCapacity(segments.count)
        for segment in segments { map[segment.id] = segment }
        return map
    }

    private nonisolated static func shouldKeepExistingSegment(_ existing: LiveCaptionSegment, over incoming: LiveCaptionSegment) -> Bool {
        existing.revision > incoming.revision || (existing.final && !incoming.final)
    }

    private nonisolated static func segmentAdvances(_ incoming: LiveCaptionSegment, over existing: LiveCaptionSegment) -> Bool {
        incoming.revision > existing.revision
            || (!existing.final && incoming.final)
            || incoming.text != existing.text
            || abs(incoming.start - existing.start) > 1e-6
            || abs(incoming.end - existing.end) > 1e-6
    }

    private nonisolated static func segmentContentMatches(_ lhs: LiveCaptionSegment, _ rhs: LiveCaptionSegment) -> Bool {
        lhs.id == rhs.id
            && lhs.connectionID == rhs.connectionID
            && lhs.source == rhs.source
            && lhs.revision == rhs.revision
            && lhs.final == rhs.final
            && lhs.text == rhs.text
            && abs(lhs.start - rhs.start) <= 1e-6
            && abs(lhs.end - rhs.end) <= 1e-6
    }

    private nonisolated static func mergeConnectionRecord(existing: CaptionConnection, incoming: CaptionConnection, isStaleSnapshot: Bool) -> CaptionConnection {
        let terminalStates = ["completed", "cancelled", "failed"]
        if terminalStates.contains(existing.state) && !terminalStates.contains(incoming.state) {
            return existing
        }
        var merged = incoming
        if isStaleSnapshot || (!terminalStates.contains(incoming.state) && existing.end > incoming.end) {
            merged.end = max(existing.end, incoming.end)
            merged.complete = existing.complete || incoming.complete
        }
        return merged
    }

    private nonisolated static func mergeConnectionSegments(
        existingSegments: [LiveCaptionSegment],
        existingByID: [String: LiveCaptionSegment],
        existingConnection: CaptionConnection?,
        incomingConnection: CaptionConnection,
        incoming: [LiveCaptionSegment],
        strictCrossConnection: Bool,
        externallyLoadedSegmentIDs: Set<String> = []
    ) throws -> MergedConnectionSegments {
        let connectionID = incomingConnection.id
        let terminalStates: Set<String> = ["completed", "cancelled", "failed"]
        var incomingIDs: Set<String> = []
        incomingIDs.reserveCapacity(incoming.count)
        var hasNewFinalSegment = false
        var hadStaleSegment = false
        var hasSegmentProgress = false
        var clearedExternalSegmentIDs: [String] = []
        var mergedForConnection: [LiveCaptionSegment] = []
        mergedForConnection.reserveCapacity(incoming.count)

        for raw in incoming {
            if strictCrossConnection {
                guard incomingIDs.insert(raw.id).inserted else {
                    throw TranscriptionFailure("实时字幕文件与录音不匹配或时间无效。")
                }
            } else {
                guard incomingIDs.insert(raw.id).inserted else { continue }
            }

            var segment = raw
            if let existing = existingByID[segment.id] {
                if existing.connectionID != connectionID {
                    if strictCrossConnection {
                        throw TranscriptionFailure("实时字幕文件与录音不匹配或时间无效。")
                    }
                    continue
                }
                if shouldKeepExistingSegment(existing, over: segment) {
                    hadStaleSegment = true
                    mergedForConnection.append(existing)
                    continue
                }
                if segmentAdvances(segment, over: existing) {
                    hasSegmentProgress = true
                    if !externallyLoadedSegmentIDs.isEmpty, externallyLoadedSegmentIDs.contains(segment.id) {
                        clearedExternalSegmentIDs.append(segment.id)
                    }
                }
                if existing.translation?.targetLanguage == segment.translation?.targetLanguage {
                    segment.translation?.text = existing.translation?.text
                }
                if segment.final && (!existing.final || existing.revision != segment.revision || existing.text != segment.text) {
                    hasNewFinalSegment = true
                }
            } else {
                hasSegmentProgress = true
                if !externallyLoadedSegmentIDs.isEmpty, externallyLoadedSegmentIDs.contains(segment.id) {
                    clearedExternalSegmentIDs.append(segment.id)
                }
                if segment.final {
                    hasNewFinalSegment = true
                }
            }
            mergedForConnection.append(segment)
        }

        // Partition existing segments into other connections vs omitted segments of this connection.
        var otherSegments: [LiveCaptionSegment] = []
        var omittedSameConnectionSegments: [LiveCaptionSegment] = []
        for existing in existingSegments {
            if existing.connectionID != connectionID {
                otherSegments.append(existing)
            } else if !incomingIDs.contains(existing.id) {
                omittedSameConnectionSegments.append(existing)
            }
        }

        let existingIsTerminal = existingConnection.map { terminalStates.contains($0.state) } ?? false
        let incomingIsTerminal = terminalStates.contains(incomingConnection.state)
        let connectionAudioBehind = existingConnection.map { incomingConnection.end + 1e-6 < $0.end } ?? false
        let connectionAudioAdvanced = existingConnection.map { incomingConnection.end > $0.end + 1e-6 } ?? false
        let connectionStateRegressed = existingIsTerminal && !incomingIsTerminal
        let enteredTerminalState = (!existingIsTerminal && incomingIsTerminal)
            || (existingConnection.map { !$0.complete && incomingConnection.complete } ?? incomingConnection.complete)

        // Limit no-progress strict-subset protection to segments that truly came from or changed
        // via external disk updates (compared against the last-synced baseline) and already-finalized
        // omitted segments, so a single producer can retract its own non-final draft at the same
        // connection.end even if another instance updates non-segment fields (e.g. recordControls).
        let protectOmittedSubset = (!externallyLoadedSegmentIDs.isEmpty && omittedSameConnectionSegments.contains { externallyLoadedSegmentIDs.contains($0.id) })
            || omittedSameConnectionSegments.contains(where: \.final)

        let isNoProgressStrictSubset = !omittedSameConnectionSegments.isEmpty
            && protectOmittedSubset
            && !hasSegmentProgress
            && !enteredTerminalState
            && !connectionAudioAdvanced

        let isStaleSnapshot = connectionAudioBehind
            || connectionStateRegressed
            || hadStaleSegment
            || isNoProgressStrictSubset

        // Protect all existing on-disk segments for this connection when the incoming snapshot is
        // stale. For authoritative non-stale snapshots:
        // - Empty incoming snapshots (e.g. Doubao final frames with {"text":"","utterances":[]})
        //   must preserve already-finalized segments (and their projected translations).
        // - Non-empty authoritative snapshots (e.g. Doubao merged full-text final frames or
        //   same-producer draft retractions) cleanly replace the connection's segments.
        if isStaleSnapshot {
            mergedForConnection.append(contentsOf: omittedSameConnectionSegments)
        } else if incoming.isEmpty {
            mergedForConnection.append(contentsOf: omittedSameConnectionSegments.filter(\.final))
        }

        guard otherSegments.count + mergedForConnection.count <= 20_000 else {
            throw TranscriptionFailure("实时字幕已达到单次文本上限，已有归档已保留。")
        }

        var combined: [LiveCaptionSegment]
        if otherSegments.isEmpty {
            combined = mergedForConnection
        } else {
            combined = otherSegments
            combined.append(contentsOf: mergedForConnection)
        }
        if !areSegmentsSorted(combined) {
            combined.sort { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
        }
        return MergedConnectionSegments(
            allSegments: combined,
            clearedExternalSegmentIDs: clearedExternalSegmentIDs,
            hasNewFinalSegment: hasNewFinalSegment,
            isStaleSnapshot: isStaleSnapshot
        )
    }

    private func replayPendingMutationsLocked(_ mutations: [PendingCaptionMutation], into entry: CachedSession, sessionID: String) throws {
        for mutation in mutations {
            switch mutation {
            case let .recordControls(time, mode, options, newObserver):
                _ = Self.applyRecordControlsMutation(to: &entry.archive, at: time, mode: mode, options: options, newObserver: newObserver)
            case let .updateConnection(mode, connection, segments, translationBatches):
                let existingConn = entry.archive.connections.first(where: { $0.id == connection.id })
                if let sealed = existingConn,
                   ["completed", "cancelled", "failed"].contains(sealed.state),
                   !["completed", "cancelled", "failed"].contains(connection.state) {
                    continue
                }

                guard let merged = try? Self.mergeConnectionSegments(
                    existingSegments: entry.archive.segments,
                    existingByID: entry.segmentByID,
                    existingConnection: existingConn,
                    incomingConnection: connection,
                    incoming: segments,
                    strictCrossConnection: false,
                    externallyLoadedSegmentIDs: entry.externallyLoadedSegmentIDs
                ) else {
                    continue
                }

                let effectiveConnection = existingConn.map {
                    Self.mergeConnectionRecord(existing: $0, incoming: connection, isStaleSnapshot: merged.isStaleSnapshot)
                } ?? connection

                entry.archive.schemaVersion = max(3, entry.archive.schemaVersion)
                entry.archive.recognitionMode = mode
                entry.archive.segments = merged.allSegments
                if let index = entry.archive.connections.firstIndex(where: { $0.id == connection.id }) {
                    entry.archive.connections[index] = effectiveConnection
                } else {
                    entry.archive.connections.append(effectiveConnection)
                }
                for batch in translationBatches where batch.options.translation && !batch.inputs.isEmpty {
                    if !batch.runID.isEmpty, entry.archive.translationSealedRuns.contains(batch.runID) {
                        continue
                    }
                    let validInputs = batch.inputs.filter { input in
                        if let existing = entry.segmentByID[input.id],
                           existing.connectionID == connection.id,
                           Self.shouldKeepExistingSegment(existing, over: input) {
                            return false
                        }
                        return true
                    }
                    guard !validInputs.isEmpty else { continue }
                    entry.archive.schemaVersion = 3
                    entry.archive.enqueueTranslations(validInputs, options: batch.options, runID: batch.runID, glossary: batch.glossary)
                }
                if !entry.archive.translationJobs.isEmpty {
                    entry.archive.projectTranslations()
                }
                entry.archive.refreshCompletion()
                entry.segmentByID.removeAll(keepingCapacity: true)
                for segment in entry.archive.segments { entry.segmentByID[segment.id] = segment }
                if !entry.externallyLoadedSegmentIDs.isEmpty {
                    for id in merged.clearedExternalSegmentIDs {
                        entry.externallyLoadedSegmentIDs.remove(id)
                    }
                    entry.externallyLoadedSegmentIDs = entry.externallyLoadedSegmentIDs.filter { entry.segmentByID[$0] != nil }
                }
            case let .translationAck(jobID, attemptID, producerID, uptime, date):
                if let jobIndex = entry.archive.translationJobs.firstIndex(where: { $0.id == jobID }),
                   let attemptIndex = entry.archive.translationJobs[jobIndex].attempts.lastIndex(where: { $0.id == attemptID }) {
                    let item = entry.archive.translationJobs[jobIndex].attempts[attemptIndex]
                    if item.producerID == producerID, item.displayedUptime == nil,
                       let received = item.receivedUptime, uptime >= received {
                        entry.archive.translationJobs[jobIndex].attempts[attemptIndex].displayedUptime = uptime
                        entry.archive.translationJobs[jobIndex].attempts[attemptIndex].displayedAt = date
                    }
                }
            }
        }
        entry.rebuildIndices()
    }

    func flushEntryImmediatelyLocked(_ sessionID: String) throws {
        let key = try normalizedID(sessionID)
        try flushKeyLocked(key, sessionID: sessionID)
    }

    func markDirtyAndScheduleFlushLocked(_ sessionID: String) throws {
        let key = try normalizedID(sessionID)
        cache[key]?.dirty = true
        try scheduleThrottledFlushLocked(for: key, sessionID: sessionID)
    }

    func ensureScheduledFlushTask(for sessionID: String) {
        guard let key = try? normalizedID(sessionID), let entry = cache[key], entry.dirty, flushTasks[key] == nil else { return }
        scheduleRetryFlushTask(for: key)
    }

    private nonisolated static func preadAll(fd: Int32, offset: Int64, length: Int) throws -> Data {
        var data = Data(count: length)
        var totalRead = 0
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while totalRead < length {
                let n = Darwin.pread(fd, base.advanced(by: totalRead), length - totalRead, off_t(offset + Int64(totalRead)))
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else {
                    throw TranscriptionFailure("无法读取实时字幕观测文件（\(String(cString: strerror(errno)))）。")
                }
                if n == 0 { break }
                totalRead += n
            }
        }
        if totalRead < length {
            data.removeSubrange(totalRead..<length)
        }
        return data
    }

    private nonisolated static func inspectSidecarTailLocked(fd: Int32) throws -> (fileSize: Int64, truncateOffset: Int64?, endsWithNewline: Bool) {
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw TranscriptionFailure("无法检查实时字幕观测文件状态（\(String(cString: strerror(errno)))）。")
        }
        let fileSize = Int64(info.st_size)
        guard fileSize > 0 else { return (0, nil, true) }

        var windowSize = min(fileSize, Int64(4096))
        var lineAbsStart: Int64 = 0
        var lineData = Data()
        var endsWithNewline = true

        while true {
            let windowStart = fileSize - windowSize
            let buf = try preadAll(fd: fd, offset: windowStart, length: Int(windowSize))
            guard !buf.isEmpty else { return (0, nil, true) }
            endsWithNewline = (buf.last == 0x0A)

            var lineEnd = buf.count
            while lineEnd > 0 && buf[lineEnd - 1] == 0x0A {
                lineEnd -= 1
            }
            if lineEnd == 0 {
                if windowStart == 0 {
                    return (fileSize, nil, true)
                }
                windowSize = min(fileSize, windowSize * 2)
                continue
            }

            var lineStartInBuf: Int? = nil
            var idx = lineEnd - 1
            while true {
                if buf[idx] == 0x0A {
                    lineStartInBuf = idx + 1
                    break
                }
                if idx == 0 { break }
                idx -= 1
            }

            if let foundStart = lineStartInBuf {
                lineAbsStart = windowStart + Int64(foundStart)
                lineData = buf.subdata(in: foundStart..<lineEnd)
                break
            } else if windowStart == 0 {
                lineAbsStart = 0
                lineData = buf.subdata(in: 0..<lineEnd)
                break
            } else {
                windowSize = min(fileSize, windowSize * 2)
            }
        }

        if (try? JSONDecoder().decode(ObservationSidecarEntry.self, from: lineData)) != nil {
            return (fileSize, nil, endsWithNewline)
        }
        return (fileSize, lineAbsStart, true)
    }

    func appendSidecarEntriesLocked(_ entries: [ObservationSidecarEntry], sessionID: String, entry: CachedSession) throws {
        guard !entries.isEmpty else { return }
        try ensureDirectory()
        let path = try sidecarFile(sessionID)
        let fd = open(path.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw TranscriptionFailure("无法写入实时字幕观测文件（\(String(cString: strerror(errno)))）。")
        }
        defer { close(fd) }
        _ = fchmod(fd, 0o600)

        let tail = try Self.inspectSidecarTailLocked(fd: fd)
        let validEndOffset: Int64
        if let truncateOffset = tail.truncateOffset {
            guard ftruncate(fd, off_t(truncateOffset)) == 0 else {
                throw TranscriptionFailure("无法修复实时字幕观测文件尾行。")
            }
            validEndOffset = truncateOffset
        } else {
            validEndOffset = tail.fileSize
        }

        let encoder = JSONEncoder()
        var payload = Data()
        payload.reserveCapacity(entries.count * 256)
        if !tail.endsWithNewline && tail.truncateOffset == nil {
            payload.append(0x0A)
        }
        for item in entries {
            payload.append(try encoder.encode(item))
            payload.append(0x0A)
        }

        guard lseek(fd, off_t(validEndOffset), SEEK_SET) >= 0 else {
            throw TranscriptionFailure("无法定位实时字幕观测文件末尾。")
        }
        do {
            try payload.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else {
                        throw TranscriptionFailure("无法写入实时字幕观测文件（\(String(cString: strerror(errno)))）。")
                    }
                    offset += written
                }
            }
        } catch {
            // Roll back any partial bytes written so the tail stays valid; next write will also re-inspect the tail under lock.
            _ = ftruncate(fd, off_t(validEndOffset))
            var afterErrorInfo = stat()
            if fstat(fd, &afterErrorInfo) == 0 {
                entry.diskState.sidecar = DiskFileIdentity.from(afterErrorInfo)
            }
            throw error
        }

        var afterInfo = stat()
        if fstat(fd, &afterInfo) == 0 {
            entry.diskState.sidecar = DiskFileIdentity.from(afterInfo)
        } else {
            entry.diskState.sidecar = DiskFileIdentity.of(path)
        }
        persistedBytesWritten += Int64(payload.count)
        sidecarAppendCount += 1
    }

    private func flushKeyLocked(_ key: String, sessionID: String) throws {
        // Ensure we never overwrite newer disk data written by another LiveCaptionStore instance.
        guard let entry = try loadEntryLocked(sessionID), entry.dirty else { return }

        // Migrate any unsynced legacy inline observations to sidecar before stripping them from main JSON.
        if entry.hasUnsyncedLegacyInlineObservations {
            let unsynced = entry.archive.recognitionObservations.filter { !entry.syncedObservationIDs.contains($0.id) }
            if !unsynced.isEmpty {
                let records = unsynced.map { ObservationSidecarEntry(kind: .observation, observation: $0) }
                try appendSidecarEntriesLocked(records, sessionID: entry.archive.sessionID, entry: entry)
                for obs in unsynced { entry.syncedObservationIDs.insert(obs.id) }
            }
            entry.hasUnsyncedLegacyInlineObservations = false
        }

        let value = entry.archive
        guard value.segments.count <= 20_000, value.translationJobs.count <= 60_000, value.translationVersions.count <= 100 else {
            throw TranscriptionFailure("实时字幕已达到单次文本上限，已有归档已保留。")
        }
        let data = try encodeMainArchive(value)
        try ensureDirectory()
        let path = try file(value.sessionID)
        try data.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)

        flushTasks.removeValue(forKey: key)?.cancel()
        entry.dirty = false
        entry.pendingMutations.removeAll(keepingCapacity: true)
        entry.persistedOnDisk = true
        entry.diskState.main = DiskFileIdentity.of(path)
        entry.syncedSegmentsByID = Self.segmentsByID(value.segments)
        entry.lastFlushedAt = .now
        persistedBytesWritten += Int64(data.count)
        mainJSONWriteCount += 1
        clearScheduledFlushError(for: key, sessionID: value.sessionID)
    }

    private func scheduleThrottledFlushLocked(for key: String, sessionID: String) throws {
        guard let entry = cache[key], entry.dirty else { return }
        let now = ContinuousClock.now
        if let last = entry.lastFlushedAt {
            let elapsed = last.duration(to: now)
            if elapsed >= flushInterval {
                try flushKeyLocked(key, sessionID: sessionID)
                return
            }
            if flushTasks[key] == nil {
                let remaining = flushInterval - elapsed
                flushTasks[key] = Task { [weak self] in
                    try? await Task.sleep(for: remaining)
                    guard !Task.isCancelled else { return }
                    await self?.performScheduledFlush(key)
                }
            }
        } else {
            try flushKeyLocked(key, sessionID: sessionID)
        }
    }

    private func scheduleRetryFlushTask(for key: String) {
        guard flushTasks[key] == nil else { return }
        let delay = flushInterval
        flushTasks[key] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.performScheduledFlush(key)
        }
    }

    private func clearScheduledFlushError(for key: String, sessionID: String) {
        let hadError = scheduledFlushErrors.removeValue(forKey: key) != nil
        if scheduledFlushErrors.isEmpty {
            lastScheduledFlushError = nil
        }
        if hadError {
            flushErrorCallback.invoke(sessionID: sessionID, errorMessage: nil)
        }
    }

    private func performScheduledFlush(_ key: String) {
        flushTasks.removeValue(forKey: key)
        guard let entry = cache[key], entry.dirty else { return }
        let sessionID = entry.archive.sessionID
        do {
            try withSessionLock(sessionID, shared: false, createDirectory: true) {
                try flushKeyLocked(key, sessionID: sessionID)
            }
        } catch {
            let errorMessage = error.localizedDescription
            scheduledFlushErrors[key] = errorMessage
            lastScheduledFlushError = errorMessage
            flushErrorCallback.invoke(sessionID: sessionID, errorMessage: errorMessage)
            if let current = cache[key], current.dirty {
                scheduleRetryFlushTask(for: key)
            }
        }
    }

    private nonisolated func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func encodeMainArchive(_ value: LiveCaptionArchive) throws -> Data {
        var stripped = value
        stripped.recognitionObservations = []
        let data = try JSONEncoder().encode(stripped)
        guard data.count <= 16 * 1_048_576 else { throw TranscriptionFailure("实时字幕已达到单次保存上限。") }
        return data
    }

    private nonisolated static func areSegmentsSorted(_ segments: [LiveCaptionSegment]) -> Bool {
        guard segments.count > 1 else { return true }
        for index in 1..<segments.count {
            let lhs = segments[index - 1], rhs = segments[index]
            if lhs.start > rhs.start || (lhs.start == rhs.start && lhs.id > rhs.id) { return false }
        }
        return true
    }

    private nonisolated static func isValidSegment(_ segment: LiveCaptionSegment) -> Bool {
        segment.start.isFinite && segment.end.isFinite
            && segment.start >= 0 && segment.end >= segment.start && segment.end <= 172800
            && segment.text.utf8.count <= 65536
            && (segment.translation?.text?.utf8.count ?? 0) <= 65536
    }

    private nonisolated static func isValidObservation(_ obs: CaptionRecognitionObservation) -> Bool {
        obs.receivedUptime.isFinite && obs.receivedUptime >= 0
            && (obs.audioReadUptime.map { $0.isFinite && $0 >= 0 } ?? true)
            && (obs.displayedUptime.map { $0.isFinite && $0 >= 0 } ?? true)
    }

    private nonisolated static func validate(_ value: LiveCaptionArchive) throws {
        guard [1, 2, 3].contains(value.schemaVersion), UUID(uuidString: value.sessionID) != nil, value.segments.count <= 20_000,
              Set(value.segments.map(\.id)).count == value.segments.count,
              value.segments.allSatisfy(isValidSegment),
              value.coverage.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start && $0.end <= 172800 }),
              value.translationJobs.count <= 60_000, value.translationVersions.count <= 100, value.translationSealedRuns.count <= 1000,
              value.recognitionObservations.count <= 60_000,
              Set(value.recognitionObservations.map(\.id)).count == value.recognitionObservations.count,
              value.recognitionObservations.allSatisfy(isValidObservation),
              Set(value.translationJobs.map(\.id)).count == value.translationJobs.count,
              Set(value.translationVersions.map(\.id)).count == value.translationVersions.count,
              value.translationJobs.allSatisfy({ job in job.input.utf8.count <= 65536 && job.attempts.count <= 3 && (job.versionID.map { id in value.translationVersions.contains { $0.id == id } } ?? true) }) else { throw TranscriptionFailure("实时字幕文件与录音不匹配或时间无效。") }
        for version in value.translationVersions {
            guard UUID(uuidString: version.id) != nil, version.segments.count <= 20_000,
                  Set(version.segments.map(\.id)).count == version.segments.count,
                  version.segments.allSatisfy(isValidSegment) else { throw TranscriptionFailure("字幕版本无效，已有归档已保留。") }
        }
    }

    nonisolated func normalizedID(_ sessionID: String) throws -> String {
        guard let id = UUID(uuidString: sessionID) else { throw TranscriptionFailure("实时字幕的录音标识无效。") }
        return id.uuidString.lowercased()
    }

    private nonisolated func file(_ sessionID: String) throws -> URL {
        try directory.appendingPathComponent(normalizedID(sessionID) + ".json")
    }

    nonisolated func sidecarFile(_ sessionID: String) throws -> URL {
        try directory.appendingPathComponent(normalizedID(sessionID) + ".observations.jsonl")
    }

    private nonisolated func lockFile(_ sessionID: String) throws -> URL {
        try directory.appendingPathComponent(normalizedID(sessionID) + ".lock")
    }
}
