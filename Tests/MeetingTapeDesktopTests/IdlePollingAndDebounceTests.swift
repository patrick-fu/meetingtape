import Darwin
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


private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Bool
    init(_ initial: Bool) { self.storage = initial }
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

@Test @MainActor
func idleTranscriptionModelWakesOnExternalRetryAndResultWriteOfExistingTask() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-ext-retry-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    let store = try TranscriptionStore(root: root)
    var run = TranscriptRun(model: .moss, revision: "rev-1", sources: [.merged])
    run.sources[0].state = .failed
    run.sources[0].error = "模拟首次失败"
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

    let model = TranscriptionModel(storeRoot: root, pollInterval: .seconds(60)) { false }
    defer { model.stopMonitoring() }
    model.launch()

    let clock = ContinuousClock()
    let readyDeadline = clock.now.advanced(by: .seconds(2))
    while !model.stateLoaded && clock.now < readyDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.stateLoaded)
    #expect(model.isPollingTimerActive == false)
    #expect(model.tasks.first?.runs.first?.state == .failed)

    // Wait briefly to ensure watchers are attached and idle.
    try await Task.sleep(for: .milliseconds(150))

    // Simulate external CLI retrying the existing task (atomic replace inside tasks/<id>/task.json).
    let externalStore = try TranscriptionStore(root: root)
    _ = try TranscriptionManager.retry(task.id, model: .moss, source: .merged, store: externalStore, launchWorker: false)

    let wakeDeadline = clock.now.advanced(by: .seconds(2))
    while model.tasks.first?.runs.first?.state != .queued && clock.now < wakeDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(model.tasks.first?.runs.first?.state == .queued)
    #expect(model.isPollingTimerActive == true)

    // External worker writes completed result + saves succeeded task; model wakes and reads result.
    var completed = try externalStore.task(task.id)
    completed.runs[0].sources[0].state = .succeeded
    try externalStore.write(TranscriptResult(model: .moss, revision: "rev-1", segments: [TranscriptSegment(id: 0, start: 0, end: 4, text: "重试成功文本")]), to: try externalStore.resultPath(task.id, model: .moss, source: .merged))
    try externalStore.save(completed)

    let resultDeadline = clock.now.advanced(by: .seconds(2))
    while model.results[task.id]?[.moss]?.segments.first?.text != "重试成功文本" && clock.now < resultDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(model.results[task.id]?[.moss]?.segments.first?.text == "重试成功文本")
}

@Test @MainActor
func directoryWatcherAndModelsSelfHealAfterDirectoryDeleteAndRecreate() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-rebind-\(UUID().uuidString)")
    let stateDir = root.appendingPathComponent("state")
    let transcriptionDir = root.appendingPathComponent("transcription")
    let libraryDir = root.appendingPathComponent("library")
    let captionsDir = root.appendingPathComponent("captions")
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: transcriptionDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let suite = "meetingtape-rebind-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(root.path, forKey: "outputDirectory")

    let env = ["MEETINGTAPE_STATE_DIR": stateDir.path]
    let nonexistentHelper = root.appendingPathComponent("does-not-exist-meetingtape")
    let transcription = TranscriptionModel(storeRoot: transcriptionDir, pollInterval: .seconds(60)) { false }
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
    try await Task.sleep(for: .milliseconds(150))

    // Delete and recreate stateDir; AppModel watcher must rebind and wake on a subsequent write.
    try FileManager.default.removeItem(at: stateDir)
    try await Task.sleep(for: .milliseconds(100))
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try await Task.sleep(for: .milliseconds(150))

    let paths = try HostPaths(environment: env)
    var external = SessionSnapshot(recoveryPath: root.appendingPathComponent("rebind-recovery").path)
    external.state = .failed
    external.failureReason = "post-recreate marker"
    try SessionCache.store(external, paths: paths)

    let appWakeDeadline = clock.now.advanced(by: .seconds(2))
    while model.snapshot?.sessionID != external.sessionID && clock.now < appWakeDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(model.snapshot?.sessionID == external.sessionID)

    // Delete and recreate transcriptionDir; TranscriptionModel watcher must self-heal and wake.
    try FileManager.default.removeItem(at: transcriptionDir)
    try await Task.sleep(for: .milliseconds(100))
    let recreatedStore = try TranscriptionStore(root: transcriptionDir)
    try await Task.sleep(for: .milliseconds(150))

    var run = TranscriptRun(model: .moss, revision: "rev-1", sources: [.merged])
    run.sources[0].state = .succeeded
    let newTask = TranscriptionTask(
        schemaVersion: 2,
        id: UUID().uuidString.lowercased(),
        inputPath: "/tmp/recreated.m4a",
        inputSHA256: "def456",
        duration: 12,
        createdAt: "2026-12-08T00:00:00Z",
        primaryModel: .moss,
        runs: [run],
        recognitionMode: .merged,
        nativeSourceMapping: false
    )
    try TranscriptionStore.directory(try recreatedStore.taskDirectory(newTask.id))
    try recreatedStore.save(newTask)

    let trWakeDeadline = clock.now.advanced(by: .seconds(2))
    while !transcription.tasks.contains(where: { $0.id == newTask.id }) && clock.now < trWakeDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(transcription.tasks.contains(where: { $0.id == newTask.id }))
}

