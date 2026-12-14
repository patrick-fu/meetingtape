import AVFoundation
import AppKit
import Foundation
import Observation
import os
import SwiftUI
import Testing
@testable import MeetingTapeCore
@testable import MeetingTapeDesktop
@testable import MeetingTapeTranscription

@MainActor
private func makeIsolatedModel(root: URL, suite: String) throws -> AppModel {
    let defaults = try #require(UserDefaults(suiteName: suite))
    return AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        transcription: TranscriptionModel(storeRoot: root.appendingPathComponent("transcription"), checkCredentials: { false })
    )
}

@MainActor
private func makeSyntheticRecords(count: Int) -> [RecordingItem] {
    let base = Date(timeIntervalSince1970: 1_796_000_000)
    let formatter = ISO8601DateFormatter()
    return (0..<count).map { index in
        let startedAt = formatter.string(from: base.addingTimeInterval(Double(-index * 3600)))
        var snapshot = SessionSnapshot(
            sessionID: "session-\(index)",
            processID: 1000,
            startedAt: startedAt,
            recoveryPath: "/tmp/meetingtape-bench-\(index).recovery"
        )
        snapshot.state = .completed
        snapshot.elapsedSeconds = 2400
        snapshot.outputPath = "/tmp/meetingtape-bench-\(index).m4a"
        return RecordingItem(snapshot: snapshot, title: "用户访谈 \(index)", starred: index % 5 == 0)
    }
}

private func makeSyntheticTranscriptPair(primaryCount: Int, otherCount: Int) -> (TranscriptResult, TranscriptResult) {
    let duration = 3600.0
    let primaryStep = duration / Double(primaryCount)
    let primarySegments = (0..<primaryCount).map { index in
        let start = Double(index) * primaryStep
        let source: TranscriptSource = index % 2 == 0 ? .system : .microphone
        return TranscriptSegment(
            id: index,
            start: start,
            end: start + primaryStep * 0.9,
            text: "第 \(index) 段访谈讨论，关于客厅电视尺寸、观影距离与屏幕反光体验的详细反馈。",
            source: source
        )
    }
    let otherStep = duration / Double(otherCount)
    let otherSegments = (0..<otherCount).map { index in
        let start = Double(index) * otherStep
        let source: TranscriptSource = index % 2 == 0 ? .system : .microphone
        return TranscriptSegment(
            id: index,
            start: start,
            end: start + otherStep * 0.9,
            text: "第 \(index) 段访谈摘要，涉及客厅电视尺寸与观影距离对比。",
            source: source
        )
    }
    return (
        TranscriptResult(model: .moss, revision: "bench-moss", segments: primarySegments),
        TranscriptResult(model: .qwen, revision: "bench-qwen", segments: otherSegments)
    )
}

private func writeSilentWave(to url: URL, durationSeconds: Double = 0.2) throws {
    let sampleRate = 48_000.0
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
    let frameCount = AVAudioFrameCount(sampleRate * durationSeconds)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
    buffer.frameLength = frameCount
    if let channels = buffer.floatChannelData {
        memset(channels[0], 0, Int(frameCount) * MemoryLayout<Float>.size)
        memset(channels[1], 0, Int(frameCount) * MemoryLayout<Float>.size)
    }
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
}

private final class InvalidationCounter: @unchecked Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    func increment() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

@Test @MainActor
func defaultStoragePathsNeverTargetUserApplicationSupportUnderTests() async throws {
    let userSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MeetingTape")
        .standardizedFileURL.path
    #expect(AppStoragePaths.isRunningUnderTestRunner())
    let libDir = AppStoragePaths.defaultLibraryDirectory(environment: [:]).standardizedFileURL.path
    let trDir = AppStoragePaths.defaultTranscriptionDirectory(environment: [:]).standardizedFileURL.path
    #expect(!libDir.hasPrefix(userSupport))
    #expect(!trDir.hasPrefix(userSupport))
    let filesDir = await LibraryFiles().directory.standardizedFileURL.path
    #expect(filesDir != userSupport)
}

