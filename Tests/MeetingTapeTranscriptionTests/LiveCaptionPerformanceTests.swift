import Darwin
import Foundation
import Testing
@testable import MeetingTapeCore
@testable import MeetingTapeTranscription

private func posixPermissions(of url: URL) throws -> Int {
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

@Test func legacyV3InlineArchiveCompatibilityAndMigration() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-v3-compat-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    var legacy = LiveCaptionArchive(sessionID: sessionID)
    legacy.schemaVersion = 3
    legacy.segments = [
        LiveCaptionSegment(id: "seg-1", start: 0, end: 5, text: "旧版内联归档句子", final: true, source: .system, connectionID: "conn-1", revision: 2)
    ]
    legacy.connections = [
        CaptionConnection(id: "conn-1", source: .system, start: 0, end: 5, complete: false, state: "running", provider: .senseVoice)
    ]
    legacy.recognitionObservations = [
        CaptionRecognitionObservation(id: "seg-1:1", producerID: CaptionObservationClock.producerID, connectionID: "conn-1", segmentID: "seg-1", revision: 1, source: .system, provider: .senseVoice, first: true, final: false, start: 0, end: 2, audioReadUptime: 100.0, receivedUptime: 100.8, receivedAt: Date(), displayedUptime: 101.0, displayedAt: Date()),
        CaptionRecognitionObservation(id: "seg-1:2", producerID: CaptionObservationClock.producerID, connectionID: "conn-1", segmentID: "seg-1", revision: 2, source: .system, provider: .senseVoice, first: false, final: true, start: 0, end: 5, audioReadUptime: 104.0, receivedUptime: 105.0, receivedAt: Date()),
        CaptionRecognitionObservation(id: "other-proc:1", producerID: "previous-process", connectionID: "conn-0", segmentID: "seg-0", revision: 1, source: .microphone, provider: .doubao, first: true, final: true, start: 0, end: 1, audioReadUptime: 50.0, receivedUptime: 51.0, receivedAt: Date())
    ]

    // Write raw legacy v3 JSON directly to disk (with inline recognitionObservations and NO .observations.jsonl).
    let mainPath = root.appendingPathComponent(sessionID + ".json")
    let sidecarPath = root.appendingPathComponent(sessionID + ".observations.jsonl")
    try JSONEncoder().encode(legacy).write(to: mainPath, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: mainPath.path)
    #expect(!FileManager.default.fileExists(atPath: sidecarPath.path))

    // 1. Fresh readSnapshot reads all legacy inline observations cleanly.
    let readerStore = LiveCaptionStore(directory: root)
    let loadedLegacy = try #require(try readerStore.readSnapshot(sessionID))
    #expect(loadedLegacy.recognitionObservations.count == 3)

    // 2. acknowledgeDisplay appends only to sidecar without rewriting main JSON.
    let store = LiveCaptionStore(directory: root)
    #expect(try await store.acknowledgeDisplay(sessionID, segmentID: "seg-1", revision: 2, original: true, translation: false, at: Date(), uptime: 105.5))
    #expect(await store.mainJSONWriteCount == 0)
    #expect(FileManager.default.fileExists(atPath: sidecarPath.path))
    #expect(try posixPermissions(of: sidecarPath) == 0o600)

    // Fresh readSnapshot merges inline v3 observations + sidecar display ack.
    let mergedAfterAck = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    let statsAfterAck = CaptionRunStatistics(archive: mergedAfterAck)
    let senseVoice = try #require(statsAfterAck.recognitionGroups.first { $0.provider == .senseVoice })
    #expect(senseVoice.firstDisplaySeconds.n == 1 && abs((senseVoice.firstDisplaySeconds.p50 ?? 0) - 1.0) < 0.001)
    #expect(senseVoice.finalDisplaySeconds.n == 1 && abs((senseVoice.finalDisplaySeconds.p95 ?? 0) - 1.5) < 0.001)

    // 3. Subsequent final updateConnection migrates inline observations to sidecar and strips them from main JSON.
    let nextSegment = LiveCaptionSegment(id: "seg-2", start: 5, end: 9, text: "新版本追加的定稿句子", final: true, source: .system, connectionID: "conn-1", revision: 1)
    let nextObs = CaptionRecognitionObservation(id: "seg-2:1", producerID: CaptionObservationClock.producerID, connectionID: "conn-1", segmentID: "seg-2", revision: 1, source: .system, provider: .senseVoice, first: true, final: true, start: 5, end: 9, audioReadUptime: 109.0, receivedUptime: 109.5, receivedAt: Date())
    var conn = legacy.connections[0]; conn.end = 9
    _ = try await store.updateConnection(sessionID, mode: .merged, connection: conn, segments: legacy.segments + [nextSegment], observations: [nextObs])

    // Main JSON on disk no longer embeds recognitionObservations.
    let rawDiskMain = try JSONDecoder().decode(LiveCaptionArchive.self, from: Data(contentsOf: mainPath))
    #expect(rawDiskMain.recognitionObservations.isEmpty)
    #expect(rawDiskMain.segments.count == 2)

    // Fresh readSnapshot preserves all 4 observations (3 legacy + 1 new) with original display acks and zero duplicates.
    let reloaded = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(reloaded.recognitionObservations.count == 4)
    #expect(Set(reloaded.recognitionObservations.map(\.id)).count == 4)
    #expect(reloaded.recognitionObservations.first { $0.id == "seg-1:2" }?.displayedUptime == 105.5)
    #expect(reloaded.recognitionObservations.first { $0.id == "seg-1:1" }?.displayedUptime == 101.0)
}

@Test func sidecarJSONLTailTruncationToleranceAndRecovery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-jsonl-trunc-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    let store = LiveCaptionStore(directory: root)
    let conn = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 5, complete: false, state: "running", provider: .doubao)
    let seg1 = LiveCaptionSegment(id: "s1", start: 0, end: 3, text: "第一句", final: true, connectionID: "conn-1", revision: 1)
    let obs1 = CaptionRecognitionObservation(id: "s1:1", producerID: CaptionObservationClock.producerID, connectionID: "conn-1", segmentID: "s1", revision: 1, source: .merged, provider: .doubao, first: true, final: true, start: 0, end: 3, audioReadUptime: 10.0, receivedUptime: 10.5, receivedAt: Date())
    _ = try await store.updateConnection(sessionID, mode: .merged, connection: conn, segments: [seg1], observations: [obs1])
    #expect(try await store.acknowledgeDisplay(sessionID, segmentID: "s1", revision: 1, original: true, translation: false, at: Date(), uptime: 10.7))

    // Append a crash-truncated partial JSON tail (no trailing newline).
    let sidecarPath = root.appendingPathComponent(sessionID + ".observations.jsonl")
    var corrupted = try Data(contentsOf: sidecarPath)
    corrupted.append(Data("{\"kind\":\"obs\",\"observation\":{\"id\":\"s2:1\",\"producerID\":\"partial-crash".utf8))
    try corrupted.write(to: sidecarPath, options: .atomic)

    // Fresh store tolerates truncated tail without throwing and keeps prior obs + ack.
    let recovered = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(recovered.recognitionObservations.count == 1)
    #expect(recovered.recognitionObservations[0].displayedUptime == 10.7)

    // A new store instance loading & appending cleanly truncates the corrupt tail and writes valid next records.
    let resumedStore = LiveCaptionStore(directory: root)
    let seg2 = LiveCaptionSegment(id: "s2", start: 3, end: 6, text: "恢复后的第二句", final: true, connectionID: "conn-1", revision: 1)
    let obs2 = CaptionRecognitionObservation(id: "s2:1", producerID: CaptionObservationClock.producerID, connectionID: "conn-1", segmentID: "s2", revision: 1, source: .merged, provider: .doubao, first: true, final: true, start: 3, end: 6, audioReadUptime: 13.0, receivedUptime: 13.4, receivedAt: Date())
    _ = try await resumedStore.updateConnection(sessionID, mode: .merged, connection: conn, segments: [seg1, seg2], observations: [obs2])

    let afterAppend = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(afterAppend.recognitionObservations.map(\.id) == ["s1:1", "s2:1"])
    #expect(afterAppend.recognitionObservations[0].displayedUptime == 10.7)

    // Also tolerate truncated tail that ends with a newline.
    var corruptedWithNewline = try Data(contentsOf: sidecarPath)
    corruptedWithNewline.append(Data("{\"kind\":\"ack\",\"segmentID\":\"s2\"\n".utf8))
    try corruptedWithNewline.write(to: sidecarPath, options: .atomic)
    let afterNewlineTrunc = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(afterNewlineTrunc.recognitionObservations.count == 2)
}

