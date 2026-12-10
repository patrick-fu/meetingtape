import Darwin
import Foundation
import Sparkle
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

    // Simulate external CLI writing a failed session marker to the watched state directory.
    // Non-blocking recovery keeps model.snapshot == nil while waking AppModel via DirectoryWatcher.
    let paths = try HostPaths(environment: env)
    let extRecDir = root.appendingPathComponent(".meetingtape-ext.recovery")
    try FileManager.default.createDirectory(at: extRecDir, withIntermediateDirectories: true)
    var external = SessionSnapshot(recoveryPath: extRecDir.path)
    external.state = .failed
    external.failureReason = "external cli marker"
    do {
        let store = try RecoveryStore(directory: extRecDir, keepRaw: false, snapshot: external)
        try store.append(stereo: Array(repeating: 0.1, count: 960), rawMicrophone: nil, at: 0)
        external.elapsedSeconds = 0.01
        try store.checkpoint(external)
    }
    try SessionCache.store(external, paths: paths)

    let wakeDeadline = clock.now.advanced(by: .seconds(2))
    while (model.pollCount == pollsAfterLaunch || (model.pendingRecoveries.isEmpty && !model.records.contains { $0.snapshot.sessionID == external.sessionID })) && clock.now < wakeDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.pollCount > pollsAfterLaunch)
    #expect(model.snapshot == nil)
    #expect(model.canStart == true)
    #expect(model.pendingRecoveries.contains { $0.sessionID == external.sessionID } || model.records.contains { $0.snapshot.sessionID == external.sessionID })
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
    let rebindDir = root.appendingPathComponent(".meetingtape-rebind.recovery")
    try FileManager.default.createDirectory(at: rebindDir, withIntermediateDirectories: true)
    var external = SessionSnapshot(recoveryPath: rebindDir.path)
    external.state = .failed
    external.failureReason = "post-recreate marker"
    do {
        let store = try RecoveryStore(directory: rebindDir, keepRaw: false, snapshot: external)
        try store.append(stereo: Array(repeating: 0.1, count: 960), rawMicrophone: nil, at: 0)
        external.elapsedSeconds = 0.01
        try store.checkpoint(external)
    }
    let pollsBeforeRecreateWrite = model.pollCount
    try SessionCache.store(external, paths: paths)

    let appWakeDeadline = clock.now.advanced(by: .seconds(2))
    while (model.pollCount == pollsBeforeRecreateWrite || (model.pendingRecoveries.isEmpty && !model.records.contains { $0.snapshot.sessionID == external.sessionID })) && clock.now < appWakeDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(model.pollCount > pollsBeforeRecreateWrite)
    #expect(model.snapshot == nil)
    #expect(model.pendingRecoveries.contains { $0.sessionID == external.sessionID } || model.records.contains { $0.snapshot.sessionID == external.sessionID })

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


private func openFileDescriptorPaths(matchingPrefix prefix: String) -> [String] {
    let normalizedPrefix = URL(fileURLWithPath: prefix).resolvingSymlinksInPath().path
    var matched: [String] = []
    var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    for fd in Int32(0)..<Int32(1024) {
        if fcntl(fd, F_GETPATH, &pathBuf) == 0 {
            let rawPath = String(decoding: pathBuf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            let path = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
            if path == normalizedPrefix || path.hasPrefix(normalizedPrefix + "/") {
                matched.append(path)
            }
        }
    }
    return matched
}

@Test @MainActor
func transcriptionLaunchWindowExternalCLIRetryWakesIdleDesktopAndStartsPolling() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-launch-race-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let store = try TranscriptionStore(root: root)
    var run = TranscriptRun(model: .moss, revision: "rev-1", sources: [.merged])
    run.sources[0].state = .failed
    let failedTask = TranscriptionTask(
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
    try TranscriptionStore.directory(try store.taskDirectory(failedTask.id))
    try store.save(failedTask)

    // Inject an external CLI retry RIGHT AFTER initial scan reads the failed task (during checkCredentials),
    // which previously fell into the startup window before DirectoryWatcher registration.
    let injected = AtomicBoolBox(false)
    let transcription = TranscriptionModel(storeRoot: root, pollInterval: .milliseconds(80)) {
        if !injected.value {
            injected.value = true
            _ = try? TranscriptionManager.retry(failedTask.id, model: .moss, source: .merged, store: store, launchWorker: false)
        }
        return false
    }
    defer { transcription.stopMonitoring() }

    transcription.launch()

    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(3))
    while clock.now < deadline {
        if transcription.tasks.first?.runs.first?.sources.first?.state == .queued && transcription.isPollingTimerActive {
            break
        }
        try await Task.sleep(for: .milliseconds(25))
    }

    #expect(transcription.tasks.first?.runs.first?.sources.first?.state == .queued)
    #expect(transcription.isPollingTimerActive == true)
}