@Test @MainActor
func largeTranscriptSectionLayoutsLazilyAndReusesComparisonCache() async throws {
    _ = NSApplication.shared

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-perf-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "meetingtape-perf-\(UUID().uuidString)"
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let model = try makeIsolatedModel(root: root, suite: suite)

    model.records = makeSyntheticRecords(count: 55)
    #expect(model.visibleRecords.count == 55)
    #expect(model.visibleRecords.first?.id == "/tmp/meetingtape-bench-0.m4a")
    #expect(model.visibleRecords.last?.id == "/tmp/meetingtape-bench-54.m4a")

    let (moss, qwen) = makeSyntheticTranscriptPair(primaryCount: 2800, otherCount: 250)
    let item = model.records[0]
    var mossRun = TranscriptRun(model: .moss, revision: "bench", sources: [.system, .microphone])
    mossRun.sources[0].state = .succeeded
    mossRun.sources[1].state = .succeeded
    var qwenRun = TranscriptRun(model: .qwen, revision: "bench", sources: [.system, .microphone])
    qwenRun.sources[0].state = .succeeded
    qwenRun.sources[1].state = .succeeded
    let task = TranscriptionTask(
        schemaVersion: 2,
        id: "bench-task-2800",
        inputPath: item.url.path,
        inputSHA256: "bench",
        sessionID: item.snapshot.sessionID,
        duration: 3600,
        createdAt: item.snapshot.startedAt,
        primaryModel: .moss,
        runs: [mossRun, qwenRun],
        recognitionMode: .separate,
        nativeSourceMapping: true
    )
    model.transcription.tasks = [task]
    model.transcription.results = [task.id: [.moss: moss, .qwen: qwen]]
    await model.transcription.prepareComparison(for: task.id, activeModel: .moss)
    #expect(model.transcription.comparisonBuildCount == 1)

    let detail = model.detailState.entry(for: item.reviewID)
    let view = ScrollView {
        LazyVStack(alignment: .leading, spacing: 25) {
            TranscriptSection(
                item: item,
                detail: detail,
                recordingActive: false,
                playbackDisabled: false,
                onPlaySegment: { _ in }
            )
        }.padding(31)
    }
    .frame(width: 720, height: 640)
    .environment(model.transcription)

    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    let hosting = NSHostingView(rootView: view)
    hosting.frame = NSRect(x: 0, y: 0, width: 720, height: 640)
    window.contentView = hosting
    hosting.layoutSubtreeIfNeeded()
    #expect(model.transcription.comparisonBuildCount == 1)

    hosting.needsLayout = true
    hosting.layoutSubtreeIfNeeded()
    #expect(model.transcription.comparisonBuildCount == 1)
}

@Test @MainActor
func recordingItemDateCachesAndUpdatesOnSnapshotChange() throws {
    let original = "2026-12-10T08:30:00Z"
    let updated = "2026-12-11T09:45:00Z"
    var snap = SessionSnapshot(sessionID: "s1", processID: 1, startedAt: original, recoveryPath: "/tmp/r1")
    snap.outputPath = "/tmp/r1.m4a"
    var item = RecordingItem(snapshot: snap, title: "会议 1", starred: true)
    let expectedOriginal = ISO8601DateFormatter().date(from: original)
    let expectedUpdated = ISO8601DateFormatter().date(from: updated)
    #expect(item.date == expectedOriginal)

    let decoded = try JSONDecoder().decode(RecordingItem.self, from: JSONEncoder().encode(item))
    #expect(decoded == item)
    #expect(decoded.date == expectedOriginal)

    item.snapshot.startedAt = updated
    #expect(item.date == expectedUpdated)
}

