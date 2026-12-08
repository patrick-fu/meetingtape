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

public actor LiveCaptionStore {
    private let directory: URL
    private let flushInterval: Duration
    private var cache: [String: CachedSession] = [:]
    public private(set) var persistedBytesWritten: Int64 = 0
    public private(set) var mainJSONWriteCount = 0
    public private(set) var sidecarAppendCount = 0

    final class CachedSession {
        var archive: LiveCaptionArchive
        var dirty = false
        var persistedOnDisk = false
        var segmentByID: [String: LiveCaptionSegment] = [:]
        var observationIDs: Set<String> = []
        var observationIndicesByKey: [ObservationLookupKey: [Int]] = [:]
        var syncedObservationIDs: Set<String> = []
        var hasUnsyncedLegacyInlineObservations = false
        var sidecarTruncateOffset: Int64?
        var sidecarEndsWithNewline = true
        var flushTask: Task<Void, Never>?
        var lastFlushedAt: ContinuousClock.Instant?

        init(archive: LiveCaptionArchive, persistedOnDisk: Bool, syncedObservationIDs: Set<String> = [],
             hasUnsyncedLegacyInlineObservations: Bool = false, sidecarTruncateOffset: Int64? = nil,
             sidecarEndsWithNewline: Bool = true) {
            self.archive = archive
            self.persistedOnDisk = persistedOnDisk
            self.syncedObservationIDs = syncedObservationIDs
            self.hasUnsyncedLegacyInlineObservations = hasUnsyncedLegacyInlineObservations
            self.sidecarTruncateOffset = sidecarTruncateOffset
            self.sidecarEndsWithNewline = sidecarEndsWithNewline
            rebuildIndices()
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
    }

    public init(directory: URL? = nil, flushInterval: Duration = .seconds(3)) {
        let library = ProcessInfo.processInfo.environment["MEETINGTAPE_LIBRARY_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MeetingTape")
        self.directory = directory ?? library.appendingPathComponent("LiveCaptions")
        self.flushInterval = flushInterval
    }

    public func load(_ sessionID: String) throws -> LiveCaptionArchive? {
        try loadEntry(sessionID)?.archive
    }

    public nonisolated func readSnapshot(_ sessionID: String) throws -> LiveCaptionArchive? {
        try readSnapshotDetailed(sessionID)?.archive
    }

    private struct DiskSnapshot {
        var archive: LiveCaptionArchive
        var syncedObservationIDs: Set<String>
        var hasUnsyncedLegacyInlineObservations: Bool
        var sidecarTruncateOffset: Int64?
        var sidecarEndsWithNewline: Bool
    }

    private nonisolated func readSnapshotDetailed(_ sessionID: String) throws -> DiskSnapshot? {
        let path = try file(sessionID)
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        let size = try path.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 16 * 1_048_576 else { throw TranscriptionFailure("实时字幕文件过大。") }
        var value = try JSONDecoder().decode(LiveCaptionArchive.self, from: Data(contentsOf: path))
        guard UUID(uuidString: value.sessionID) == UUID(uuidString: sessionID) else { throw TranscriptionFailure("实时字幕文件与录音不匹配。") }
        let inlineObservationIDs = Set(value.recognitionObservations.map(\.id))
        var syncedObservationIDs: Set<String> = []
        var sidecarTruncateOffset: Int64?
        var sidecarEndsWithNewline = true

        let sidecar = try sidecarFile(sessionID)
        if FileManager.default.fileExists(atPath: sidecar.path) {
            let sidecarSize = try sidecar.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard sidecarSize <= 64 * 1_048_576 else { throw TranscriptionFailure("实时字幕观测文件过大。") }
            let raw = try Data(contentsOf: sidecar)
            if !raw.isEmpty {
                sidecarEndsWithNewline = raw.last == 0x0A
                var knownIndex: [String: Int] = [:]
                knownIndex.reserveCapacity(value.recognitionObservations.count)
                var byKey: [ObservationLookupKey: [Int]] = [:]
                for (index, item) in value.recognitionObservations.enumerated() {
                    knownIndex[item.id] = index
                    byKey[ObservationLookupKey(segmentID: item.segmentID, revision: item.revision), default: []].append(index)
                }

                // Split raw data into line ranges preserving exact byte offsets so we can detect truncated tails.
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
                            sidecarTruncateOffset = Int64(span.start)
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
            syncedObservationIDs: syncedObservationIDs,
            hasUnsyncedLegacyInlineObservations: hasUnsyncedLegacy,
            sidecarTruncateOffset: sidecarTruncateOffset,
            sidecarEndsWithNewline: sidecarEndsWithNewline
        )
    }

    func loadEntry(_ sessionID: String) throws -> CachedSession? {
        let key = try normalizedID(sessionID)
        if let cached = cache[key] { return cached }
        guard let loaded = try readSnapshotDetailed(sessionID) else { return nil }
        let entry = CachedSession(
            archive: loaded.archive,
            persistedOnDisk: true,
            syncedObservationIDs: loaded.syncedObservationIDs,
            hasUnsyncedLegacyInlineObservations: loaded.hasUnsyncedLegacyInlineObservations,
            sidecarTruncateOffset: loaded.sidecarTruncateOffset,
            sidecarEndsWithNewline: loaded.sidecarEndsWithNewline
        )
        cache[key] = entry
        return entry
    }

    func loadOrCreateEntry(_ sessionID: String) throws -> (entry: CachedSession, isNew: Bool) {
        if let existing = try loadEntry(sessionID) { return (existing, false) }
        return (CachedSession(archive: LiveCaptionArchive(sessionID: sessionID), persistedOnDisk: false), true)
    }

    func commitEntry(_ entry: CachedSession, for key: String) {
        cache[key] = entry
    }

    public func save(_ value: LiveCaptionArchive) throws {
        try Self.validate(value)
        let key = try normalizedID(value.sessionID)
        guard value.segments.count <= 20_000, value.translationJobs.count <= 60_000, value.translationVersions.count <= 100 else {
            throw TranscriptionFailure("实时字幕已达到单次文本上限，已有归档已保留。")
        }

        let mainData = try encodeMainArchive(value)
        try ensureDirectory()

        // Ensure sidecar holds all observations before writing main JSON without inline observations.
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

        cache[key]?.flushTask?.cancel()
        let entry = CachedSession(
            archive: value,
            persistedOnDisk: true,
            syncedObservationIDs: Set(value.recognitionObservations.map(\.id)),
            hasUnsyncedLegacyInlineObservations: false,
            sidecarTruncateOffset: nil,
            sidecarEndsWithNewline: true
        )
        entry.lastFlushedAt = .now
        cache[key] = entry
    }

    public func flush(_ sessionID: String) throws {
        let key = try normalizedID(sessionID)
        try flushKey(key)
    }

    public func flushAll() throws {
        var firstError: (any Error)?
        for key in Array(cache.keys) {
            do { try flushKey(key) }
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    public func recordControls(_ sessionID: String, at time: Double, mode: RecognitionMode, options: SubtitleOptions, newObserver: Bool = false) throws {
        try recordControls(sessionID, at: time, mode: mode, options: options, newObserver: newObserver, flushImmediately: false)
    }

    public func recordControls(_ sessionID: String, at time: Double, mode: RecognitionMode, options: SubtitleOptions, newObserver: Bool, flushImmediately: Bool) throws {
        guard time.isFinite, time >= 0, time <= 172800 else { throw TranscriptionFailure("字幕覆盖时间无效。") }
        let key = try normalizedID(sessionID)
        let (entry, isNew) = try loadOrCreateEntry(sessionID)
        let previousMode = entry.archive.recognitionMode
        let previousPartial = entry.archive.partial
        let previousComplete = entry.archive.complete
        let previousCoverageCount = entry.archive.coverage.count

        entry.archive.schemaVersion = max(3, entry.archive.schemaVersion)
        entry.archive.recognitionMode = mode
        for source in mode.sources {
            for feature in ["transcription", "translation"] {
                let enabled = feature == "transcription" ? options.transcription : options.translation
                let state = enabled ? "enabled" : "disabled"
                let target = feature == "translation" ? options.targetLanguage : nil
                if let last = entry.archive.coverage.lastIndex(where: { $0.source == source && $0.feature == feature }) {
                    guard time >= entry.archive.coverage[last].end else { continue }
                    if newObserver, time > entry.archive.coverage[last].end {
                        entry.archive.coverage.append(CaptionCoverage(id: UUID().uuidString.lowercased(), start: entry.archive.coverage[last].end, end: time, source: source, feature: feature, state: "unknown", targetLanguage: nil))
                        entry.archive.coverage.append(CaptionCoverage(id: UUID().uuidString.lowercased(), start: time, end: time, source: source, feature: feature, state: state, targetLanguage: target))
                        continue
                    }
                    entry.archive.coverage[last].end = time
                    if entry.archive.coverage[last].state == state && entry.archive.coverage[last].targetLanguage == target { continue }
                } else if time > 0 {
                    entry.archive.coverage.append(CaptionCoverage(id: UUID().uuidString.lowercased(), start: 0, end: time, source: source, feature: feature, state: "unknown", targetLanguage: nil))
                }
                entry.archive.coverage.append(CaptionCoverage(id: UUID().uuidString.lowercased(), start: time, end: time, source: source, feature: feature, state: state, targetLanguage: target))
            }
        }
        entry.archive.updateRevision += 1
        entry.archive.partial = entry.archive.partial || entry.archive.hasCoverageGaps
        if entry.archive.partial { entry.archive.complete = false }
        entry.dirty = true
        commitEntry(entry, for: key)

        let structuralChange = flushImmediately || isNew || !entry.persistedOnDisk || newObserver
            || mode != previousMode
            || entry.archive.coverage.count != previousCoverageCount
            || entry.archive.partial != previousPartial
            || entry.archive.complete != previousComplete
        if structuralChange {
            try flushKey(key)
        } else {
            try scheduleThrottledFlush(for: key)
        }
    }

    func updateConnection(_ sessionID: String, mode: RecognitionMode, connection: CaptionConnection, segments: [LiveCaptionSegment], observations: [CaptionRecognitionObservation] = [], translationInputs: [LiveCaptionSegment] = [], options: SubtitleOptions? = nil, runID: String = "") throws -> LiveCaptionArchive {
        let key = try normalizedID(sessionID)
        let (entry, isNew) = try loadOrCreateEntry(sessionID)
        if let sealed = entry.archive.connections.first(where: { $0.id == connection.id }),
           ["completed", "cancelled", "failed"].contains(sealed.state),
           !["completed", "cancelled", "failed"].contains(connection.state) {
            return entry.archive
        }
        if entry.archive.translationSealedRuns.contains(runID) { return entry.archive }

        // Incremental O(incoming) validation of incoming segments and observations.
        var incomingIDs: Set<String> = []
        incomingIDs.reserveCapacity(segments.count)
        for segment in segments {
            guard incomingIDs.insert(segment.id).inserted,
                  Self.isValidSegment(segment) else {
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

        // Preserve existing translation text and detect newly finalized/changed final segments.
        var hasNewFinalSegment = false
        var mergedIncoming: [LiveCaptionSegment] = []
        mergedIncoming.reserveCapacity(segments.count)
        for raw in segments {
            var segment = raw
            if let old = entry.segmentByID[segment.id] {
                if old.translation?.targetLanguage == segment.translation?.targetLanguage {
                    segment.translation?.text = old.translation?.text
                }
                if segment.final && (!old.final || old.revision != segment.revision || old.text != segment.text) {
                    hasNewFinalSegment = true
                }
            } else if segment.final {
                hasNewFinalSegment = true
            }
            mergedIncoming.append(segment)
        }

        // Keep segments from other connections and verify cross-connection ID uniqueness.
        var otherCount = 0
        for existing in entry.archive.segments where existing.connectionID != connection.id {
            if incomingIDs.contains(existing.id) {
                throw TranscriptionFailure("实时字幕文件与录音不匹配或时间无效。")
            }
            otherCount += 1
        }
        guard otherCount + mergedIncoming.count <= 20_000 else {
            throw TranscriptionFailure("实时字幕已达到单次文本上限，已有归档已保留。")
        }

        // Validate glossary/translation inputs before mutating state.
        let glossary: [String: String]
        if let options, options.translation, !translationInputs.isEmpty {
            for input in translationInputs {
                guard input.text.utf8.count <= 65536 else {
                    throw TranscriptionFailure("实时字幕文件与录音不匹配或时间无效。")
                }
            }
            glossary = try ConfirmedTermStore().effective(recordingID: sessionID).glossary(target: options.targetLanguage)
        } else {
            glossary = [:]
        }

        // Append new observations to append-only JSONL sidecar first (O(1) append).
        if !newObservations.isEmpty {
            let sidecarRecords = newObservations.map { ObservationSidecarEntry(kind: .observation, observation: $0) }
            try appendSidecarEntries(sidecarRecords, sessionID: sessionID, entry: entry)
        }

        let previousConnection = entry.archive.connections.first(where: { $0.id == connection.id })
        let previousComplete = entry.archive.complete
        let previousPartial = entry.archive.partial
        let previousMessage = entry.archive.message

        entry.archive.schemaVersion = max(3, entry.archive.schemaVersion)
        entry.archive.recognitionMode = mode

        if otherCount == 0 {
            entry.archive.segments = mergedIncoming
        } else {
            entry.archive.segments.removeAll { $0.connectionID == connection.id }
            entry.archive.segments.append(contentsOf: mergedIncoming)
        }
        if !Self.areSegmentsSorted(entry.archive.segments) {
            entry.archive.segments.sort { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
        }
        if let index = entry.archive.connections.firstIndex(where: { $0.id == connection.id }) {
            entry.archive.connections[index] = connection
        } else {
            entry.archive.connections.append(connection)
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

        if let options, options.translation {
            entry.archive.schemaVersion = 3
            entry.archive.enqueueTranslations(translationInputs, options: options, runID: runID, glossary: glossary)
            guard entry.archive.translationJobs.count <= 60_000 else {
                throw TranscriptionFailure("实时字幕已达到单次文本上限，已有归档已保留。")
            }
        }
        if !entry.archive.translationJobs.isEmpty {
            entry.archive.projectTranslations()
        }
        entry.archive.refreshCompletion()
        entry.archive.updateRevision += 1

        // Keep segmentByID synchronized with current segments.
        entry.segmentByID.removeAll(keepingCapacity: true)
        for segment in entry.archive.segments { entry.segmentByID[segment.id] = segment }

        entry.dirty = true
        commitEntry(entry, for: key)

        let connectionChanged = previousConnection == nil
            || previousConnection?.state != connection.state
            || previousConnection?.complete != connection.complete
            || ["completed", "cancelled", "failed"].contains(connection.state)
        let completionStateChanged = entry.archive.complete != previousComplete
            || entry.archive.partial != previousPartial
            || entry.archive.message != previousMessage
        let shouldFlushImmediately = isNew || !entry.persistedOnDisk || hasNewFinalSegment || connectionChanged || completionStateChanged

        if shouldFlushImmediately {
            try flushKey(key)
        } else {
            try scheduleThrottledFlush(for: key)
        }
        return entry.archive
    }

    func flushEntryImmediately(_ sessionID: String) throws {
        let key = try normalizedID(sessionID)
        try flushKey(key)
    }

    func markDirtyAndScheduleFlush(_ sessionID: String) throws {
        let key = try normalizedID(sessionID)
        cache[key]?.dirty = true
        try scheduleThrottledFlush(for: key)
    }

    func appendSidecarEntries(_ entries: [ObservationSidecarEntry], sessionID: String, entry: CachedSession) throws {
        guard !entries.isEmpty else { return }
        try ensureDirectory()
        let encoder = JSONEncoder()
        var payload = Data()
        payload.reserveCapacity(entries.count * 256)
        if !entry.sidecarEndsWithNewline && entry.sidecarTruncateOffset == nil {
            payload.append(0x0A)
        }
        for item in entries {
            payload.append(try encoder.encode(item))
            payload.append(0x0A)
        }
        let path = try sidecarFile(sessionID)
        let fd = open(path.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw TranscriptionFailure("无法写入实时字幕观测文件（\(String(cString: strerror(errno)))）。")
        }
        defer { close(fd) }
        _ = fchmod(fd, 0o600)
        if let truncateOffset = entry.sidecarTruncateOffset {
            guard ftruncate(fd, off_t(truncateOffset)) == 0 else {
                throw TranscriptionFailure("无法修复实时字幕观测文件尾行。")
            }
        }
        guard lseek(fd, 0, SEEK_END) >= 0 else {
            throw TranscriptionFailure("无法定位实时字幕观测文件末尾。")
        }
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
        entry.sidecarTruncateOffset = nil
        entry.sidecarEndsWithNewline = true
        persistedBytesWritten += Int64(payload.count)
        sidecarAppendCount += 1
    }

    private func flushKey(_ key: String) throws {
        guard let entry = cache[key], entry.dirty else { return }
        entry.flushTask?.cancel()
        entry.flushTask = nil

        // Migrate any unsynced legacy inline observations to sidecar before stripping them from main JSON.
        if entry.hasUnsyncedLegacyInlineObservations {
            let unsynced = entry.archive.recognitionObservations.filter { !entry.syncedObservationIDs.contains($0.id) }
            if !unsynced.isEmpty {
                let records = unsynced.map { ObservationSidecarEntry(kind: .observation, observation: $0) }
                try appendSidecarEntries(records, sessionID: entry.archive.sessionID, entry: entry)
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

        entry.dirty = false
        entry.persistedOnDisk = true
        entry.lastFlushedAt = .now
        persistedBytesWritten += Int64(data.count)
        mainJSONWriteCount += 1
    }

    private func scheduleThrottledFlush(for key: String) throws {
        guard let entry = cache[key], entry.dirty else { return }
        let now = ContinuousClock.now
        if let last = entry.lastFlushedAt {
            let elapsed = last.duration(to: now)
            if elapsed >= flushInterval {
                try flushKey(key)
                return
            }
            if entry.flushTask == nil {
                let remaining = flushInterval - elapsed
                entry.flushTask = Task { [weak self] in
                    try? await Task.sleep(for: remaining)
                    guard !Task.isCancelled else { return }
                    await self?.performScheduledFlush(key)
                }
            }
        } else {
            try flushKey(key)
        }
    }

    private func performScheduledFlush(_ key: String) {
        guard let entry = cache[key] else { return }
        entry.flushTask = nil
        guard entry.dirty else { return }
        try? flushKey(key)
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func encodeMainArchive(_ value: LiveCaptionArchive) throws -> Data {
        var stripped = value
        stripped.recognitionObservations = []
        let data = try JSONEncoder().encode(stripped)
        guard data.count <= 16 * 1_048_576 else { throw TranscriptionFailure("实时字幕已达到单次保存上限。") }
        return data
    }

    private static func areSegmentsSorted(_ segments: [LiveCaptionSegment]) -> Bool {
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

    private nonisolated func normalizedID(_ sessionID: String) throws -> String {
        guard let id = UUID(uuidString: sessionID) else { throw TranscriptionFailure("实时字幕的录音标识无效。") }
        return id.uuidString.lowercased()
    }

    private nonisolated func file(_ sessionID: String) throws -> URL {
        try directory.appendingPathComponent(normalizedID(sessionID) + ".json")
    }

    nonisolated func sidecarFile(_ sessionID: String) throws -> URL {
        try directory.appendingPathComponent(normalizedID(sessionID) + ".observations.jsonl")
    }
}