@Test func dirtyBufferThrottlingExplicitFlushAndPermissions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-dirty-flush-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    let store = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    var options = SubtitleOptions()
    options.transcription = true
    options.translation = false

    // Initial recordControls persists immediately.
    try await store.recordControls(sessionID, at: 0, mode: .merged, options: options)
    #expect(await store.mainJSONWriteCount == 1)
    #expect(try posixPermissions(of: root) == 0o700)
    #expect(try posixPermissions(of: root.appendingPathComponent(sessionID + ".json")) == 0o600)

    // Pure time-advance recordControls is coalesced (zero immediate main JSON writes).
    for second in 1...10 {
        try await store.recordControls(sessionID, at: Double(second), mode: .merged, options: options)
    }
    #expect(await store.mainJSONWriteCount == 1)

    // Initial connection flushes once; subsequent draft revisions do not flush immediately.
    let conn = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 10, complete: false, state: "running", provider: .doubao)
    for rev in 1...15 {
        let draft = LiveCaptionSegment(id: "draft-1", start: 0, end: Double(rev), text: "草稿修订 \(rev)", final: false, connectionID: "conn-1", revision: rev)
        let obs = CaptionRecognitionObservation(id: "draft-1:\(rev)", producerID: CaptionObservationClock.producerID, connectionID: "conn-1", segmentID: "draft-1", revision: rev, source: .merged, provider: .doubao, first: rev == 1, final: false, start: 0, end: Double(rev), audioReadUptime: Double(rev), receivedUptime: Double(rev) + 0.2, receivedAt: Date())
        _ = try await store.updateConnection(sessionID, mode: .merged, connection: conn, segments: [draft], observations: [obs])
    }
    // 1 initial recordControls + 1 initial connection = 2 writes (14 draft updates coalesced).
    #expect(await store.mainJSONWriteCount == 2)
    #expect(try posixPermissions(of: root.appendingPathComponent(sessionID + ".observations.jsonl")) == 0o600)

    // Disk snapshot does not yet contain draft rev 15, while in-memory load does.
    let onDiskBeforeFlush = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(onDiskBeforeFlush.segments.first?.revision == 1)
    #expect(try await store.load(sessionID)?.segments.first?.revision == 15)

    // Explicit flush persists dirty buffer atomically.
    try await store.flush(sessionID)
    #expect(await store.mainJSONWriteCount == 3)
    let onDiskAfterFlush = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(onDiskAfterFlush.segments.first?.revision == 15)
    #expect(onDiskAfterFlush.coverage.first?.end == 10)
    #expect(onDiskAfterFlush.recognitionObservations.count == 15)

    // Finalizing a segment flushes immediately.
    let finalized = LiveCaptionSegment(id: "draft-1", start: 0, end: 16, text: "已定稿句子", final: true, connectionID: "conn-1", revision: 16)
    _ = try await store.updateConnection(sessionID, mode: .merged, connection: conn, segments: [finalized])
    #expect(await store.mainJSONWriteCount == 4)
    #expect(try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID)).segments.first?.final == true)

    // Toggling user option in recordControls flushes immediately.
    options.translation = true
    try await store.recordControls(sessionID, at: 17, mode: .merged, options: options)
    #expect(await store.mainJSONWriteCount == 5)
}

@Test func liveAudioReaderSkipsUnchangedManifestAndValidatesSpansIncrementally() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-reader-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    var snapshot = SessionSnapshot(recoveryPath: root.path)
    snapshot.state = .recording
    let writer = try RecoveryStore(directory: root, keepRaw: false, snapshot: snapshot)

    // Write 5 separate spans with silence gaps between them.
    for span in 0..<5 {
        let startFrame = Int64(span * 1000)
        try writer.append(stereo: Array(repeating: Float(0.1 * Double(span + 1)), count: 400), rawMicrophone: nil, at: startFrame)
    }
    snapshot.elapsedSeconds = 5000.0 / 48000.0
    snapshot.committedSeconds = snapshot.elapsedSeconds
    try writer.checkpoint(snapshot)

    let reader = LiveAudioReader(snapshot: snapshot, startFrame: 0)
    let chunk1 = try #require(try reader.readCommitted())
    #expect(chunk1.count == 5000)
    #expect(reader.manifestDecodeCount == 1)
    #expect(reader.validatedSpanChecks == 5)

    // Calling readCommitted() repeatedly while manifest.json is unchanged performs 0 extra decodes.
    for _ in 0..<10 {
        #expect(try reader.readCommitted() == nil)
    }
    #expect(reader.manifestDecodeCount == 1)
    #expect(reader.validatedSpanChecks == 5)

    // Appending a 6th span only validates the previous last span + the new span (2 checks instead of 6).
    try writer.append(stereo: Array(repeating: Float(0.7), count: 400), rawMicrophone: nil, at: 6000)
    snapshot.elapsedSeconds = 6200.0 / 48000.0
    snapshot.committedSeconds = snapshot.elapsedSeconds
    try writer.checkpoint(snapshot)

    let chunk2 = try #require(try reader.readCommitted())
    #expect(chunk2.count == 1200)
    #expect(reader.manifestDecodeCount == 2)
    #expect(reader.validatedSpanChecks == 7) // 5 initial + 2 incremental (span index 4 and 5)
}