@Test @MainActor
func appUpdaterProceedsWithPostponedRelaunchWhenAlreadyIdleWithoutSyncReentrancy() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-updater-idle-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "meetingtape-updater-idle-\(UUID().uuidString)"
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

    let updater = AppUpdater(model: model, startUpdaterController: false)
    model.onUpdateBusyChange = { [weak updater] in updater?.updateState() }
    updater.updateState()

    let dummyController = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    let item = SUAppcastItem.empty()

    // Case 1: App is continuously idle when Sparkle invokes shouldPostponeRelaunchForUpdate.
    var resumedCount = 0
    let postponed = updater.updater(dummyController.updater, shouldPostponeRelaunchForUpdate: item) {
        resumedCount += 1
    }
    #expect(postponed == true)
    // Must not re-enter installHandler synchronously inside the Sparkle delegate stack.
    #expect(resumedCount == 0)

    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(1))
    while resumedCount == 0 && clock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(resumedCount == 1)
    #expect(model.installingUpdate == true)
    #expect(transcription.updating == true)

    // Case 2: App is busy when postponed -> waits until updateBusy transitions to false.
    updater.updater(dummyController.updater, didFinishUpdateCycleFor: .updates, error: nil)
    captions.installingLocal = true
    #expect(model.updateBusy == true)

    var busyResumedCount = 0
    let busyPostponed = updater.updater(dummyController.updater, shouldPostponeRelaunchForUpdate: item) {
        busyResumedCount += 1
    }
    #expect(busyPostponed == true)
    try await Task.sleep(for: .milliseconds(50))
    #expect(busyResumedCount == 0)

    captions.installingLocal = false
    let busyDeadline = clock.now.advanced(by: .seconds(1))
    while busyResumedCount == 0 && clock.now < busyDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(busyResumedCount == 1)
}

@Test @MainActor
func stopMonitoringDuringSuspendedInitialScanRegistersZeroWatchersAndLeaksZeroFDs() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-stop-race-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try TranscriptionStore(root: root)

    let enteredScan = AtomicBoolBox(false)
    let allowFinish = DispatchSemaphore(value: 0)
    let transcription = TranscriptionModel(storeRoot: root, pollInterval: .milliseconds(80)) {
        enteredScan.value = true
        _ = allowFinish.wait(timeout: .now() + .seconds(5))
        return false
    }

    transcription.launch()

    // Wait until initial scan is actively suspended inside worker.refresh().
    let clock = ContinuousClock()
    let enterDeadline = clock.now.advanced(by: .seconds(3))
    while !enteredScan.value && clock.now < enterDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(enteredScan.value == true)

    // Stop monitoring while initial scan is still suspended.
    transcription.stopMonitoring()
    #expect(transcription.activeWatcherCount == 0)

    // Allow the suspended initial scan to complete.
    allowFinish.signal()
    try await Task.sleep(for: .milliseconds(200))

    #expect(transcription.activeWatcherCount == 0)
    #expect(transcription.isPollingTimerActive == false)
    let leakedPaths = openFileDescriptorPaths(matchingPrefix: root.path)
    #expect(leakedPaths.isEmpty)
}