@Test func transcriptionWorkerInvalidatesCacheOnSameMtimeEqualLengthAtomicReplace() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-tr-samemtime-\(UUID().uuidString)")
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
    try store.write(TranscriptResult(model: .moss, revision: "rev-1", segments: [TranscriptSegment(id: 0, start: 0, end: 5, text: "AAAA")]), to: resultPath)

    let worker = TranscriptionWorker(storeRoot: root) { false }
    let first = try await worker.refresh()
    #expect(await worker.resultDecodeCount == 1)
    #expect(first.results[task.id]?[.moss]?.segments.first?.text == "AAAA")

    // Capture original mtime/size and perform an equal-length atomic replace preserving exact mtime_nsec.
    var origStat = stat()
    #expect(stat(resultPath.path, &origStat) == 0)

    let tempURL = resultPath.deletingLastPathComponent().appendingPathComponent("replace-\(UUID().uuidString).tmp")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let replacementData = try encoder.encode(TranscriptResult(model: .moss, revision: "rev-1", segments: [TranscriptSegment(id: 0, start: 0, end: 5, text: "BBBB")]))
    #expect(Int64(replacementData.count) == origStat.st_size)
    try replacementData.write(to: tempURL)
    var times = [origStat.st_atimespec, origStat.st_mtimespec]
    #expect(utimensat(AT_FDCWD, tempURL.path, &times, 0) == 0)
    #expect(rename(tempURL.path, resultPath.path) == 0)

    var newStat = stat()
    #expect(stat(resultPath.path, &newStat) == 0)
    #expect(newStat.st_size == origStat.st_size)
    #expect(newStat.st_mtimespec.tv_sec == origStat.st_mtimespec.tv_sec)
    #expect(newStat.st_mtimespec.tv_nsec == origStat.st_mtimespec.tv_nsec)
    #expect(newStat.st_ino != origStat.st_ino)

    let second = try await worker.refresh()
    #expect(await worker.resultDecodeCount == 2)
    #expect(second.results[task.id]?[.moss]?.segments.first?.text == "BBBB")
}

@Test @MainActor
func credentialCacheRefreshesOnDemandWithoutIdlePolling() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-cred-refresh-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try TranscriptionStore(root: root)

    let configuredState = AtomicBoolBox(false)
    let checks = AtomicCounter()
    let transcription = TranscriptionModel(storeRoot: root, pollInterval: .seconds(60)) {
        checks.increment()
        return configuredState.value
    }
    defer { transcription.stopMonitoring() }

    #expect(await transcription.refresh())
    #expect(checks.value == 1)
    #expect(transcription.inventory?.credentialConfigured == false)

    // External Keychain update; ordinary refresh still uses cached state without polling Keychain.
    configuredState.value = true
    #expect(await transcription.refresh())
    #expect(checks.value == 1)
    #expect(transcription.inventory?.credentialConfigured == false)

    // On-demand refresh (opening Settings or app reactivation) refreshes Keychain once.
    #expect(await transcription.refreshCredentialStatusNow())
    #expect(checks.value == 2)
    #expect(transcription.inventory?.credentialConfigured == true)
}