@Test func twoHourEquivalentLiveCaptionBenchmark() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-2h-benchmark-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    let store = LiveCaptionStore(directory: root, flushInterval: .seconds(3))
    var options = SubtitleOptions()
    options.transcription = true
    options.translation = false

    let totalSegments = 375
    let totalRevisions = 25_000
    let totalObservations = 9_000
    let totalControlTicks = 7_200

    let connectionID = UUID().uuidString.lowercased()
    var connection = CaptionConnection(id: connectionID, source: .system, start: 0, end: 0, complete: false, state: "running", provider: .doubao)
    var segments: [LiveCaptionSegment] = []
    segments.reserveCapacity(totalSegments)

    try await store.recordControls(sessionID, at: 0, mode: .separate, options: options)

    // Distribute 25,000 revisions across 375 segments (~66-67 revisions each) and 9,000 observations (~24 each).
    let baseRevsPerSegment = totalRevisions / totalSegments
    let extraRevSegments = totalRevisions % totalSegments
    let baseObsPerSegment = totalObservations / totalSegments
    let extraObsSegments = totalObservations % totalSegments

    var latenciesNs: [UInt64] = []
    latenciesNs.reserveCapacity(totalRevisions)
    var controlTick = 0
    var revisionsDone = 0
    var observationsDone = 0
    var acknowledgementsDone = 0
    let clock = ContinuousClock()
    let baseDate = Date()

    for segIndex in 0..<totalSegments {
        let revCount = baseRevsPerSegment + (segIndex < extraRevSegments ? 1 : 0)
        let obsTarget = baseObsPerSegment + (segIndex < extraObsSegments ? 1 : 0)
        let segID = String(format: "seg-%04d", segIndex)
        let segStart = Double(segIndex) * 19.2
        let segmentSentence = "这是两小时会议实时字幕基准测试第\(segIndex + 1)句正文内容，用于验证主归档体积、累计写盘字节与延迟表现。"

        segments.append(LiveCaptionSegment(id: segID, start: segStart, end: segStart + 0.5, text: "", final: false, source: .system, connectionID: connectionID, revision: 0))

        // Select obsTarget distinct revision indices (always including first = 1 and final = revCount).
        var obsRevisions: Set<Int> = [1, revCount]
        if obsTarget > 2 {
            let step = Double(revCount - 2) / Double(obsTarget - 2)
            for k in 0..<(obsTarget - 2) {
                let candidate = min(revCount - 1, max(2, Int((Double(k) * step).rounded()) + 2))
                obsRevisions.insert(candidate)
            }
            var fill = 2
            while obsRevisions.count < obsTarget && fill < revCount {
                obsRevisions.insert(fill)
                fill += 1
            }
        }

        for rev in 1...revCount {
            revisionsDone += 1
            let progress = Double(rev) / Double(revCount)
            let segEnd = segStart + 19.0 * progress
            let isFinal = (rev == revCount)
            let prefixCount = max(1, Int(Double(segmentSentence.count) * progress))
            let text = isFinal ? segmentSentence : String(segmentSentence.prefix(prefixCount))

            segments[segIndex].end = segEnd
            segments[segIndex].text = text
            segments[segIndex].final = isFinal
            segments[segIndex].revision = rev
            connection.end = segEnd

            var batchObs: [CaptionRecognitionObservation] = []
            if obsRevisions.contains(rev) {
                observationsDone += 1
                let uptime = 1000.0 + segEnd
                batchObs.append(CaptionRecognitionObservation(
                    id: "\(segID):\(rev)",
                    producerID: CaptionObservationClock.producerID,
                    connectionID: connectionID,
                    segmentID: segID,
                    revision: rev,
                    source: .system,
                    provider: .doubao,
                    first: rev == 1,
                    final: isFinal,
                    start: segStart,
                    end: segEnd,
                    audioReadUptime: uptime - 0.35,
                    receivedUptime: uptime,
                    receivedAt: baseDate.addingTimeInterval(segEnd)
                ))
            }

            let t0 = clock.now
            _ = try await store.updateConnection(sessionID, mode: .separate, connection: connection, segments: segments, observations: batchObs)
            let dt = t0.duration(to: clock.now)
            let ns = UInt64(dt.components.seconds) * 1_000_000_000 + UInt64(dt.components.attoseconds / 1_000_000_000)
            latenciesNs.append(ns)

            if !batchObs.isEmpty {
                let ackUptime = batchObs[0].receivedUptime + 0.04
                let acked = try await store.acknowledgeDisplay(sessionID, segmentID: segID, revision: rev, original: true, translation: false, at: baseDate.addingTimeInterval(segEnd + 0.04), uptime: ackUptime)
                if acked { acknowledgementsDone += 1 }
            }

            // Interleave 1 Hz recordControls ticks up to 7,200.
            let targetTick = min(totalControlTicks, Int((Double(revisionsDone) / Double(totalRevisions)) * Double(totalControlTicks)))
            while controlTick < targetTick {
                controlTick += 1
                try await store.recordControls(sessionID, at: Double(controlTick), mode: .separate, options: options)
            }
        }
    }

    connection.state = "completed"
    connection.complete = true
    _ = try await store.updateConnection(sessionID, mode: .separate, connection: connection, segments: segments)
    try await store.flush(sessionID)

    latenciesNs.sort()
    let p50Ms = Double(latenciesNs[Int(ceil(Double(latenciesNs.count) * 0.50)) - 1]) / 1_000_000.0
    let p95Ms = Double(latenciesNs[Int(ceil(Double(latenciesNs.count) * 0.95)) - 1]) / 1_000_000.0
    let p99Ms = Double(latenciesNs[Int(ceil(Double(latenciesNs.count) * 0.99)) - 1]) / 1_000_000.0

    let bytesWritten = await store.persistedBytesWritten
    let mainWrites = await store.mainJSONWriteCount
    let sidecarAppends = await store.sidecarAppendCount

    let mainURL = root.appendingPathComponent(sessionID + ".json")
    let sidecarURL = root.appendingPathComponent(sessionID + ".observations.jsonl")
    let mainSize = (try FileManager.default.attributesOfItem(atPath: mainURL.path)[.size] as? NSNumber)?.int64Value ?? -1
    let sidecarSize = (try FileManager.default.attributesOfItem(atPath: sidecarURL.path)[.size] as? NSNumber)?.int64Value ?? -1

    print(String(format: "[BENCHMARK_2H] segments=%d revisions=%d observations=%d controls=%d acks=%d bytesWritten=%lld (%.2f MB) mainJSON=%lld bytes (%.1f KB) sidecar=%lld bytes (%.2f MB) mainWrites=%d sidecarAppends=%d updateConnection_p50=%.4fms p95=%.4fms p99=%.4fms",
                 totalSegments, revisionsDone, observationsDone, controlTick, acknowledgementsDone,
                 bytesWritten, Double(bytesWritten) / 1_048_576.0,
                 mainSize, Double(mainSize) / 1024.0,
                 sidecarSize, Double(sidecarSize) / 1_048_576.0,
                 mainWrites, sidecarAppends, p50Ms, p95Ms, p99Ms))

    #expect(revisionsDone == totalRevisions)
    #expect(observationsDone == totalObservations)
    #expect(acknowledgementsDone == totalObservations)
    #expect(controlTick == totalControlTicks)
    #expect(bytesWritten <= 100 * 1_048_576)
    #expect(mainSize > 0 && mainSize <= 250 * 1024)
    #expect(p95Ms < 1.0)

    // Verify full reload and statistics integrity from disk.
    let reloaded = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(reloaded.segments.count == totalSegments)
    #expect(reloaded.recognitionObservations.count == totalObservations)
    let stats = CaptionRunStatistics(archive: reloaded)
    let group = try #require(stats.recognitionGroups.first { $0.provider == .doubao && $0.source == .system })
    #expect(group.firstDisplaySeconds.n == totalSegments)
    #expect(group.finalDisplaySeconds.n == totalSegments)
    #expect(group.presentationSeconds.n == totalObservations)
}


@Test func multiInstanceLiveCaptionStoreMergesInsteadOfOverwritingCommittedFinals() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-multi-store-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    let storeA = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeB = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    var options = SubtitleOptions()
    options.transcription = true
    options.translation = false

    // Scenario 1: B caches initial archive, A commits a final segment, B updates coverage and flushes.
    try await storeB.recordControls(sessionID, at: 0, mode: .merged, options: options)
    _ = try await storeB.load(sessionID)

    let conn = CaptionConnection(id: "conn-a", source: .merged, start: 0, end: 5, complete: false, state: "running", provider: .doubao)
    let seg1 = LiveCaptionSegment(id: "seg-final-1", start: 0, end: 5, text: "实例 A 已提交定稿一", final: true, source: .merged, connectionID: "conn-a", revision: 1)
    let afterA1 = try await storeA.updateConnection(sessionID, mode: .merged, connection: conn, segments: [seg1])
    #expect(afterA1.segments.count == 1)

    try await storeB.recordControls(sessionID, at: 10, mode: .merged, options: options, newObserver: false, flushImmediately: true)
    let onDisk1 = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(onDisk1.segments.count == 1)
    #expect(onDisk1.segments.first?.id == "seg-final-1")
    #expect(onDisk1.segments.first?.final == true)
    #expect(onDisk1.coverage.first?.end == 10)
    #expect(onDisk1.updateRevision > afterA1.updateRevision)

    // Scenario 2: B has a dirty throttled coverage update while A commits a second final segment, then B flushes.
    try await storeB.recordControls(sessionID, at: 15, mode: .merged, options: options, newObserver: false, flushImmediately: false)
    let seg2 = LiveCaptionSegment(id: "seg-final-2", start: 5, end: 12, text: "实例 A 已提交定稿二", final: true, source: .merged, connectionID: "conn-a", revision: 1)
    let afterA2 = try await storeA.updateConnection(sessionID, mode: .merged, connection: conn, segments: [seg1, seg2])
    #expect(afterA2.segments.count == 2)

    try await storeB.flush(sessionID)
    let onDisk2 = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(onDisk2.segments.map(\.id) == ["seg-final-1", "seg-final-2"])
    #expect(onDisk2.coverage.first?.end == 15)
    #expect(onDisk2.updateRevision > afterA2.updateRevision)
}

@Test func concurrentSidecarTruncationRepairPreservesAllAppendedObservations() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-sidecar-race-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    let seedStore = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let connA = CaptionConnection(id: "conn-a", source: .merged, start: 0, end: 3, complete: false, state: "running", provider: .doubao)
    let segA = LiveCaptionSegment(id: "seg-a", start: 0, end: 3, text: "原始观测 A", final: true, connectionID: "conn-a", revision: 1)
    let obsA = CaptionRecognitionObservation(id: "obs-a", producerID: CaptionObservationClock.producerID, connectionID: "conn-a", segmentID: "seg-a", revision: 1, source: .merged, provider: .doubao, first: true, final: true, start: 0, end: 3, audioReadUptime: 10, receivedUptime: 10.5, receivedAt: Date())
    _ = try await seedStore.updateConnection(sessionID, mode: .merged, connection: connA, segments: [segA], observations: [obsA])

    // Append a truncated tail line simulating mid-write crash.
    let sidecarPath = root.appendingPathComponent(sessionID + ".observations.jsonl")
    let handle = try FileHandle(forWritingTo: sidecarPath)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("{\"kind\":\"obs\",\"observation\":{\"id\":\"corrupt".utf8))
    try handle.close()

    // Both B and C read the same truncated tail before either repairs it.
    let storeB = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeC = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    #expect(try await storeB.load(sessionID)?.recognitionObservations.map(\.id) == ["obs-a"])
    #expect(try await storeC.load(sessionID)?.recognitionObservations.map(\.id) == ["obs-a"])

    // B repairs tail, appends obs-b + ack.
    let connB = CaptionConnection(id: "conn-b", source: .merged, start: 3, end: 6, complete: false, state: "running", provider: .doubao)
    let segB = LiveCaptionSegment(id: "seg-b", start: 3, end: 6, text: "实例 B 观测", final: true, connectionID: "conn-b", revision: 1)
    let obsB = CaptionRecognitionObservation(id: "obs-b", producerID: CaptionObservationClock.producerID, connectionID: "conn-b", segmentID: "seg-b", revision: 1, source: .merged, provider: .doubao, first: true, final: true, start: 3, end: 6, audioReadUptime: 20, receivedUptime: 20.4, receivedAt: Date())
    _ = try await storeB.updateConnection(sessionID, mode: .merged, connection: connB, segments: [segB], observations: [obsB])
    #expect(try await storeB.acknowledgeDisplay(sessionID, segmentID: "seg-b", revision: 1, original: true, translation: false, at: Date(), uptime: 20.6))

    // C subsequently appends obs-c + ack; must NOT truncate away B's valid entries.
    let connC = CaptionConnection(id: "conn-c", source: .merged, start: 6, end: 9, complete: false, state: "running", provider: .doubao)
    let segC = LiveCaptionSegment(id: "seg-c", start: 6, end: 9, text: "实例 C 观测", final: true, connectionID: "conn-c", revision: 1)
    let obsC = CaptionRecognitionObservation(id: "obs-c", producerID: CaptionObservationClock.producerID, connectionID: "conn-c", segmentID: "seg-c", revision: 1, source: .merged, provider: .doubao, first: true, final: true, start: 6, end: 9, audioReadUptime: 30, receivedUptime: 30.3, receivedAt: Date())
    _ = try await storeC.updateConnection(sessionID, mode: .merged, connection: connC, segments: [segC], observations: [obsC])
    #expect(try await storeC.acknowledgeDisplay(sessionID, segmentID: "seg-c", revision: 1, original: true, translation: false, at: Date(), uptime: 30.5))

    let reloaded = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(Set(reloaded.recognitionObservations.map(\.id)) == Set(["obs-a", "obs-b", "obs-c"]))
    let loadedB = try #require(reloaded.recognitionObservations.first { $0.id == "obs-b" })
    let loadedC = try #require(reloaded.recognitionObservations.first { $0.id == "obs-c" })
    #expect(loadedB.displayedUptime == 20.6)
    #expect(loadedC.displayedUptime == 30.5)
    let stats = CaptionRunStatistics(archive: reloaded)
    let group = try #require(stats.recognitionGroups.first { $0.provider == .doubao })
    #expect(group.firstDisplaySeconds.n == 2)
    #expect(group.finalDisplaySeconds.n == 2)
}