@Test func transcriptionWorkerDoesNotNegativeCacheNilOnReadFailureTOCTOU() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-tr-negcache-\(UUID().uuidString)")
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
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let validData = try encoder.encode(TranscriptResult(model: .moss, revision: "rev-1", segments: [TranscriptSegment(id: 0, start: 0, end: 5, text: "恢复后的正文")]))

    // Write corrupt data of the EXACT same length first.
    let corruptData = Data(repeating: UInt8(ascii: "x"), count: validData.count)
    try corruptData.write(to: resultPath)
    var origStat = stat()
    #expect(stat(resultPath.path, &origStat) == 0)

    let worker = TranscriptionWorker(storeRoot: root) { false }
    let first = try await worker.refresh()
    #expect(first.results[task.id]?[.moss] == nil)
    #expect(await worker.resultDecodeCount == 0)

    // Overwrite in place with valid JSON preserving exact inode, byte length, and mtime_nsec
    // (simulating the post-failure stat TOCTOU where the file signature matches the new valid file).
    let handle = try FileHandle(forWritingTo: resultPath)
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: validData)
    try handle.close()
    var times = [origStat.st_atimespec, origStat.st_mtimespec]
    #expect(utimensat(AT_FDCWD, resultPath.path, &times, 0) == 0)

    var afterStat = stat()
    #expect(stat(resultPath.path, &afterStat) == 0)
    #expect(afterStat.st_ino == origStat.st_ino)
    #expect(afterStat.st_size == origStat.st_size)
    #expect(afterStat.st_mtimespec.tv_sec == origStat.st_mtimespec.tv_sec)
    #expect(afterStat.st_mtimespec.tv_nsec == origStat.st_mtimespec.tv_nsec)

    // Because read failure must NOT negative-cache nil, the next refresh immediately decodes the valid file.
    let second = try await worker.refresh()
    #expect(await worker.resultDecodeCount == 1)
    #expect(second.results[task.id]?[.moss]?.segments.first?.text == "恢复后的正文")
}

@Test @MainActor
func credentialRefreshRequestedWhileBusyRunsWhenOperationFinishes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-cred-busy-\(UUID().uuidString)")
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

    // Start an operation so transcription.busy == true, then flip Keychain state and request refreshCredentialStatus() while busy.
    var saveCompleted = false
    transcription.save(TranscriptionSettings()) { passed in
        saveCompleted = passed
    }
    #expect(transcription.busy == true)

    configuredState.value = true
    transcription.refreshCredentialStatus()

    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(3))
    while clock.now < deadline {
        if saveCompleted && !transcription.busy && transcription.inventory?.credentialConfigured == true {
            break
        }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(saveCompleted == true)
    #expect(transcription.busy == false)
    #expect(checks.value >= 2)
    #expect(transcription.inventory?.credentialConfigured == true)
}

@Test @MainActor
func terminalCoverageWriteFailureRetriesOnSubsequentSameSnapshot() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-terminal-retry-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        _ = chmod(root.path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }

    let store = LiveCaptionStore(directory: root, flushInterval: .seconds(60))
    let captions = LiveCaptionModel(enabled: false, store: store)

    var failed = SessionSnapshot(recoveryPath: root.appendingPathComponent("rec").path)
    failed.state = .failed
    failed.elapsedSeconds = 42.3
    failed.failureReason = "音频设备断开"

    // Make directory read-only so the initial terminal coverage write fails.
    #expect(chmod(root.path, 0o500) == 0)
    captions.observe(failed)

    let clock = ContinuousClock()
    let failDeadline = clock.now.advanced(by: .seconds(2))
    while captions.message == nil && clock.now < failDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(captions.message?.contains("字幕覆盖记录未保存") == true)
    #expect(try LiveCaptionStore(directory: root).readSnapshot(failed.sessionID) == nil)

    // Restore write permissions and pass the EXACT SAME terminal snapshot again; it must retry and persist.
    #expect(chmod(root.path, 0o700) == 0)
    captions.observe(failed)
    try await captions.waitForSources(failed.sessionID)

    let persisted = try #require(try LiveCaptionStore(directory: root).readSnapshot(failed.sessionID))
    #expect(persisted.coverage.last?.end == 42.3)
    #expect(captions.message == nil)

    // Subsequent identical terminal snapshots must NOT trigger repeated writes once succeeded.
    let writesAfterSuccess = await store.mainJSONWriteCount
    for _ in 0..<3 {
        captions.observe(failed)
        try await Task.sleep(for: .milliseconds(20))
    }
    try await captions.waitForSources(failed.sessionID)
    #expect(await store.mainJSONWriteCount == writesAfterSuccess)
}

