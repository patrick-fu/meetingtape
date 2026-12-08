import Foundation
import Testing
@testable import MeetingTapeCore
@testable import MeetingTapeDesktop
@testable import MeetingTapeTranscription

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    func increment() {
        lock.lock(); storage += 1; lock.unlock()
    }
    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}

@Test @MainActor
func idleAppModelSpawnsZeroSubprocessesAndWakesOnDirectoryChange() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-idle-test-\(UUID().uuidString)")
    let stateDir = root.appendingPathComponent("state")
    let transcriptionDir = root.appendingPathComponent("transcription")
    let libraryDir = root.appendingPathComponent("library")
    let captionsDir = root.appendingPathComponent("captions")
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: transcriptionDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let suite = "meetingtape-idle-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(root.path, forKey: "outputDirectory")

    let env = ["MEETINGTAPE_STATE_DIR": stateDir.path]
    let nonexistentHelper = root.appendingPathComponent("does-not-exist-meetingtape")
    let keychainChecks = AtomicCounter()
    let transcription = TranscriptionModel(storeRoot: transcriptionDir, pollInterval: .milliseconds(100)) {
        keychainChecks.increment()
        return false
    }
    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: captionsDir)),
        files: LibraryFiles(directory: libraryDir),
        defaults: defaults,
        transcription: transcription,
        hostWatchEnvironment: env,
        activePollInterval: .milliseconds(100),
        idleFallbackInterval: .seconds(60),
        runRecordingCommand: { arguments in
            try await RecordingClient.inProcessCommand(arguments, helperExecutable: nonexistentHelper, environment: env)
        }
    )
    defer { model.stopMonitoring() }

    model.launch()
    let clock = ContinuousClock()
    let readyDeadline = clock.now.advanced(by: .seconds(2))
    while (!model.recordingStatusLoaded || !transcription.stateLoaded) && clock.now < readyDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.recordingStatusLoaded)
    #expect(transcription.stateLoaded)
    #expect(model.errorMessage == nil)

    // Stay idle for 1.1s (would have triggered ~2+ 500ms polls and ~10 100ms polls previously).
    let pollsAfterLaunch = model.pollCount
    let refreshesAfterLaunch = await transcription.worker.refreshCount
    try await Task.sleep(for: .milliseconds(1100))

    // Zero additional polls, zero subprocess failures, zero Keychain polling, transcription timer stopped!
    #expect(model.pollCount == pollsAfterLaunch)
    #expect(model.errorMessage == nil)
    #expect(transcription.isPollingTimerActive == false)
    #expect(await transcription.worker.refreshCount == refreshesAfterLaunch)
    #expect(keychainChecks.value == 1)

    // Simulate external CLI writing a failed/active session marker to the watched state directory.
    let paths = try HostPaths(environment: env)
    var external = SessionSnapshot(recoveryPath: root.appendingPathComponent("ext-recovery").path)
    external.state = .failed
    external.failureReason = "external cli marker"
    try SessionCache.store(external, paths: paths)

    let wakeDeadline = clock.now.advanced(by: .seconds(2))
    while model.pollCount == pollsAfterLaunch && clock.now < wakeDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.pollCount > pollsAfterLaunch)
    #expect(model.snapshot?.sessionID == external.sessionID)
}

@Test func transcriptionWorkerCachesTranscriptResultsAndKeychainState() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-tr-cache-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    let store = try TranscriptionStore(root: root)
    var run = TranscriptRun(model: .moss, revision: "rev-1", sources: [.merged])
    run.sources[0].state = .succeeded
    let task = TranscriptionTask(
        schemaVersion: 2,
        id: UUID().uuidString.lowercased(),
        inputPath: "/tmp/recording.m4a",
        inputSHA256: "abc123",
        duration: 30,
        createdAt: "2026-12-08T00:00:00Z",
        primaryModel: .moss,
        runs: [run],
        recognitionMode: .merged,
        nativeSourceMapping: false
    )
    try TranscriptionStore.directory(try store.taskDirectory(task.id))
    try store.save(task)
    let resultPath = try store.resultPath(task.id, model: .moss, source: .merged)
    try store.write(TranscriptResult(model: .moss, revision: "rev-1", segments: [TranscriptSegment(id: 0, start: 0, end: 5, text: "首次解码文本")]), to: resultPath)

    let keychainChecks = AtomicCounter()
    let worker = TranscriptionWorker(storeRoot: root) {
        keychainChecks.increment()
        return true
    }

    // 5 consecutive refreshes decode result only once and check Keychain only once.
    var latest: TranscriptionWorker.Snapshot?
    for _ in 0..<5 {
        latest = try await worker.refresh()
    }
    #expect(await worker.resultDecodeCount == 1)
    #expect(await worker.credentialCheckCount == 1)
    #expect(keychainChecks.value == 1)
    #expect(latest?.inventory.credentialConfigured == true)
    #expect(latest?.results[task.id]?[.moss]?.segments.first?.text == "首次解码文本")

    // Updating the result file invalidates the (path, mtime, size) cache and triggers a fresh decode.
    try store.write(TranscriptResult(model: .moss, revision: "rev-1", segments: [TranscriptSegment(id: 0, start: 0, end: 5, text: "更新后的更长解码文本内容")]), to: resultPath)
    let updated = try await worker.refresh()
    #expect(await worker.resultDecodeCount == 2)
    #expect(await worker.credentialCheckCount == 1)
    #expect(updated.results[task.id]?[.moss]?.segments.first?.text == "更新后的更长解码文本内容")
}

@Test @MainActor
func windowSyncStateDeduplicatesIdenticalSnapshots() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-wsync-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "meetingtape-wsync-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults
    )

    let idleA = WindowSyncState.capture(from: model)
    let idleB = WindowSyncState.capture(from: model)
    #expect(idleA == idleB)

    var snap = SessionSnapshot(recoveryPath: root.path)
    snap.state = .recording
    snap.elapsedSeconds = 12.1
    model.snapshot = snap
    let recA = WindowSyncState.capture(from: model)
    #expect(recA != idleA)
    #expect(recA.panelVisible == true)

    // Sub-second elapsed advance (12.1s -> 12.4s) keeps identical formatted statusTitle -> deduped!
    snap.elapsedSeconds = 12.4
    model.snapshot = snap
    let recB = WindowSyncState.capture(from: model)
    #expect(recA == recB)

    // Next second (13.0s) changes statusTitle -> detected!
    snap.elapsedSeconds = 13.0
    model.snapshot = snap
    let recC = WindowSyncState.capture(from: model)
    #expect(recC != recB)
}