@Test func translationStartWriteFailurePreservesPriorDirtyStateAndScheduledFlushRetries() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-dirty-rollback-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        _ = chmod(root.path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }

    let sessionID = UUID().uuidString.lowercased()
    let store = LiveCaptionStore(directory: root, flushInterval: .milliseconds(120))
    var options = SubtitleOptions()
    options.transcription = true
    options.translation = true
    options.targetLanguage = "en"

    try await store.recordControls(sessionID, at: 0, mode: .merged, options: options)
    let conn = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 5, complete: false, state: "running", provider: .doubao)
    let seg = LiveCaptionSegment(id: "seg-1", start: 0, end: 5, text: "需要翻译的定稿", final: true, connectionID: "conn-1", revision: 1)
    let runID = UUID().uuidString.lowercased()
    let afterEnqueue = try await store.updateConnection(sessionID, mode: .merged, connection: conn, segments: [seg], translationInputs: [seg], options: options, runID: runID)
    let jobID = try #require(afterEnqueue.translationJobs.first?.id)

    // Make a throttled dirty change (coverage end = 12) that has not flushed yet.
    try await store.recordControls(sessionID, at: 12, mode: .merged, options: options, newObserver: false, flushImmediately: false)
    #expect(try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID)).coverage.first?.end == 0)

    // Make directory read-only so atomic JSON replacement fails while existing .lock remains openable.
    #expect(chmod(root.path, 0o500) == 0)

    do {
        _ = try await store.startTranslation(sessionID, id: jobID, runID: runID)
        Issue.record("Expected startTranslation to throw on read-only directory")
    } catch {
        // Expected write failure.
    }

    // Job must be rolled back to .queued while prior dirty coverage (end = 12) stays intact.
    let inMemoryAfterRollback = try #require(try await store.load(sessionID))
    #expect(inMemoryAfterRollback.translationJobs.first?.state == .queued)
    #expect(inMemoryAfterRollback.coverage.first?.end == 12)

    // Scheduled background flush should surface error instead of silently swallowing it.
    let clock = ContinuousClock()
    let errorDeadline = clock.now.advanced(by: .seconds(2))
    while await store.lastScheduledFlushError == nil && clock.now < errorDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(await store.lastScheduledFlushError != nil)

    // Restore write permissions; scheduled retry (and/or flushAll) must persist the preserved dirty coverage!
    #expect(chmod(root.path, 0o700) == 0)
    let retryDeadline = clock.now.advanced(by: .seconds(2))
    while clock.now < retryDeadline {
        let onDisk = try? LiveCaptionStore(directory: root).readSnapshot(sessionID)
        let pendingErr = await store.lastScheduledFlushError
        if onDisk?.coverage.first?.end == 12 && pendingErr == nil {
            break
        }
        try await Task.sleep(for: .milliseconds(25))
    }
    try await store.flushAll()
    let onDiskAfterRecovery = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(onDiskAfterRecovery.coverage.first?.end == 12)
    #expect(await store.lastScheduledFlushError == nil)
}

@Test func liveAudioReaderRejectsCorruptedMiddleSpanWithUnchangedEndpoints() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-reader-midspan-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    var snapshot = SessionSnapshot(recoveryPath: root.path)
    snapshot.state = .recording
    let writer = try RecoveryStore(directory: root, keepRaw: false, snapshot: snapshot)

    for span in 0..<5 {
        let startFrame = Int64(span * 1000)
        try writer.append(stereo: Array(repeating: Float(0.2), count: 400), rawMicrophone: nil, at: startFrame)
    }
    snapshot.elapsedSeconds = 5000.0 / 48000.0
    snapshot.committedSeconds = snapshot.elapsedSeconds
    try writer.checkpoint(snapshot)

    let reader = LiveAudioReader(snapshot: snapshot, startFrame: 0)
    _ = try #require(try reader.readCommitted())

    // Append a 6th valid span first so audio.caf has frames for 6 spans.
    try writer.append(stereo: Array(repeating: Float(0.3), count: 400), rawMicrophone: nil, at: 6000)
    snapshot.elapsedSeconds = 6200.0 / 48000.0
    snapshot.committedSeconds = snapshot.elapsedSeconds
    try writer.checkpoint(snapshot)

    // Tamper with middle span (index 2) to overlap span index 1 while keeping span 0 and span 3 identical.
    let manifestURL = root.appendingPathComponent("manifest.json")
    var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
    var spans = try #require(json["spans"] as? [[String: Any]])
    #expect(spans.count == 6)
    spans[2]["startFrame"] = 1050 // overlaps span[1] which covers 1000..<1200!
    json["spans"] = spans
    let tampered = try JSONSerialization.data(withJSONObject: json)
    try tampered.write(to: manifestURL, options: .atomic)

    #expect(throws: TranscriptionFailure.self) {
        _ = try reader.readCommitted()
    }
}


@Test func directUpdateConnectionNeverRegressesCommittedFinalOrDropsHigherProgressSegments() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-direct-monotonic-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    let storeA = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeB = LiveCaptionStore(directory: root, flushInterval: .seconds(60))

    // Store A commits revision=2 final segment + a second final segment + a higher-progress draft on conn-1.
    let connA = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 15, complete: false, state: "running", provider: .doubao)
    let seg1Final = LiveCaptionSegment(id: "seg-1", start: 0, end: 5, text: "已提交定稿一", final: true, source: .merged, connectionID: "conn-1", revision: 2)
    let seg2Final = LiveCaptionSegment(id: "seg-2", start: 5, end: 10, text: "已提交定稿二", final: true, source: .merged, connectionID: "conn-1", revision: 1)
    let seg3Draft = LiveCaptionSegment(id: "seg-3", start: 10, end: 15, text: "更高进度草稿三", final: false, source: .merged, connectionID: "conn-1", revision: 1)
    let afterA = try await storeA.updateConnection(sessionID, mode: .merged, connection: connA, segments: [seg1Final, seg2Final, seg3Draft])
    #expect(afterA.segments.count == 3)

    // Store B receives a late stale draft (revision=1, final=false) on the SAME connection via the direct updateConnection path,
    // omitting seg-2 and seg-3.
    let connBStale = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 4, complete: false, state: "running", provider: .doubao)
    let seg1StaleDraft = LiveCaptionSegment(id: "seg-1", start: 0, end: 4, text: "迟到草稿一", final: false, source: .merged, connectionID: "conn-1", revision: 1)
    let afterBStale = try await storeB.updateConnection(sessionID, mode: .merged, connection: connBStale, segments: [seg1StaleDraft])
    try await storeB.flush(sessionID)

    let onDisk1 = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(afterBStale.segments.first(where: { $0.id == "seg-1" }) == seg1Final)
    #expect(onDisk1.segments.first(where: { $0.id == "seg-1" }) == seg1Final)
    #expect(onDisk1.segments.first(where: { $0.id == "seg-2" }) == seg2Final)
    #expect(onDisk1.segments.first(where: { $0.id == "seg-3" }) == seg3Draft)
    #expect(onDisk1.connections.first(where: { $0.id == "conn-1" })?.end == 15)
    #expect(onDisk1.updateRevision > afterA.updateRevision)

    // Same-revision non-final draft must also never regress an already-final segment.
    let seg1SameRevDraft = LiveCaptionSegment(id: "seg-1", start: 0, end: 5, text: "同版本非定稿", final: false, source: .merged, connectionID: "conn-1", revision: 2)
    _ = try await storeB.updateConnection(sessionID, mode: .merged, connection: connBStale, segments: [seg1SameRevDraft])
    try await storeB.flush(sessionID)
    let onDisk2 = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(onDisk2.segments.first(where: { $0.id == "seg-1" }) == seg1Final)
    #expect(onDisk2.segments.count == 3)

    // A genuine higher-revision final update still advances cleanly.
    let seg1Rev3 = LiveCaptionSegment(id: "seg-1", start: 0, end: 5, text: "修订三定稿", final: true, source: .merged, connectionID: "conn-1", revision: 3)
    let connA2 = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 16, complete: false, state: "running", provider: .doubao)
    _ = try await storeA.updateConnection(sessionID, mode: .merged, connection: connA2, segments: [seg1Rev3, seg2Final, seg3Draft])
    let onDisk3 = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(onDisk3.segments.first(where: { $0.id == "seg-1" }) == seg1Rev3)
    #expect(onDisk3.updateRevision > onDisk2.updateRevision)
}