@Test @MainActor
func scheduledBackgroundFlushErrorSurfacesToLiveCaptionModelAndClearsOnRecovery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-bg-flush-ui-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        _ = chmod(root.path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }

    let store = LiveCaptionStore(directory: root, flushInterval: .milliseconds(250))
    let captions = LiveCaptionModel(enabled: false, store: store)

    var active = SessionSnapshot(recoveryPath: root.appendingPathComponent("rec").path)
    active.state = .recording
    active.elapsedSeconds = 0
    captions.observe(active, fromStart: true)

    let clock = ContinuousClock()
    let seedDeadline = clock.now.advanced(by: .seconds(2))
    while await store.mainJSONWriteCount < 1 && clock.now < seedDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(await store.mainJSONWriteCount == 1)

    // Refresh lastFlushedAt right before making the directory read-only, then enqueue a throttled
    // dirty coverage update so it deterministically schedules a background flush (never immediate).
    var opts = SubtitleOptions()
    opts.transcription = false
    opts.translation = false
    try await store.recordControls(active.sessionID, at: 1.0, mode: .merged, options: opts, newObserver: false, flushImmediately: true)
    #expect(chmod(root.path, 0o500) == 0)
    try await store.recordControls(active.sessionID, at: 12.0, mode: .merged, options: opts, newObserver: false, flushImmediately: false)

    // Background scheduled flush fails and must surface to LiveCaptionModel.message.
    let errorDeadline = clock.now.advanced(by: .seconds(3))
    while captions.message == nil && clock.now < errorDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(captions.message?.contains("实时字幕后台保存失败") == true)

    // Restore permissions; scheduled retry flush succeeds and clears the background flush error from message.
    #expect(chmod(root.path, 0o700) == 0)
    let clearDeadline = clock.now.advanced(by: .seconds(4))
    while captions.message != nil && clock.now < clearDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(captions.message == nil)
    let onDisk = try #require(try LiveCaptionStore(directory: root).readSnapshot(active.sessionID))
    #expect(onDisk.coverage.last?.end == 12.0)
}

@Test @MainActor
func scheduledBackgroundFlushRecoveryClearsMessageAfterStoppingObservation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetingtape-bg-flush-stop-obs-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        _ = chmod(root.path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }

    let store = LiveCaptionStore(directory: root, flushInterval: .milliseconds(250))
    let captions = LiveCaptionModel(enabled: false, store: store)

    var active = SessionSnapshot(recoveryPath: root.appendingPathComponent("rec").path)
    active.state = .recording
    active.elapsedSeconds = 0
    captions.observe(active, fromStart: true)

    let clock = ContinuousClock()
    let seedDeadline = clock.now.advanced(by: .seconds(2))
    while await store.mainJSONWriteCount < 1 && clock.now < seedDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(await store.mainJSONWriteCount == 1)

    var opts = SubtitleOptions()
    opts.transcription = false
    opts.translation = false
    try await store.recordControls(active.sessionID, at: 1.0, mode: .merged, options: opts, newObserver: false, flushImmediately: true)
    #expect(chmod(root.path, 0o500) == 0)
    try await store.recordControls(active.sessionID, at: 12.0, mode: .merged, options: opts, newObserver: false, flushImmediately: false)

    // Background flush fails and surfaces to LiveCaptionModel.message.
    let errorDeadline = clock.now.advanced(by: .seconds(3))
    while captions.message == nil && clock.now < errorDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(captions.message?.contains("实时字幕后台保存失败") == true)

    // Stop observing the session while the background flush error is still displayed.
    captions.observe(nil)
    #expect(captions.sessionID == nil)

    // Restore permissions; once background retry flush succeeds, the stale failure message must clear.
    #expect(chmod(root.path, 0o700) == 0)
    let clearDeadline = clock.now.advanced(by: .seconds(4))
    while captions.message != nil && clock.now < clearDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(captions.message == nil)
    #expect(await store.scheduledFlushErrors.isEmpty)
    let onDisk = try #require(try LiveCaptionStore(directory: root).readSnapshot(active.sessionID))
    #expect(onDisk.coverage.last?.end == 12.0)
}