@Test @MainActor
func visibleRecordsCacheTracksFiltersSearchAndMutationsWithoutTouchingUserLibrary() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-vis-\(UUID().uuidString)")
    let suite = "meetingtape-vis-\(UUID().uuidString)"
    let model = try makeIsolatedModel(root: root, suite: suite)
    defer {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    let calendar = Calendar.current
    let todayNoon = try #require(calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
    let twoDaysAgo = todayNoon.addingTimeInterval(-48 * 3600)
    let formatter = ISO8601DateFormatter()
    var s1 = SessionSnapshot(sessionID: "s1", processID: 1, startedAt: formatter.string(from: twoDaysAgo), recoveryPath: "/tmp/v1")
    s1.outputPath = "/tmp/v1.m4a"
    var s2 = SessionSnapshot(sessionID: "s2", processID: 1, startedAt: formatter.string(from: todayNoon), recoveryPath: "/tmp/v2")
    s2.outputPath = "/tmp/v2.m4a"

    model.records = [
        RecordingItem(snapshot: s1, title: "Alpha 访谈", starred: true),
        RecordingItem(snapshot: s2, title: "Beta 评审", starred: false),
    ]
    #expect(model.visibleRecords.map(\.id) == ["/tmp/v2.m4a", "/tmp/v1.m4a"])

    model.filter = "starred"
    #expect(model.visibleRecords.map(\.id) == ["/tmp/v1.m4a"])

    model.filter = "today"
    #expect(model.visibleRecords.map(\.id) == ["/tmp/v2.m4a"])

    model.filter = "all"
    model.query = "alpha"
    #expect(model.visibleRecords.map(\.id) == ["/tmp/v1.m4a"])

    model.rename("/tmp/v2.m4a", to: "Alpha 复盘")
    #expect(model.visibleRecords.map(\.id) == ["/tmp/v2.m4a", "/tmp/v1.m4a"])

    model.query = ""
    model.toggleStar("/tmp/v2.m4a")
    model.filter = "starred"
    #expect(model.visibleRecords.map(\.id) == ["/tmp/v2.m4a", "/tmp/v1.m4a"])

    await model.flushPersistence()
    let saved = try await LibraryFiles(directory: root.appendingPathComponent("library")).load()
    #expect(saved.count == 2)
}

@Test @MainActor
func playbackUpdatesDoNotInvalidateLibraryAndPauseSyncsProgress() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-play-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let suite = "meetingtape-play-\(UUID().uuidString)"
    let model = try makeIsolatedModel(root: root, suite: suite)
    defer {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    let wavURL = root.appendingPathComponent("sample.wav")
    try writeSilentWave(to: wavURL, durationSeconds: 3.0)
    var snap = SessionSnapshot(sessionID: "p1", processID: 1, startedAt: "2026-12-11T08:00:00Z", recoveryPath: root.path)
    snap.outputPath = wavURL.path
    model.records = [RecordingItem(snapshot: snap, title: "测试音频")]
    model.selectedID = wavURL.path

    let libraryInvalidations = InvalidationCounter()
    let playbackInvalidations = InvalidationCounter()
    withObservationTracking {
        _ = model.library.visibleRecords
        _ = model.library.selectedID
        _ = model.isRecordingActive
    } onChange: {
        libraryInvalidations.increment()
    }
    withObservationTracking {
        _ = model.playback.seconds
        _ = model.playback.waveform
    } onChange: {
        playbackInvalidations.increment()
    }

    model.playbackSeconds = 1.5
    model.waveform = Waveform(system: [0.1, 0.2], microphone: [0.3, 0.4])
    #expect(libraryInvalidations.value == 0)
    #expect(playbackInvalidations.value > 0)

    model.togglePlayback()
    guard model.playing else { return }
    #expect(model.isPlaybackTimerActive == true)
    #expect(libraryInvalidations.value == 0)

    // Seek mid-clip and pause immediately: playbackSeconds must reflect player.currentTime synchronously.
    model.seek(1.5)
    model.togglePlayback()
    #expect(model.playing == false)
    #expect(model.isPlaybackTimerActive == false)
    #expect(model.playbackSeconds >= 1.5)
    #expect(libraryInvalidations.value == 0)

    // Seek near EOF, resume, and let clip finish via AVAudioPlayerDelegate -> stops task automatically.
    model.seek(2.85)
    model.togglePlayback()
    #expect(model.isPlaybackTimerActive == true)
    let deadline = ContinuousClock().now.advanced(by: .seconds(2))
    while model.isPlaybackTimerActive && ContinuousClock().now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(model.playing == false)
    #expect(model.isPlaybackTimerActive == false)
    #expect(libraryInvalidations.value == 0)
}