@Test func pendingMutationMergePreservesTranslationOptionsAndMonotonicUpdateRevision() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-pending-merge-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    let storeA = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeB = LiveCaptionStore(directory: root, flushInterval: .seconds(60))

    var enOptions = SubtitleOptions()
    enOptions.transcription = true
    enOptions.translation = true
    enOptions.targetLanguage = "en"

    // Seed session and initial persisted connection so subsequent draft updates are throttled in-memory.
    try await storeA.recordControls(sessionID, at: 0, mode: .merged, options: enOptions, newObserver: false, flushImmediately: true)
    let conn = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 5, complete: false, state: "running", provider: .doubao)
    let initial = LiveCaptionSegment(id: "seg-0", start: 0, end: 2, text: "开场定稿", final: true, source: .merged, connectionID: "conn-1", revision: 1)
    let seeded = try await storeA.updateConnection(sessionID, mode: .merged, connection: conn, segments: [initial])
    #expect(seeded.updateRevision == 2)

    // Store A performs a throttled draft update WITH translation options + translationInputs (1 job enqueued),
    // followed by 7 throttled draft updates on the same connection with options = nil.
    let runID = UUID().uuidString.lowercased()
    let draft1 = LiveCaptionSegment(id: "seg-draft", start: 2, end: 4, text: "需要翻译的草稿", final: false, source: .merged, connectionID: "conn-1", revision: 1)
    let afterTranslateEnqueue = try await storeA.updateConnection(
        sessionID,
        mode: .merged,
        connection: conn,
        segments: [initial, draft1],
        translationInputs: [draft1],
        options: enOptions,
        runID: runID
    )
    #expect(afterTranslateEnqueue.translationJobs.count == 1)

    var lastCachedArchive = afterTranslateEnqueue
    for rev in 2...8 {
        let draft = LiveCaptionSegment(id: "seg-draft", start: 2, end: 4 + Double(rev) * 0.1, text: "草稿更新 \(rev)", final: false, source: .merged, connectionID: "conn-1", revision: rev)
        lastCachedArchive = try await storeA.updateConnection(
            sessionID,
            mode: .merged,
            connection: conn,
            segments: [initial, draft],
            translationInputs: [],
            options: nil,
            runID: ""
        )
    }
    let cachedRevisionBeforeReplay = lastCachedArchive.updateRevision
    #expect(cachedRevisionBeforeReplay >= 9)
    #expect(lastCachedArchive.translationJobs.count == 1)

    // Store B writes a coverage update to disk (disk updateRevision advances to 3, translationJobs = 0),
    // forcing Store A to reload and replay its coalesced pendingMutations on flush.
    try await storeB.recordControls(sessionID, at: 20, mode: .merged, options: enOptions, newObserver: false, flushImmediately: true)
    let diskBeforeReplay = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(diskBeforeReplay.updateRevision < cachedRevisionBeforeReplay)
    #expect(diskBeforeReplay.translationJobs.isEmpty)

    try await storeA.flush(sessionID)
    let afterReplay = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(afterReplay.translationJobs.count == 1)
    #expect(afterReplay.translationJobs.first?.segmentID == "seg-draft")
    #expect(afterReplay.translationJobs.first?.revision == 1)
    #expect(afterReplay.translationJobs.first?.targetLanguage == "en")
    #expect(afterReplay.coverage.first?.end == 20)
    #expect(afterReplay.updateRevision == max(diskBeforeReplay.updateRevision, cachedRevisionBeforeReplay) + 1)
    #expect(afterReplay.updateRevision > cachedRevisionBeforeReplay)
}

private func makeDoubaoServerFrame(json: [String: Any], final: Bool) throws -> Data {
    let payload = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    var packet = Data([0x11, final ? 0x92 : 0x90, 0x10, 0x00])
    var size = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &size) { packet.append(contentsOf: $0) }
    packet.append(payload)
    return packet
}

@Test func latePrefixSnapshotPreservesHigherProgressDraftWhileAuthoritativeRetractionWorks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-prefix-stale-draft-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    let storeA = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeB = LiveCaptionStore(directory: root, flushInterval: .seconds(60))

    // Store A persists a finalized segment (0–5s) plus a higher-progress draft (5–11s) at connection.end = 12s.
    let connA = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 12, complete: false, state: "running", provider: .doubao)
    let seg1Final = LiveCaptionSegment(id: "conn-1:0", start: 0, end: 5, text: "已定稿前缀", final: true, source: .merged, connectionID: "conn-1", revision: 2)
    let seg2Draft = LiveCaptionSegment(id: "conn-1:1", start: 5, end: 11, text: "后续草稿内容", final: false, source: .merged, connectionID: "conn-1", revision: 1)
    let afterA = try await storeA.updateConnection(sessionID, mode: .merged, connection: connA, segments: [seg1Final, seg2Draft])
    try await storeA.flush(sessionID)
    #expect(afterA.segments == [seg1Final, seg2Draft])

    // 1. Late stale snapshot from Store B with IDENTICAL prefix segment (same revision=2, final=true)
    //    and earlier connection.end = 5s must NOT delete the 5–11s draft.
    let connBEarlier = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 5, complete: false, state: "running", provider: .doubao)
    let afterBEarlier = try await storeB.updateConnection(sessionID, mode: .merged, connection: connBEarlier, segments: [seg1Final])
    try await storeB.flush(sessionID)
    let onDisk1 = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(afterBEarlier.segments == [seg1Final, seg2Draft])
    #expect(onDisk1.segments == [seg1Final, seg2Draft])
    #expect(onDisk1.connections.first(where: { $0.id == "conn-1" })?.end == 12)

    // 2. Late stale snapshot with IDENTICAL prefix segment and SAME connection.end = 12s
    //    (strict no-progress subset, no revision/text/final/terminal advancement) must ALSO preserve 5–11s draft.
    let connBSameEnd = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 12, complete: false, state: "running", provider: .doubao)
    let afterBSameEnd = try await storeB.updateConnection(sessionID, mode: .merged, connection: connBSameEnd, segments: [seg1Final])
    try await storeB.flush(sessionID)
    let onDisk2 = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(afterBSameEnd.segments == [seg1Final, seg2Draft])
    #expect(onDisk2.segments == [seg1Final, seg2Draft])
    #expect(onDisk2.connections.first(where: { $0.id == "conn-1" })?.end == 12)

    // 2b. Pending replay path: on a fresh session, Store C seeds [seg1Final] at end = 5s and queues a
    //     throttled prefix update at end = 6s (unflushed); Store A then flushes [seg1Final, seg2Draft]
    //     at end = 12s to disk; flushing Store C triggers reload + replayPendingMutationsLocked and must
    //     preserve seg2Draft and connection.end = 12s.
    let replaySessionID = UUID().uuidString.lowercased()
    let storeC = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeD = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let connCSeed = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 5, complete: false, state: "running", provider: .doubao)
    _ = try await storeC.updateConnection(replaySessionID, mode: .merged, connection: connCSeed, segments: [seg1Final])
    let writesBeforePending = await storeC.mainJSONWriteCount
    let connCStalePending = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 6, complete: false, state: "running", provider: .doubao)
    _ = try await storeC.updateConnection(replaySessionID, mode: .merged, connection: connCStalePending, segments: [seg1Final])
    #expect(await storeC.mainJSONWriteCount == writesBeforePending)
    _ = try await storeD.updateConnection(replaySessionID, mode: .merged, connection: connA, segments: [seg1Final, seg2Draft])
    try await storeD.flush(replaySessionID)
    try await storeC.flush(replaySessionID)
    let onDisk2b = try #require(try LiveCaptionStore(directory: root).readSnapshot(replaySessionID))
    #expect(onDisk2b.segments == [seg1Final, seg2Draft])
    #expect(onDisk2b.connections.first(where: { $0.id == "conn-1" })?.end == 12)

    // 3. Normal authoritative draft retraction (progress advances to end = 13s and recognizer drops the draft)
    //    must still work cleanly.
    let connARetract = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 13, complete: false, state: "running", provider: .doubao)
    let afterRetract = try await storeA.updateConnection(sessionID, mode: .merged, connection: connARetract, segments: [seg1Final])
    try await storeA.flush(sessionID)
    let onDisk3 = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(afterRetract.segments == [seg1Final])
    #expect(onDisk3.segments == [seg1Final])
    #expect(onDisk3.connections.first(where: { $0.id == "conn-1" })?.end == 13)
}