@Test @MainActor
func updateBusyNotificationDecoupledFromWindowDiffAndReadsPostWriteValue() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-ubusy-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "meetingtape-ubusy-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let transcription = TranscriptionModel(storeRoot: root) { false }
    let captions = LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions")))
    let model = AppModel(
        liveCaptions: captions,
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        transcription: transcription
    )
    model.bindBusyObservers()

    // Put model into loaded idle state first by simulating recordingStatusLoaded & transcription.stateLoaded via snapshot/operation.
    var observedBusyValues: [Bool] = []
    var windowChangeCount = 0
    model.onChange = { windowChangeCount += 1 }
    model.onUpdateBusyChange = { [unowned model] in
        observedBusyValues.append(model.updateBusy)
    }

    // Window-only state change (panelPinned) updates WindowSyncState without firing updateBusy callback.
    let beforeWindow = WindowSyncState.capture(from: model)
    model.panelPinned.toggle()
    let afterWindow = WindowSyncState.capture(from: model)
    #expect(beforeWindow != afterWindow)
    #expect(windowChangeCount == 1)
    #expect(observedBusyValues.isEmpty)

    // Put transcription & recording status into non-busy state via explicit helper transitions:
    // First make sure updateBusy starts true (unloaded), then verify installingLocal transitions read post-write values.
    // Use operation = nil -> "op" -> nil won't toggle while !recordingStatusLoaded, so test via fresh ready model.
    // Let's load status cleanly in an async companion test below; here verify direct WindowSyncState has no updateBusy coupling.
    model.panelExpanded.toggle()
    #expect(WindowSyncState.capture(from: model) != afterWindow)
    #expect(observedBusyValues.isEmpty)
}

@Test @MainActor
func updateBusyCallbackReadsPostWriteInstallingLocalValue() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-ubusy-post-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "meetingtape-ubusy-post-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let transcription = TranscriptionModel(storeRoot: root.appendingPathComponent("tr")) { false }
    let captions = LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions")))
    let model = AppModel(
        liveCaptions: captions,
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        transcription: transcription,
        runRecordingCommand: { _ in nil }
    )
    model.bindBusyObservers()
    await transcription.refresh()
    await model.poll()
    #expect(model.updateBusy == false)

    var observedBusyValues: [Bool] = []
    var windowChangeCount = 0
    model.onChange = { windowChangeCount += 1 }
    model.onUpdateBusyChange = { [unowned model] in
        observedBusyValues.append(model.updateBusy)
    }

    // Toggling liveCaptions.installingLocal must deliver post-write updateBusy (true, then false) without triggering window diff.
    captions.installingLocal = true
    captions.installingLocal = false
    #expect(observedBusyValues == [true, false])
    #expect(windowChangeCount == 0)
}

@Test @MainActor
func retainedFailedSessionDoesNotRewriteLiveCaptionArchiveRepeatedly() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-failed-idle-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let store = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let captions = LiveCaptionModel(enabled: false, store: store)

    var failed = SessionSnapshot(recoveryPath: root.appendingPathComponent("rec").path)
    failed.state = .failed
    failed.elapsedSeconds = 42.3
    failed.failureReason = "音频设备断开"

    // Repeated 30s fallback polls observing the same retained failed session.
    for _ in 0..<5 {
        captions.observe(failed)
        try await Task.sleep(for: .milliseconds(30))
    }
    try await captions.waitForSources(failed.sessionID)

    #expect(await store.mainJSONWriteCount == 1)
    let firstArchive = try #require(try LiveCaptionStore(directory: root).readSnapshot(failed.sessionID))
    #expect(firstArchive.updateRevision == 1)

    // If elapsedSeconds actually advances, coverage change IS recorded and persisted.
    failed.elapsedSeconds = 45.0
    captions.observe(failed)
    try await Task.sleep(for: .milliseconds(30))
    try await captions.waitForSources(failed.sessionID)

    #expect(await store.mainJSONWriteCount == 2)
    let updatedArchive = try #require(try LiveCaptionStore(directory: root).readSnapshot(failed.sessionID))
    #expect(updatedArchive.updateRevision == 2)
    #expect(updatedArchive.coverage.last?.end == 45.0)
}