@Test @MainActor
func transcriptionSlotsIsolateTasksAndNeverServeStaleComparisonAfterFailedOrDroppedRefresh() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-tr-iso-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try TranscriptionStore(root: root)

    func saveTask(id: String, path: String, qwenText: String, mossText: String) throws -> TranscriptionTask {
        var mossRun = TranscriptRun(model: .moss, revision: "rev-1", sources: [.merged])
        mossRun.sources[0].state = .succeeded
        var qwenRun = TranscriptRun(model: .qwen, revision: "rev-1", sources: [.merged])
        qwenRun.sources[0].state = .succeeded
        let task = TranscriptionTask(
            schemaVersion: 2,
            id: id,
            inputPath: path,
            inputSHA256: "abc",
            duration: 30,
            createdAt: "2026-12-11T00:00:00Z",
            primaryModel: .qwen,
            runs: [qwenRun, mossRun],
            recognitionMode: .merged
        )
        try TranscriptionStore.directory(store.taskDirectory(task.id))
        try store.save(task)
        try store.write(
            TranscriptResult(model: .qwen, revision: "rev-1", segments: [TranscriptSegment(id: 0, start: 0, end: 5, text: qwenText)]),
            to: try store.resultPath(task.id, model: .qwen, source: .merged)
        )
        try store.write(
            TranscriptResult(model: .moss, revision: "rev-1", segments: [TranscriptSegment(id: 0, start: 0, end: 5, text: mossText)]),
            to: try store.resultPath(task.id, model: .moss, source: .merged)
        )
        return task
    }

    let taskA = try saveTask(id: UUID().uuidString.lowercased(), path: "/tmp/dedup-a.m4a", qwenText: "你好世界", mossText: "你好地球")
    let taskB = try saveTask(id: UUID().uuidString.lowercased(), path: "/tmp/dedup-b.m4a", qwenText: "任务二原文", mossText: "任务二原文")

    let transcription = TranscriptionModel(storeRoot: root, checkCredentials: { false })
    _ = await transcription.refresh()
    await transcription.prepareComparison(for: taskA.id, activeModel: .qwen)
    await transcription.prepareComparison(for: taskB.id, activeModel: .qwen)
    #expect(transcription.comparison(for: taskA.id, activeModel: .qwen).differingIDs == [0])
    #expect(transcription.comparison(for: taskB.id, activeModel: .qwen).differingIDs.isEmpty)
    #expect(transcription.comparisonBuildCount == 2)

    let slotA = transcription.slot(for: taskA.id)
    let slotB = transcription.slot(for: taskB.id)
    let versionBBefore = slotB.version
    let slotBInvalidations = InvalidationCounter()
    withObservationTracking {
        _ = slotB.results
        _ = slotB.comparison
        _ = slotB.version
    } onChange: {
        slotBInvalidations.increment()
    }

    // Rewrite taskA on disk, then simulate a worker refresh whose main-actor apply was skipped before a later refresh!
    try store.write(
        TranscriptResult(model: .moss, revision: "rev-1", segments: [TranscriptSegment(id: 0, start: 0, end: 5, text: "你好，世界！")]),
        to: try store.resultPath(taskA.id, model: .moss, source: .merged)
    )
    _ = try await transcription.worker.refresh() // advances worker cache without updating main actor
    _ = await transcription.refresh()            // main actor receives new results even though worker's second refresh saw no new disk delta

    // Stale old comparison on taskA MUST NOT be served; after prepareComparison, taskA reflects new text and taskB stayed untouched.
    #expect(slotA.comparison == nil)
    await transcription.prepareComparison(for: taskA.id, activeModel: .qwen)
    #expect(transcription.comparison(for: taskA.id, activeModel: .qwen).differingIDs.isEmpty)
    #expect(transcription.comparison(for: taskB.id, activeModel: .qwen).differingIDs.isEmpty)
    #expect(slotB.version == versionBBefore)
    #expect(slotBInvalidations.value == 0)
    #expect(transcription.comparisonBuildCount == 3)
}