@Test func doubaoFinalFullTextFrameReplacesPriorDefiniteUtterancesWithoutDuplication() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-doubao-final-fulltext-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    let connectionID = "conn-doubao-final"
    let store = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    var buffer = CaptionDraftBuffer(connectionID: connectionID, source: .merged, options: SubtitleOptions())

    // Frame 1: two definite utterances decoded through real DoubaoLiveCodec + CaptionDraftBuffer.
    let frame1Data = try makeDoubaoServerFrame(
        json: [
            "result": [
                "utterances": [
                    ["start_time": 0.0, "end_time": 4000.0, "text": "第一句已定稿。", "definite": true],
                    ["start_time": 4000.0, "end_time": 8000.0, "text": "第二句已定稿。", "definite": true]
                ]
            ]
        ],
        final: false
    )
    let decoded1 = try DoubaoLiveCodec.decode(frame1Data, origin: 0)
    #expect(decoded1.hasResult && !decoded1.final)
    #expect(decoded1.segments.count == 2)
    #expect(decoded1.segments.allSatisfy { $0.final })

    _ = buffer.receive(decoded1.segments)
    #expect(buffer.segments.map(\.id) == ["\(connectionID):0", "\(connectionID):1"])
    let runningConn1 = CaptionConnection(id: connectionID, source: .merged, start: 0, end: 8, complete: false, state: "running", provider: .doubao)
    let afterFrame1 = try await store.updateConnection(sessionID, mode: .merged, connection: runningConn1, segments: buffer.segments)
    #expect(afterFrame1.segments.map(\.text) == ["第一句已定稿。", "第二句已定稿。"])

    // Frame 2: final Doubao frame with empty/omitted utterances and merged full text only.
    let frame2Data = try makeDoubaoServerFrame(
        json: [
            "audio_info": ["duration": 8500.0],
            "result": [
                "text": "第一句已定稿。第二句已定稿。"
            ]
        ],
        final: true
    )
    let decoded2 = try DoubaoLiveCodec.decode(frame2Data, origin: 0)
    #expect(decoded2.hasResult && decoded2.final)
    #expect(decoded2.segments.count == 1)
    #expect(decoded2.segments[0].text == "第一句已定稿。第二句已定稿。")
    #expect(decoded2.segments[0].final)

    _ = buffer.receive(decoded2.segments)
    #expect(buffer.segments.count == 1)
    #expect(buffer.segments[0].id == "\(connectionID):0")
    #expect(buffer.segments[0].revision == 2)

    // Persist while connection is still running (as LiveSourceCaptionSession.receive does before completion)
    // and then persist completion.
    let runningConn2 = CaptionConnection(id: connectionID, source: .merged, start: 0, end: 8, complete: false, state: "running", provider: .doubao)
    let afterFrame2Running = try await store.updateConnection(sessionID, mode: .merged, connection: runningConn2, segments: buffer.segments)
    #expect(afterFrame2Running.segments.count == 1)
    #expect(afterFrame2Running.segments.map(\.text) == ["第一句已定稿。第二句已定稿。"])

    let completedConn = CaptionConnection(id: connectionID, source: .merged, start: 0, end: 8.5, complete: true, state: "completed", provider: .doubao)
    let afterComplete = try await store.updateConnection(sessionID, mode: .merged, connection: completedConn, segments: buffer.segments)
    let onDisk = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
    #expect(afterComplete.segments.count == 1)
    #expect(onDisk.segments.count == 1)
    #expect(onDisk.segments[0].text == "第一句已定稿。第二句已定稿。")

    let markdown = try TranscriptExportSnapshot(title: "豆包终帧全文", versions: [TranscriptExportVersion(live: onDisk)]).markdown(primary: "live")
    let occurrences = markdown.components(separatedBy: "第二句已定稿。").count - 1
    #expect(occurrences == 1)
}

@Test func doubaoEmptyFinalFramePreservesFinalizedSegmentsAndTranslations() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-doubao-empty-final-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    var enOptions = SubtitleOptions()
    enOptions.translation = true
    enOptions.targetLanguage = "en"
    let connectionID = "conn-doubao-empty-final"

    let frame1Data = try makeDoubaoServerFrame(
        json: [
            "result": [
                "utterances": [
                    ["start_time": 0.0, "end_time": 4000.0, "text": "第一句已定稿。", "definite": true],
                    ["start_time": 4000.0, "end_time": 8000.0, "text": "第二句已定稿。", "definite": true]
                ]
            ]
        ],
        final: false
    )
    let emptyFinalFrameData = try makeDoubaoServerFrame(
        json: [
            "audio_info": ["duration": 8500.0],
            "result": [
                "text": "",
                "utterances": []
            ]
        ],
        final: true
    )

    func seedFinalizedSessionWithTranslations(store: LiveCaptionStore, sessionID: String) async throws -> CaptionDraftBuffer {
        var buffer = CaptionDraftBuffer(connectionID: connectionID, source: .merged, options: enOptions)
        let decoded1 = try DoubaoLiveCodec.decode(frame1Data, origin: 0)
        #expect(decoded1.hasResult && !decoded1.final)
        #expect(decoded1.segments.count == 2)
        #expect(decoded1.segments.allSatisfy { $0.final })

        let pendingInputs = buffer.receive(decoded1.segments)
        #expect(pendingInputs.count == 2)

        let runID = UUID().uuidString.lowercased()
        let runningConn1 = CaptionConnection(id: connectionID, source: .merged, start: 0, end: 8, complete: false, state: "running", provider: .doubao)
        let seeded = try await store.updateConnection(
            sessionID,
            mode: .merged,
            connection: runningConn1,
            segments: buffer.segments,
            translationInputs: pendingInputs,
            options: enOptions,
            runID: runID
        )
        #expect(seeded.translationJobs.count == 2)

        let translatedTexts = ["First finalized sentence.", "Second finalized sentence."]
        for (index, job) in seeded.translationJobs.enumerated() {
            let started = try #require(await store.startTranslation(sessionID, id: job.id, runID: runID))
            let response = CaptionTranslation(targetLanguage: "en", text: translatedTexts[index], state: .translated, provider: enOptions.provider.rawValue)
            _ = try await store.finishTranslation(sessionID, job: started, response: response, elapsed: 0.1)
            _ = buffer.apply(response, id: job.segmentID, revision: job.revision)
        }

        let verified = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionID))
        #expect(verified.segments.map(\.text) == ["第一句已定稿。", "第二句已定稿。"])
        #expect(verified.segments.map { $0.translation?.text } == translatedTexts)
        #expect(verified.segments.allSatisfy { $0.final && $0.translation?.state == .translated })
        return buffer
    }

    // Path 1: same connection.end transitioning to completed on empty final frame.
    let sessionCompleted = UUID().uuidString.lowercased()
    let storeCompleted = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    var bufferCompleted = try await seedFinalizedSessionWithTranslations(store: storeCompleted, sessionID: sessionCompleted)

    let decodedEmpty1 = try DoubaoLiveCodec.decode(emptyFinalFrameData, origin: 0)
    #expect(decodedEmpty1.hasResult && decodedEmpty1.final && decodedEmpty1.segments.isEmpty)
    _ = bufferCompleted.receive(decodedEmpty1.segments)
    #expect(bufferCompleted.segments.isEmpty)

    let completedSameEnd = CaptionConnection(id: connectionID, source: .merged, start: 0, end: 8, complete: true, state: "completed", provider: .doubao)
    let afterCompleted = try await storeCompleted.updateConnection(sessionCompleted, mode: .merged, connection: completedSameEnd, segments: bufferCompleted.segments)
    try await storeCompleted.flush(sessionCompleted)
    let onDiskCompleted = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionCompleted))
    #expect(afterCompleted.segments.map(\.text) == ["第一句已定稿。", "第二句已定稿。"])
    #expect(afterCompleted.segments.map { $0.translation?.text } == ["First finalized sentence.", "Second finalized sentence."])
    #expect(onDiskCompleted.segments.map(\.text) == ["第一句已定稿。", "第二句已定稿。"])
    #expect(onDiskCompleted.segments.map { $0.translation?.text } == ["First finalized sentence.", "Second finalized sentence."])
    #expect(onDiskCompleted.segments.allSatisfy { $0.final && $0.translation?.state == .translated })
    #expect(onDiskCompleted.connections.first(where: { $0.id == connectionID })?.state == "completed")
    #expect(onDiskCompleted.complete)

    // Path 2: advancing connection.end while still running on empty final frame.
    let sessionRunning = UUID().uuidString.lowercased()
    let storeRunning = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    var bufferRunning = try await seedFinalizedSessionWithTranslations(store: storeRunning, sessionID: sessionRunning)

    let decodedEmpty2 = try DoubaoLiveCodec.decode(emptyFinalFrameData, origin: 0)
    #expect(decodedEmpty2.hasResult && decodedEmpty2.final && decodedEmpty2.segments.isEmpty)
    _ = bufferRunning.receive(decodedEmpty2.segments)
    #expect(bufferRunning.segments.isEmpty)

    let runningAdvancedEnd = CaptionConnection(id: connectionID, source: .merged, start: 0, end: 8.5, complete: false, state: "running", provider: .doubao)
    let afterRunning = try await storeRunning.updateConnection(sessionRunning, mode: .merged, connection: runningAdvancedEnd, segments: bufferRunning.segments)
    try await storeRunning.flush(sessionRunning)
    let onDiskRunning = try #require(try LiveCaptionStore(directory: root).readSnapshot(sessionRunning))
    #expect(afterRunning.segments.map(\.text) == ["第一句已定稿。", "第二句已定稿。"])
    #expect(afterRunning.segments.map { $0.translation?.text } == ["First finalized sentence.", "Second finalized sentence."])
    #expect(onDiskRunning.segments.map(\.text) == ["第一句已定稿。", "第二句已定稿。"])
    #expect(onDiskRunning.segments.map { $0.translation?.text } == ["First finalized sentence.", "Second finalized sentence."])
    #expect(onDiskRunning.segments.allSatisfy { $0.final && $0.translation?.state == .translated })
    #expect(onDiskRunning.connections.first(where: { $0.id == connectionID })?.end == 8.5)
}