@Test @MainActor
func symlinkRetargetUpdatesTaskLookupEvenWhenTasksAreUnchanged() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-symlink-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let storeDir = root.appendingPathComponent("transcription")
    let store = try TranscriptionStore(root: storeDir)

    let realA = root.appendingPathComponent("real-a.m4a")
    let realB = root.appendingPathComponent("real-b.m4a")
    FileManager.default.createFile(atPath: realA.path, contents: Data())
    FileManager.default.createFile(atPath: realB.path, contents: Data())
    let link = root.appendingPathComponent("alias.m4a")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realA)

    var run = TranscriptRun(model: .qwen, revision: "r1", sources: [.merged])
    run.sources[0].state = .succeeded
    let taskA = TranscriptionTask(
        schemaVersion: 2,
        id: UUID().uuidString.lowercased(),
        inputPath: realA.path,
        inputSHA256: "a",
        duration: 10,
        createdAt: "2026-12-11T00:00:00Z",
        primaryModel: .qwen,
        runs: [run],
        recognitionMode: .merged
    )
    let taskB = TranscriptionTask(
        schemaVersion: 2,
        id: UUID().uuidString.lowercased(),
        inputPath: realB.path,
        inputSHA256: "b",
        duration: 10,
        createdAt: "2026-12-11T00:01:00Z",
        primaryModel: .qwen,
        runs: [run],
        recognitionMode: .merged
    )
    try TranscriptionStore.directory(store.taskDirectory(taskA.id))
    try store.save(taskA)
    try TranscriptionStore.directory(store.taskDirectory(taskB.id))
    try store.save(taskB)

    let transcription = TranscriptionModel(storeRoot: storeDir, checkCredentials: { false })
    _ = await transcription.refresh()
    #expect(transcription.task(for: link.path)?.id == taskA.id)

    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realB)
    #expect(transcription.task(for: link.path)?.id == taskB.id)
}

@Test @MainActor
func detailSessionStatePreservesDraftsAndExpandedRowsAcrossOffscreenRecycle() {
    let store = DetailSessionStore()
    let entry = store.entry(for: "/tmp/rec-1.m4a")
    entry.expandedSegmentIDs = [3, 17]
    entry.readingModel = .moss
    entry.minutesEditing = true
    entry.minutesDraft = "未保存的纪要草稿"

    let reacquired = store.entry(for: "/tmp/rec-1.m4a")
    #expect(reacquired.expandedSegmentIDs == [3, 17])
    #expect(reacquired.readingModel == .moss)
    #expect(reacquired.minutesEditing == true)
    #expect(reacquired.minutesDraft == "未保存的纪要草稿")
}

@Test @MainActor
func transcriptSectionRendersInLightAndDarkModeWithLazyLayout() async throws {
    _ = NSApplication.shared

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-ui-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "meetingtape-ui-\(UUID().uuidString)"
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let model = try makeIsolatedModel(root: root, suite: suite)

    model.records = makeSyntheticRecords(count: 6)
    let item = model.records[0]
    let (moss, qwen) = makeSyntheticTranscriptPair(primaryCount: 40, otherCount: 20)
    var mossRun = TranscriptRun(model: .moss, revision: "ui", sources: [.system, .microphone])
    mossRun.sources[0].state = .succeeded
    mossRun.sources[1].state = .succeeded
    var qwenRun = TranscriptRun(model: .qwen, revision: "ui", sources: [.system, .microphone])
    qwenRun.sources[0].state = .succeeded
    qwenRun.sources[1].state = .succeeded
    let task = TranscriptionTask(
        schemaVersion: 2,
        id: "ui-task-1",
        inputPath: item.url.path,
        inputSHA256: "ui",
        sessionID: item.snapshot.sessionID,
        duration: 2400,
        createdAt: item.snapshot.startedAt,
        primaryModel: .moss,
        runs: [mossRun, qwenRun],
        recognitionMode: .separate,
        nativeSourceMapping: true
    )
    model.transcription.tasks = [task]
    model.transcription.results = [task.id: [.moss: moss, .qwen: qwen]]
    await model.transcription.prepareComparison(for: task.id, activeModel: .moss)
    let detail = model.detailState.entry(for: item.reviewID)

    for appearanceName in [NSAppearance.Name.aqua, NSAppearance.Name.darkAqua] {
        let appearance = try #require(NSAppearance(named: appearanceName))
        let rootView = ScrollView {
            LazyVStack(alignment: .leading, spacing: 25) {
                TranscriptSection(
                    item: item,
                    detail: detail,
                    recordingActive: false,
                    playbackDisabled: false,
                    onPlaySegment: { _ in }
                )
            }.padding(31)
        }
        .frame(width: 720, height: 640)
        .background(Color(nsColor: .textBackgroundColor))
        .environment(model.transcription)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        let hosting = NSHostingView(rootView: rootView)
        hosting.appearance = appearance
        hosting.frame = NSRect(x: 0, y: 0, width: 720, height: 640)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)
    }
}


@Test @MainActor
func taskLookupNotifiesOnNewTaskAndPrefersNewerSamePathTaskAndEvictsMainThreadSlots() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-tr-lru-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let transcription = TranscriptionModel(storeRoot: root, checkCredentials: { false })
    let sessionID = UUID().uuidString.lowercased()
    let audioPath = "/tmp/retranscribe-test.m4a"

    let lookupInvalidations = InvalidationCounter()
    withObservationTracking {
        _ = transcription.task(for: audioPath, sessionID: sessionID)
    } onChange: {
        lookupInvalidations.increment()
    }

    var run = TranscriptRun(model: .qwen, revision: "r1", sources: [.merged])
    run.sources[0].state = .succeeded
    let older = TranscriptionTask(
        schemaVersion: 2,
        id: "task-old",
        inputPath: audioPath,
        inputSHA256: "old",
        sessionID: sessionID,
        duration: 10,
        createdAt: "2026-12-10T00:00:00Z",
        primaryModel: .qwen,
        runs: [run],
        recognitionMode: .merged
    )
    transcription.tasks = [older]
    #expect(lookupInvalidations.value > 0)
    #expect(transcription.task(for: audioPath, sessionID: sessionID)?.id == older.id)

    let newerNoSession = TranscriptionTask(
        schemaVersion: 2,
        id: "task-new",
        inputPath: audioPath,
        inputSHA256: "new",
        sessionID: nil,
        duration: 10,
        createdAt: "2026-12-11T00:00:00Z",
        primaryModel: .qwen,
        runs: [run],
        recognitionMode: .merged
    )
    transcription.tasks = [newerNoSession, older]
    #expect(transcription.task(for: audioPath, sessionID: sessionID)?.id == newerNoSession.id)

    // Session version tracks updates even on older task in same session.
    let v0 = transcription.sessionVersion(for: sessionID, inputPath: audioPath)
    transcription.results = [older.id: [.qwen: TranscriptResult(model: .qwen, revision: "r1", segments: [TranscriptSegment(id: 0, start: 0, end: 1, text: "hi")])]]
    let v1 = transcription.sessionVersion(for: sessionID, inputPath: audioPath)
    #expect(v1 != v0)

    // Main-thread slot comparison cache evicts beyond 6 tasks.
    var allResults: [String: [TranscriptModel: TranscriptResult]] = [:]
    for idx in 0..<7 {
        let id = "lru-task-\(idx)"
        allResults[id] = [.qwen: TranscriptResult(model: .qwen, revision: "r1", segments: [TranscriptSegment(id: 0, start: 0, end: 1, text: "t\(idx)")])]
    }
    transcription.results = allResults
    for idx in 0..<7 {
        await transcription.prepareComparison(for: "lru-task-\(idx)", activeModel: .qwen)
    }
    #expect(transcription.slot(for: "lru-task-0").comparison == nil)
    #expect(transcription.slot(for: "lru-task-6").comparison != nil)
}