@Test func sameProducerDraftRetractionAtSameEndSucceedsWhileCrossInstanceStalePrefixPreservesDraft() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-same-end-retract-vs-cross-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let seg1Final = LiveCaptionSegment(id: "conn-1:0", start: 0, end: 5, text: "第一句已定稿", final: true, source: .merged, connectionID: "conn-1", revision: 2)
    let seg2DraftV1 = LiveCaptionSegment(id: "conn-1:1", start: 5, end: 11, text: "第二句草稿初版", final: false, source: .merged, connectionID: "conn-1", revision: 1)
    let seg2DraftV2 = LiveCaptionSegment(id: "conn-1:1", start: 5, end: 11, text: "第二句草稿修订", final: false, source: .merged, connectionID: "conn-1", revision: 2)
    let conn12 = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 12, complete: false, state: "running", provider: .doubao)

    // 1. Same producer at identical connection.end = 12: revise second draft then retract it cleanly
    //    (both without an intervening flush and after flushing to disk).
    let sameProducerSession = UUID().uuidString.lowercased()
    let singleStore = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    _ = try await singleStore.updateConnection(sameProducerSession, mode: .merged, connection: conn12, segments: [seg1Final, seg2DraftV1])
    let afterRevise = try await singleStore.updateConnection(sameProducerSession, mode: .merged, connection: conn12, segments: [seg1Final, seg2DraftV2])
    #expect(afterRevise.segments == [seg1Final, seg2DraftV2])

    let afterSameEndRetract = try await singleStore.updateConnection(sameProducerSession, mode: .merged, connection: conn12, segments: [seg1Final])
    try await singleStore.flush(sameProducerSession)
    let onDiskSameProducer = try #require(try LiveCaptionStore(directory: root).readSnapshot(sameProducerSession))
    #expect(afterSameEndRetract.segments == [seg1Final])
    #expect(onDiskSameProducer.segments == [seg1Final])

    // Re-introduce and flush draft at end = 12, then retract again on the same instance at end = 12.
    let seg2DraftV3 = LiveCaptionSegment(id: "conn-1:1", start: 5, end: 11, text: "第二句再次草稿", final: false, source: .merged, connectionID: "conn-1", revision: 3)
    _ = try await singleStore.updateConnection(sameProducerSession, mode: .merged, connection: conn12, segments: [seg1Final, seg2DraftV3])
    try await singleStore.flush(sameProducerSession)
    let afterFlushedRetract = try await singleStore.updateConnection(sameProducerSession, mode: .merged, connection: conn12, segments: [seg1Final])
    try await singleStore.flush(sameProducerSession)
    let onDiskAfterFlushedRetract = try #require(try LiveCaptionStore(directory: root).readSnapshot(sameProducerSession))
    #expect(afterFlushedRetract.segments == [seg1Final])
    #expect(onDiskAfterFlushedRetract.segments == [seg1Final])

    // 2a. Cross-instance cold load at same connection.end = 12: Store B submits prefix-only [seg1Final]
    //     after Store A persisted [seg1Final, seg2DraftV2]; must preserve Store A's higher-progress draft.
    let crossColdSession = UUID().uuidString.lowercased()
    let storeA = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeB = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    _ = try await storeA.updateConnection(crossColdSession, mode: .merged, connection: conn12, segments: [seg1Final, seg2DraftV2])
    try await storeA.flush(crossColdSession)

    let afterBCold = try await storeB.updateConnection(crossColdSession, mode: .merged, connection: conn12, segments: [seg1Final])
    try await storeB.flush(crossColdSession)
    let onDiskCrossCold = try #require(try LiveCaptionStore(directory: root).readSnapshot(crossColdSession))
    #expect(afterBCold.segments == [seg1Final, seg2DraftV2])
    #expect(onDiskCrossCold.segments == [seg1Final, seg2DraftV2])

    // 2b. Cross-instance warm cache + external disk advance at same connection.end = 12:
    //     Store C seeds [seg1Final] at end = 5; Store D advances disk to [seg1Final, seg2DraftV2] at end = 12;
    //     Store C then submits prefix-only [seg1Final] at end = 12 and must preserve Store D's draft.
    let crossWarmSession = UUID().uuidString.lowercased()
    let storeC = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeD = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let conn5 = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 5, complete: false, state: "running", provider: .doubao)
    _ = try await storeC.updateConnection(crossWarmSession, mode: .merged, connection: conn5, segments: [seg1Final])
    try await storeC.flush(crossWarmSession)

    _ = try await storeD.updateConnection(crossWarmSession, mode: .merged, connection: conn12, segments: [seg1Final, seg2DraftV2])
    try await storeD.flush(crossWarmSession)

    let afterCWarm = try await storeC.updateConnection(crossWarmSession, mode: .merged, connection: conn12, segments: [seg1Final])
    try await storeC.flush(crossWarmSession)
    let onDiskCrossWarm = try #require(try LiveCaptionStore(directory: root).readSnapshot(crossWarmSession))
    #expect(afterCWarm.segments == [seg1Final, seg2DraftV2])
    #expect(onDiskCrossWarm.segments == [seg1Final, seg2DraftV2])
}


@Test func pendingEmptyFinalFrameReplayDoesNotResurrectReplacedUtterances() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-empty-final-replay-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        _ = chmod(root.path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }

    let connectionID = "conn-doubao-empty-replay"
    let frame1Data = try makeDoubaoServerFrame(
        json: [
            "result": [
                "utterances": [
                    ["start_time": 0.0, "end_time": 4000.0, "text": "第一句已定稿。", "definite": true],
                    ["start_time": 4000.0, "end_time": 8000.0, "text": "第二句已定稿。", "definite": true]
                ]
            ]
        ],
        final: false
    )
    let emptyFinalFrameData = try makeDoubaoServerFrame(
        json: [
            "audio_info": ["duration": 8500.0],
            "result": [
                "text": "",
                "utterances": []
            ]
        ],
        final: true
    )
    let fullTextFinalFrameData = try makeDoubaoServerFrame(
        json: [
            "audio_info": ["duration": 8500.0],
            "result": [
                "text": "第一句已定稿。第二句已定稿。"
            ]
        ],
        final: true
    )

    let decoded1 = try DoubaoLiveCodec.decode(frame1Data, origin: 0)
    let decodedEmpty = try DoubaoLiveCodec.decode(emptyFinalFrameData, origin: 0)
    let decodedFullText = try DoubaoLiveCodec.decode(fullTextFinalFrameData, origin: 0)
    #expect(decoded1.segments.count == 2)
    #expect(decodedEmpty.final && decodedEmpty.segments.isEmpty)
    #expect(decodedFullText.final && decodedFullText.segments.count == 1)

    let runningConn1 = CaptionConnection(id: connectionID, source: .merged, start: 0, end: 8, complete: false, state: "running", provider: .doubao)
    let runningConnAdvanced = CaptionConnection(id: connectionID, source: .merged, start: 0, end: 8.5, complete: false, state: "running", provider: .doubao)
    let completedConn = CaptionConnection(id: connectionID, source: .merged, start: 0, end: 8.5, complete: true, state: "completed", provider: .doubao)

    // 1. Store A stages a completed empty final frame (pending replay after transient flush failure);
    //    Store B writes the merged full-text final frame and marks the connection completed;
    //    when Store A flushes and replays, the second sentence must appear only once in archive and Markdown.
    let completedReplaySession = UUID().uuidString.lowercased()
    let storeA = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeB = LiveCaptionStore(directory: root, flushInterval: .seconds(60))

    var bufferA = CaptionDraftBuffer(connectionID: connectionID, source: .merged, options: SubtitleOptions())
    var bufferB = CaptionDraftBuffer(connectionID: connectionID, source: .merged, options: SubtitleOptions())
    _ = bufferA.receive(decoded1.segments)
    _ = bufferB.receive(decoded1.segments)
    _ = try await storeA.updateConnection(completedReplaySession, mode: .merged, connection: runningConn1, segments: bufferA.segments)
    try await storeA.flush(completedReplaySession)

    _ = bufferA.receive(decodedEmpty.segments)
    #expect(bufferA.segments.isEmpty)
    #expect(chmod(root.path, 0o500) == 0)
    var emptyFinalFlushFailed = false
    do {
        _ = try await storeA.updateConnection(completedReplaySession, mode: .merged, connection: completedConn, segments: bufferA.segments)
    } catch {
        emptyFinalFlushFailed = true
    }
    #expect(chmod(root.path, 0o700) == 0)
    #expect(emptyFinalFlushFailed)

    _ = bufferB.receive(decodedFullText.segments)
    #expect(bufferB.segments.count == 1)
    #expect(bufferB.segments[0].text == "第一句已定稿。第二句已定稿。")
    _ = try await storeB.updateConnection(completedReplaySession, mode: .merged, connection: completedConn, segments: bufferB.segments)

    try await storeA.flush(completedReplaySession)
    let onDiskCompleted = try #require(try LiveCaptionStore(directory: root).readSnapshot(completedReplaySession))
    #expect(onDiskCompleted.segments.count == 1)
    #expect(onDiskCompleted.segments[0].text == "第一句已定稿。第二句已定稿。")
    #expect(onDiskCompleted.connections.first(where: { $0.id == connectionID })?.state == "completed")
    #expect(onDiskCompleted.complete)
    let markdownCompleted = try TranscriptExportSnapshot(title: "空终帧重放全文", versions: [TranscriptExportVersion(live: onDiskCompleted)]).markdown(primary: "live")
    #expect(markdownCompleted.components(separatedBy: "第二句已定稿。").count - 1 == 1)

    // 2. Store C naturally throttles a running empty final frame (no I/O failure);
    //    Store D writes the merged full-text final frame while running; Store C flushes and replays,
    //    then Store D completes — the second sentence must still appear only once.
    let throttledReplaySession = UUID().uuidString.lowercased()
    let storeC = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeD = LiveCaptionStore(directory: root, flushInterval: .seconds(60))

    var bufferC = CaptionDraftBuffer(connectionID: connectionID, source: .merged, options: SubtitleOptions())
    var bufferD = CaptionDraftBuffer(connectionID: connectionID, source: .merged, options: SubtitleOptions())
    _ = bufferC.receive(decoded1.segments)
    _ = bufferD.receive(decoded1.segments)
    _ = try await storeC.updateConnection(throttledReplaySession, mode: .merged, connection: runningConn1, segments: bufferC.segments)
    try await storeC.flush(throttledReplaySession)

    let writesBeforeEmpty = await storeC.mainJSONWriteCount
    _ = bufferC.receive(decodedEmpty.segments)
    #expect(bufferC.segments.isEmpty)
    _ = try await storeC.updateConnection(throttledReplaySession, mode: .merged, connection: runningConnAdvanced, segments: bufferC.segments)
    #expect(await storeC.mainJSONWriteCount == writesBeforeEmpty)

    _ = bufferD.receive(decodedFullText.segments)
    _ = try await storeD.updateConnection(throttledReplaySession, mode: .merged, connection: runningConnAdvanced, segments: bufferD.segments)

    try await storeC.flush(throttledReplaySession)
    let afterThrottledReplay = try #require(try LiveCaptionStore(directory: root).readSnapshot(throttledReplaySession))
    #expect(afterThrottledReplay.segments.count == 1)
    #expect(afterThrottledReplay.segments[0].text == "第一句已定稿。第二句已定稿。")

    _ = try await storeD.updateConnection(throttledReplaySession, mode: .merged, connection: completedConn, segments: bufferD.segments)
    let finalThrottled = try #require(try LiveCaptionStore(directory: root).readSnapshot(throttledReplaySession))
    #expect(finalThrottled.segments.count == 1)
    #expect(finalThrottled.segments[0].text == "第一句已定稿。第二句已定稿。")
    #expect(finalThrottled.complete)
    let markdownThrottled = try TranscriptExportSnapshot(title: "空终帧节流重放", versions: [TranscriptExportVersion(live: finalThrottled)]).markdown(primary: "live")
    #expect(markdownThrottled.components(separatedBy: "第二句已定稿。").count - 1 == 1)
}

@Test func sameEndDraftRetractionSurvivesConcurrentRecordControlsFlushReplay() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-retract-controls-replay-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let seg1Final = LiveCaptionSegment(id: "conn-1:0", start: 0, end: 5, text: "第一句已定稿", final: true, source: .merged, connectionID: "conn-1", revision: 2)
    let seg2DraftV1 = LiveCaptionSegment(id: "conn-1:1", start: 5, end: 11, text: "第二句草稿初版", final: false, source: .merged, connectionID: "conn-1", revision: 1)
    let seg2DraftV2 = LiveCaptionSegment(id: "conn-1:1", start: 5, end: 11, text: "第二句草稿外部更新", final: false, source: .merged, connectionID: "conn-1", revision: 2)
    let conn12 = CaptionConnection(id: "conn-1", source: .merged, start: 0, end: 12, complete: false, state: "running", provider: .doubao)

    // 1. Store A retracts its own draft at identical connection.end = 12 (unflushed),
    //    Store B writes only recordControls (mutating coverage/stat while disk segments stay unchanged);
    //    flushing Store A must NOT resurrect the retracted draft while preserving Store B's coverage.
    let controlsSession = UUID().uuidString.lowercased()
    let storeA = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeB = LiveCaptionStore(directory: root, flushInterval: .seconds(60))

    _ = try await storeA.updateConnection(controlsSession, mode: .merged, connection: conn12, segments: [seg1Final, seg2DraftV1])
    try await storeA.flush(controlsSession)

    let writesBeforeRetract = await storeA.mainJSONWriteCount
    let afterLocalRetract = try await storeA.updateConnection(controlsSession, mode: .merged, connection: conn12, segments: [seg1Final])
    #expect(afterLocalRetract.segments == [seg1Final])
    #expect(await storeA.mainJSONWriteCount == writesBeforeRetract)

    try await storeB.recordControls(controlsSession, at: 20, mode: .merged, options: SubtitleOptions(), newObserver: false, flushImmediately: true)
    let diskBeforeFlush = try #require(try LiveCaptionStore(directory: root).readSnapshot(controlsSession))
    #expect(diskBeforeFlush.segments == [seg1Final, seg2DraftV1])
    #expect(diskBeforeFlush.coverage.first?.end == 20)

    try await storeA.flush(controlsSession)
    let onDiskAfterFlush = try #require(try LiveCaptionStore(directory: root).readSnapshot(controlsSession))
    #expect(onDiskAfterFlush.segments == [seg1Final])
    #expect(onDiskAfterFlush.coverage.first?.end == 20)

    // 2. Safeguard: if Store B actually modifies the draft on disk (v1 -> v2) at same connection.end = 12
    //    while Store A has an unflushed retraction, flushing Store A must preserve Store B's externally updated draft.
    let externalEditSession = UUID().uuidString.lowercased()
    let storeC = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let storeD = LiveCaptionStore(directory: root, flushInterval: .seconds(60))

    _ = try await storeC.updateConnection(externalEditSession, mode: .merged, connection: conn12, segments: [seg1Final, seg2DraftV1])
    try await storeC.flush(externalEditSession)

    let writesBeforeRetractC = await storeC.mainJSONWriteCount
    _ = try await storeC.updateConnection(externalEditSession, mode: .merged, connection: conn12, segments: [seg1Final])
    #expect(await storeC.mainJSONWriteCount == writesBeforeRetractC)

    _ = try await storeD.updateConnection(externalEditSession, mode: .merged, connection: conn12, segments: [seg1Final, seg2DraftV2])
    try await storeD.flush(externalEditSession)

    try await storeC.flush(externalEditSession)
    let onDiskExternalEdit = try #require(try LiveCaptionStore(directory: root).readSnapshot(externalEditSession))
    #expect(onDiskExternalEdit.segments == [seg1Final, seg2DraftV2])
}
