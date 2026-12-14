import AVFoundation
import Darwin
import Foundation
import Testing
@testable import MeetingTapeCore
@testable import MeetingTapeDesktop
@testable import MeetingTapeTranscription

// MARK: - Helpers

private func makeRecoveryDirectory(
    in parent: URL,
    sessionID: String,
    startedAt: String = "2026-01-01T10:00:00Z",
    frames: Int = 4_800,
    failureReason: String? = "The microphone disconnected"
) throws -> (directory: URL, snapshot: SessionSnapshot) {
    let dir = parent.appendingPathComponent(".meetingtape-\(sessionID).recovery", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var snap = SessionSnapshot(sessionID: sessionID, recoveryPath: dir.path)
    snap.startedAt = startedAt
    snap.state = .failed
    snap.failureReason = failureReason
    let store = try RecoveryStore(directory: dir, keepRaw: false, snapshot: snap)
    if frames > 0 {
        let stereo = (0..<frames).flatMap { index -> [Float] in
            let t = Double(index) / 48_000.0
            return [Float(0.15 * sin(2 * .pi * 440 * t)), Float(0.12 * sin(2 * .pi * 880 * t))]
        }
        try store.append(stereo: stereo, rawMicrophone: nil, at: 0)
        snap.elapsedSeconds = Double(frames) / 48_000.0
        try store.checkpoint(snap)
    }
    return (dir, snap)
}

private func makeDummyAudioFile(at url: URL) throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
    buffer.frameLength = 480
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
}

private actor GatedCommandHarness {
    var statusResponse: SessionSnapshot?
    private(set) var recoverCalls: [[String]] = []
    private var gateRecover = false
    private var released = false
    private var customRecoverHandler: (@Sendable ([String]) async throws -> SessionSnapshot)?

    init(status: SessionSnapshot? = nil, gateRecover: Bool = false) {
        self.statusResponse = status
        self.gateRecover = gateRecover
    }

    func setStatus(_ value: SessionSnapshot?) {
        statusResponse = value
    }

    func setRecoverHandler(_ handler: @escaping @Sendable ([String]) async throws -> SessionSnapshot) {
        customRecoverHandler = handler
    }

    func releaseRecover() {
        released = true
    }

    func run(_ arguments: [String]) async throws -> SessionSnapshot? {
        switch arguments.first {
        case "status":
            return statusResponse
        case "recover":
            recoverCalls.append(arguments)
            if gateRecover {
                let clock = ContinuousClock()
                let deadline = clock.now + .seconds(5)
                while !released {
                    guard clock.now < deadline else { throw DesktopFailure(message: "Gated recover timed out") }
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            if let handler = customRecoverHandler {
                return try await handler(arguments)
            }
            let rest = Array(arguments.dropFirst()).filter { $0 != "--json" }
            return try RecordingRecovery.recover(directory: rest[0], outputDirectory: rest[2])
        default:
            return nil
        }
    }
}

// MARK: - 1. Historical Failed Auto-Recovery + Live Session & Caption Isolation

@Test @MainActor
func historicalFailedRecoveryRunsInBackgroundWithoutBlockingStartOrHijackingLiveSession() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-hist-bg-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    let oldID = UUID().uuidString.lowercased()
    let (recoveryDir, failedSnap) = try makeRecoveryDirectory(in: outDir, sessionID: oldID, frames: 4_800)
    defaults.set(["sessionID": oldID, "title": "旧会议保留标题"], forKey: "activeRecordingTitle")

    // Seed an existing completed recording to verify selectedID is not hijacked
    let existingAudio = outDir.appendingPathComponent("existing.m4a")
    try makeDummyAudioFile(at: existingAudio)
    var existingSnap = SessionSnapshot(sessionID: "existing-session", recoveryPath: outDir.path)
    existingSnap.state = .completed
    existingSnap.outputPath = existingAudio.path
    existingSnap.startedAt = "2025-12-01T00:00:00Z"

    let captionsStore = LiveCaptionStore(directory: root.appendingPathComponent("captions"))
    // Seed live caption archive for the crashed session so we verify sessionID preservation
    try await captionsStore.recordControls(oldID, at: 0.1, mode: .merged, options: SubtitleOptions(), newObserver: true, flushImmediately: true)

    let captions = LiveCaptionModel(enabled: false, store: captionsStore)
    let files = LibraryFiles(directory: root.appendingPathComponent("library"))
    let harness = GatedCommandHarness(status: failedSnap, gateRecover: true)
    let model = AppModel(
        liveCaptions: captions,
        files: files,
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harness.run
    )
    model.records = [RecordingItem(snapshot: existingSnap, title: "已有录音 existing", starred: true)]
    model.select(existingAudio.path)
    model.query = "existing"
    model.filter = "starred"

    // Poll discovers historical .failed -> NEVER occupies snapshot, NEVER blocks start, NEVER opens panel
    await model.poll()
    #expect(model.snapshot == nil)
    #expect(model.active == false)
    #expect(model.canStart == true)
    #expect(model.primaryRecordAction == .start)
    #expect(model.panelVisible == false)
    #expect(model.interruptedAlert == nil)
    #expect(model.operation == nil)
    #expect(model.pendingRecoveries.count == 1)
    #expect(model.pendingRecoveries.first?.sessionID == oldID)
    #expect(model.pendingRecoveries.first?.title == "旧会议保留标题")
    #expect(model.hasActiveRecovery == true)
    #expect(model.updateBusy == true)

    // Wait until background recovery task actually starts running
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while await harness.recoverCalls.isEmpty, clock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await harness.recoverCalls.count == 1)
    #expect(model.isRecoveringInBackground == true)
    #expect(model.canStart == true) // Still 0s startable while recovery is running!

    // Simulate a NEW live recording starting concurrently while old recovery is mid-flight
    var newLive = SessionSnapshot(sessionID: "new-live-session", recoveryPath: outDir.appendingPathComponent(".meetingtape-new.recovery").path)
    newLive.state = .recording
    newLive.elapsedSeconds = 3.0
    model.snapshot = newLive
    model.activeTitle = "当前新会议"
    captions.observe(newLive, fromStart: true)
    #expect(captions.sessionID == "new-live-session")

    // Release background recovery -> finishes cleanly
    await harness.releaseRecover()
    await model.waitForRecoveriesToSettle()

    #expect(model.pendingRecoveries.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: recoveryDir.path))

    // Recovered item added in-place with original title and matching sessionID for LiveCaptions archive
    let recoveredItem = try #require(model.records.first { $0.snapshot.sessionID == oldID })
    #expect(recoveredItem.title == "旧会议保留标题")
    #expect(FileManager.default.fileExists(atPath: recoveredItem.id))
    let loadedArchive = try await captionsStore.load(recoveredItem.snapshot.sessionID)
    #expect(loadedArchive != nil)

    // Hard invariants: live session, activeTitle, selectedID, filter/query, and LiveCaptionModel untouched!
    #expect(model.snapshot?.sessionID == "new-live-session")
    #expect(model.activeTitle == "当前新会议")
    #expect(model.selectedID == existingAudio.path)
    #expect(model.query == "existing")
    #expect(model.filter == "starred")
    #expect(captions.sessionID == "new-live-session")
}

// MARK: - 2. Zero-Frame Empty Recovery Auto-Cleaned Silently

@Test @MainActor
func emptyZeroFrameRecoveryDirectoryIsSilentlyCleanedWithoutBlockingOrAlert() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-zero-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    let (emptyDir, emptySnap) = try makeRecoveryDirectory(in: outDir, sessionID: "empty-0-frame", frames: 0)
    let paths = try HostPaths(environment: ["MEETINGTAPE_STATE_DIR": stateDir.path])
    try SessionCache.store(emptySnap, paths: paths)

    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: { args in
            guard args.first == "status" else { return nil }
            return try HostTransport.querySnapshot(.status, paths: paths)
        }
    )

    await model.poll()
    #expect(!FileManager.default.fileExists(atPath: emptyDir.path))
    #expect(try HostTransport.querySnapshot(.status, paths: paths) == nil)
    #expect(model.pendingRecoveries.isEmpty)
    #expect(model.interruptedAlert == nil)
    #expect(model.panelVisible == false)
    #expect(model.canStart == true)
    #expect(model.errorMessage == nil)
}

// MARK: - 3. Directory Scan Recovers Orphans & Skips Locked Directories

@Test @MainActor
func directoryScanRecoversOrphansAndSkipsLockedActiveDirectories() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-scan-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    // 1. Orphan unlocked directory with audio
    let (orphanDir, _) = try makeRecoveryDirectory(in: outDir, sessionID: "orphan-audio", frames: 4_800)
    // 2. Orphan unlocked 0-frame empty directory
    let (emptyOrphanDir, _) = try makeRecoveryDirectory(in: outDir, sessionID: "orphan-empty", frames: 0)
    // 3. Actively locked directory
    let lockedDir = outDir.appendingPathComponent(".meetingtape-locked-active.recovery")
    try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
    let liveStore = try RecoveryStore(directory: lockedDir, keepRaw: false,
                                      snapshot: SessionSnapshot(sessionID: "locked-active", recoveryPath: lockedDir.path))

    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: { args in
            if args.first == "recover" {
                let rest = Array(args.dropFirst()).filter { $0 != "--json" }
                return try RecordingRecovery.recover(directory: rest[0], outputDirectory: rest[2])
            }
            return nil
        }
    )

    await model.scanPendingRecoveries()
    await model.waitForRecoveriesToSettle()

    #expect(model.records.contains { $0.snapshot.sessionID == "orphan-audio" })
    #expect(!FileManager.default.fileExists(atPath: orphanDir.path))
    #expect(!FileManager.default.fileExists(atPath: emptyOrphanDir.path))
    #expect(FileManager.default.fileExists(atPath: lockedDir.path))
    #expect(model.pendingRecoveries.isEmpty)
    withExtendedLifetime(liveStore) {}
}

// MARK: - 4. Active Session Unexpectedly Interrupted (active -> .failed)

@Test(arguments: [true, false]) @MainActor
func activeSessionInterruptionAlertsImmediatelyAndUnlocksStart(hasAudio: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-interrupt-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    let sessionID = "live-crashed-\(hasAudio ? "audio" : "empty")"
    let (recDir, failedSnap) = try makeRecoveryDirectory(
        in: outDir,
        sessionID: sessionID,
        frames: hasAudio ? 4_800 : 0,
        failureReason: "Audio device unplugged for 30s"
    )

    var activeSnap = failedSnap
    activeSnap.state = .recording
    activeSnap.failureReason = nil

    let captions = LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions")))
    let harness = GatedCommandHarness(status: failedSnap, gateRecover: hasAudio)
    let model = AppModel(
        liveCaptions: captions,
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harness.run
    )

    // Seed active live session
    model.snapshot = activeSnap
    model.activeTitle = "重要客户评审"
    captions.observe(activeSnap, fromStart: true)
    #expect(model.active == true)
    #expect(model.canStart == false)

    // Poll detects active -> .failed!
    await model.poll()

    // Immediately unlocked & prominently alerted!
    #expect(model.snapshot == nil)
    #expect(model.active == false)
    #expect(model.canStart == true)
    #expect(model.primaryRecordAction == .start)
    #expect(model.panelVisible == true)
    #expect(model.panelExpanded == true)
    let alert = try #require(model.interruptedAlert)
    #expect(alert.sessionID == sessionID)
    #expect(alert.title == "重要客户评审")
    #expect(alert.hasCommittedAudio == hasAudio)
    #expect(alert.reason.contains("Audio device unplugged"))

    if hasAudio {
        #expect(model.pendingRecoveries.count == 1)
        #expect(model.pendingRecoveries.first?.title == "重要客户评审")
        await harness.releaseRecover()
        await model.waitForRecoveriesToSettle()
        #expect(model.records.first?.snapshot.sessionID == sessionID)
        #expect(model.records.first?.title == "重要客户评审")
    } else {
        #expect(!FileManager.default.fileExists(atPath: recDir.path))
        #expect(model.pendingRecoveries.isEmpty)
    }

    // Dismissing alert closes panel cleanly
    model.dismissInterruptedAlert()
    #expect(model.interruptedAlert == nil)
    #expect(model.panelVisible == false)
}

// MARK: - 5. Read-Only Output Failure Retains Materials, Supports Retry & Dismiss Without Deletion

@Test @MainActor
func readOnlyOutputFailureRetainsRecoveryMaterialsAndAllowsRetryAndDismiss() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-ro-\(UUID().uuidString)")
    let recParent = root.appendingPathComponent("source")
    let outDir = root.appendingPathComponent("readonly-out")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: recParent, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        _ = chmod(outDir.path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")
    defaults.set([recParent.path, outDir.path], forKey: "recordingDirectories")

    let (recDir1, _) = try makeRecoveryDirectory(in: recParent, sessionID: "ro-retry-session", frames: 4_800)
    let (recDir2, _) = try makeRecoveryDirectory(in: recParent, sessionID: "ro-dismiss-session", frames: 4_800)
    let originalManifest1 = try Data(contentsOf: recDir1.appendingPathComponent("manifest.json"))
    let originalAudio1 = try Data(contentsOf: recDir1.appendingPathComponent("audio.caf"))

    // Make output directory read-only
    #expect(chmod(outDir.path, 0o555) == 0)

    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: { args in
            if args.first == "recover" {
                let rest = Array(args.dropFirst()).filter { $0 != "--json" }
                return try RecordingRecovery.recover(directory: rest[0], outputDirectory: rest[2])
            }
            return nil
        }
    )

    await model.poll()
    await model.scanPendingRecoveries()
    await model.waitForRecoveriesToSettle()

    // Both failed cleanly without blocking start or updates, and materials are 100% intact
    #expect(model.pendingRecoveries.count == 2)
    #expect(model.pendingRecoveries.allSatisfy { if case .failed = $0.status { return true } else { return false } })
    #expect(model.canStart == true)
    #expect(model.primaryRecordAction == .start)
    #expect(model.hasActiveRecovery == false)
    #expect(try Data(contentsOf: recDir1.appendingPathComponent("manifest.json")) == originalManifest1)
    #expect(try Data(contentsOf: recDir1.appendingPathComponent("audio.caf")) == originalAudio1)
    #expect(FileManager.default.fileExists(atPath: recDir2.path))

    // Dismiss item 2 ("忽略"): removed from list, files preserved on disk, re-scan ignores it
    let item2 = try #require(model.pendingRecoveries.first { $0.sessionID == "ro-dismiss-session" })
    model.dismissRecovery(item2.id)
    #expect(FileManager.default.fileExists(atPath: recDir2.path))
    #expect(model.latestIgnoredRecoveryPath == item2.recoveryPath)
    await model.scanPendingRecoveries()
    #expect(!model.pendingRecoveries.contains { $0.sessionID == "ro-dismiss-session" })

    // Restore write permissions and retry item 1 -> succeeds!
    #expect(chmod(outDir.path, 0o700) == 0)
    let item1 = try #require(model.pendingRecoveries.first { $0.sessionID == "ro-retry-session" })
    model.retryRecovery(item1.id)
    await model.waitForRecoveriesToSettle()
    #expect(model.pendingRecoveries.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: recDir1.path))
    #expect(model.records.contains { $0.snapshot.sessionID == "ro-retry-session" })
}

// MARK: - 6. PrimaryRecordAction Single Source of Truth & WindowSyncState Consistency

@Test @MainActor
func primaryRecordActionAndWindowSyncStateStayConsistentAcrossAllStates() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-ssot-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults
    )

    // 1. Idle
    #expect(model.primaryRecordAction == .start)
    #expect(model.canStart == true)
    var sync = WindowSyncState.capture(from: model)
    #expect(sync.recordMenuTitle == "开始录音")
    #expect(sync.recordMenuEnabled == true)

    // 2. Starting operation -> busy
    model.operation = "正在准备录音"
    #expect(model.primaryRecordAction == .busy(label: "正在准备录音"))
    #expect(model.canStart == false)
    sync = WindowSyncState.capture(from: model)
    #expect(sync.recordMenuTitle == "正在准备录音")
    #expect(sync.recordMenuEnabled == false)

    // 3. Active recording -> showPanel
    model.operation = nil
    var live = SessionSnapshot(sessionID: "live-1", recoveryPath: root.path)
    live.state = .recording
    live.elapsedSeconds = 65.2
    model.snapshot = live
    #expect(model.primaryRecordAction == .showPanel(elapsed: 65.2))
    #expect(model.canStart == false)
    sync = WindowSyncState.capture(from: model)
    #expect(sync.recordMenuTitle == "停止录音")
    #expect(sync.recordMenuEnabled == true)
    #expect(sync.statusTitle == " 01:05")

    // 4. Finalizing -> busy
    live.state = .finalizing
    model.snapshot = live
    #expect(model.primaryRecordAction == .busy(label: "正在保存录音"))
    sync = WindowSyncState.capture(from: model)
    #expect(sync.recordMenuTitle == "正在保存录音")
    #expect(sync.recordMenuEnabled == false)

    // 5. Installing update -> busy (fixes LibraryView omission)
    model.snapshot = nil
    model.installingUpdate = true
    #expect(model.primaryRecordAction == .busy(label: "正在安装更新"))
    #expect(model.canStart == false)
    sync = WindowSyncState.capture(from: model)
    #expect(sync.recordMenuTitle == "正在安装更新")
    #expect(sync.recordMenuEnabled == false)
}

// MARK: - 7. Update Busy & Flush Guardrails During In-Flight Background Recovery

@Test @MainActor
func flushAwaitsInFlightBackgroundRecoveryAndUpdateBusyTracksRecovery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-flush-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    let (_, failedSnap) = try makeRecoveryDirectory(in: outDir, sessionID: "flush-guard-session", frames: 4_800)
    let files = LibraryFiles(directory: root.appendingPathComponent("library"))
    let transcription = TranscriptionModel(
        storeRoot: root.appendingPathComponent("transcription"),
        checkCredentials: { false }
    )
    await transcription.refresh()

    let harness = GatedCommandHarness(status: failedSnap, gateRecover: true)
    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: files,
        defaults: defaults,
        transcription: transcription,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harness.run
    )
    var busyTransitions: [Bool] = []
    model.onUpdateBusyChange = { [unowned model] in busyTransitions.append(model.updateBusy) }

    await model.poll()
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while await harness.recoverCalls.isEmpty, clock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.updateBusy == true)
    #expect(model.isRecoveringInBackground == true)

    // Start flush() while recovery is mid-flight: flush MUST wait until recovery finishes & saves library.json!
    let flushTask = Task { await model.flush() }
    try await Task.sleep(for: .milliseconds(50))
    #expect(model.records.isEmpty) // Still waiting for in-flight recovery

    await harness.releaseRecover()
    let saved = await flushTask.value
    #expect(saved == true)
    #expect(model.pendingRecoveries.isEmpty)
    #expect(model.updateBusy == false)
    #expect(busyTransitions.last == false)
    let persisted = try await files.load()
    #expect(persisted.contains { $0.snapshot.sessionID == "flush-guard-session" })
}

// MARK: - 8. Yield-During-Active-Recording Policy

@Test @MainActor
func yieldPolicyDefersQueuedRecoveryWhileRecordingAndResumesWhenStopped() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-yield-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    let (_, _) = try makeRecoveryDirectory(in: outDir, sessionID: "yield-orphan", frames: 4_800)
    let harness = GatedCommandHarness(status: nil, gateRecover: false)
    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        recoveryConcurrencyPolicy: .yieldDuringActiveRecording,
        runRecordingCommand: harness.run
    )

    var live = SessionSnapshot(sessionID: "active-meeting", recoveryPath: outDir.appendingPathComponent(".meetingtape-active.recovery").path)
    live.state = .recording
    model.snapshot = live

    await model.scanPendingRecoveries()
    #expect(model.pendingRecoveries.count == 1)
    #expect(model.pendingRecoveries.first?.status == .waitingForRecordingToFinish)
    #expect(await harness.recoverCalls.isEmpty)

    // Recording finishes -> poll() sees idle -> immediately resumes recovery!
    await model.poll()
    await model.waitForRecoveriesToSettle()
    #expect(await harness.recoverCalls.count == 1)
    #expect(model.pendingRecoveries.isEmpty)
    #expect(model.records.contains { $0.snapshot.sessionID == "yield-orphan" })
}


// MARK: - 9. Legacy 0.4.4 Preference Migration (retainedRecoveryPath & dismissedFailedSession)

@Test @MainActor
func legacyRetainedPathAndDismissedSessionAreMigratedAndNeverAutoRecoveredOrCleaned() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-legacy-mig-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let (retainedDir, retainedSnap) = try makeRecoveryDirectory(in: outDir, sessionID: "legacy-retained-audio", frames: 4_800)
    let (dismissedEmptyDir, dismissedEmptySnap) = try makeRecoveryDirectory(in: outDir, sessionID: "legacy-dismissed-empty", frames: 0)

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")
    // Simulate 0.4.4 saved keys (including trailing slash to exercise standardization)
    defaults.set(retainedDir.path + "/", forKey: "retainedRecoveryPath")
    defaults.set(dismissedEmptySnap.sessionID, forKey: "dismissedFailedSession")

    let harness = GatedCommandHarness(status: dismissedEmptySnap, gateRecover: false)
    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harness.run
    )

    // Immediately after init (before poll or scan): retainedRecoveryPath must be migrated into ignoredRecoveryPaths
    let standardizedRetained = retainedDir.standardizedFileURL.resolvingSymlinksInPath().path
    #expect((defaults.stringArray(forKey: "ignoredRecoveryPaths") ?? []).contains(standardizedRetained))
    #expect((defaults.stringArray(forKey: "ignoredRecoverySessionIDs") ?? []).contains(dismissedEmptySnap.sessionID))
    #expect(model.latestIgnoredRecoveryPath == standardizedRetained)

    // 1. status poll with dismissedFailedSession (0-frame empty dir): must NOT auto-clean or auto-recover
    await model.poll()
    // 2. status poll with retainedRecoveryPath (non-empty dir): must NOT auto-recover
    await harness.setStatus(retainedSnap)
    await model.poll()
    // 3. directory discovery scan: must skip BOTH retainedRecoveryPath and dismissedFailedSession
    await model.scanPendingRecoveries()
    await model.waitForRecoveriesToSettle()

    #expect(model.pendingRecoveries.isEmpty)
    #expect(await harness.recoverCalls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: retainedDir.appendingPathComponent("audio.caf").path))
    #expect(FileManager.default.fileExists(atPath: dismissedEmptyDir.appendingPathComponent("manifest.json").path))
}

// MARK: - 10. Concurrent Scan + Poll Deduplication & AttemptID Recovery State Safety

private actor AsyncTestGate {
    private var opened = false
    private var entered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        for waiter in entryWaiters { waiter.resume() }
        entryWaiters.removeAll()
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

@Test @MainActor
func concurrentScanAndPollDeduplicateAndFailureNeverLeavesRecoveringStuck() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-conc-dedup-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let (recDir, failedSnap) = try makeRecoveryDirectory(in: outDir, sessionID: "conc-session", frames: 4_800)

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    let discoverGate = AsyncTestGate()
    let harness = GatedCommandHarness(status: failedSnap, gateRecover: true)
    let attemptCounter = ActorBox(0)
    await harness.setRecoverHandler { args in
        let attempt = await attemptCounter.increment()
        if attempt == 1 {
            throw DesktopFailure(message: "Simulated transient encode failure")
        }
        let rest = Array(args.dropFirst()).filter { $0 != "--json" }
        return try RecordingRecovery.recover(directory: rest[0], outputDirectory: rest[2])
    }

    let transcription = TranscriptionModel(
        storeRoot: root.appendingPathComponent("transcription"),
        checkCredentials: { false }
    )
    await transcription.refresh()
    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        transcription: transcription,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        discoverRecoveries: { directories in
            let entries = RecordingRecovery.discover(in: directories)
            await discoverGate.wait()
            return entries
        },
        runRecordingCommand: harness.run
    )

    // Launch scanPendingRecoveries(), pause it after discover() returns
    let scanTask = Task { await model.scanPendingRecoveries() }
    await discoverGate.waitUntilEntered()

    // While scanPendingRecoveries() is suspended, poll() discovers & enqueues the exact same directory!
    await model.poll()
    #expect(model.pendingRecoveries.count == 1)

    // Wait until attempt 1 is in `.recovering`
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while model.pendingRecoveries.first?.status != .recovering, clock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.pendingRecoveries.first?.status == .recovering)
    #expect(model.pendingRecoveries.first?.activeAttemptID != nil)

    // Release scanPendingRecoveries() while attempt 1 is `.recovering`: MUST NOT duplicate!
    await discoverGate.release()
    await scanTask.value
    #expect(model.pendingRecoveries.count == 1)

    // Let attempt 1 fail: status must cleanly settle to `.failed`, clearing activeAttemptID and updateBusy!
    await harness.releaseRecover()
    await model.waitForRecoveriesToSettle()
    #expect(model.pendingRecoveries.count == 1)
    if case .failed(let msg) = model.pendingRecoveries.first?.status {
        #expect(msg.contains("Simulated transient encode failure"))
    } else {
        Issue.record("Expected failed status, got \(String(describing: model.pendingRecoveries.first?.status))")
    }
    #expect(model.pendingRecoveries.first?.activeAttemptID == nil)
    #expect(model.isRecoveringInBackground == false)
    #expect(model.updateBusy == false)
    #expect(FileManager.default.fileExists(atPath: recDir.path))

    // Retry succeeds with a fresh attemptID
    model.retryRecovery(try #require(model.pendingRecoveries.first?.id))
    await model.waitForRecoveriesToSettle()
    #expect(model.pendingRecoveries.isEmpty)
    #expect(model.records.contains { $0.snapshot.sessionID == "conc-session" })
    #expect(model.updateBusy == false)
}

private actor ActorBox {
    private var value: Int
    init(_ value: Int) { self.value = value }
    func increment() -> Int { value += 1; return value }
}

// MARK: - 11. Live Failure With Held Lock Alerts Immediately & Restart/Dismiss Never Resurrects Alert

@Test @MainActor
func liveSessionLockedFailureAlertsImmediatelyAndNewRecordingOrDismissNeverResurrectsAlert() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-alert-race-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    // Part A: Live session fails while writer.lock is still held
    let lockedDir = outDir.appendingPathComponent(".meetingtape-locked-live.recovery", isDirectory: true)
    try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
    var lockedSnap = SessionSnapshot(sessionID: "locked-live", recoveryPath: lockedDir.path)
    lockedSnap.state = .recording
    var liveStore: RecoveryStore? = try RecoveryStore(directory: lockedDir, keepRaw: false, snapshot: lockedSnap)
    try liveStore?.append(stereo: Array(repeating: 0.15, count: 9_600), rawMicrophone: nil, at: 0)
    lockedSnap.elapsedSeconds = 0.1
    try liveStore?.checkpoint(lockedSnap)

    var failedLockedSnap = lockedSnap
    failedLockedSnap.state = .failed
    failedLockedSnap.failureReason = "Host process crashed"

    let harnessA = GatedCommandHarness(status: failedLockedSnap, gateRecover: true)
    let modelA = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsA"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryA")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harnessA.run
    )
    modelA.snapshot = lockedSnap
    modelA.activeTitle = "锁未释放会议"

    await modelA.poll()
    #expect(modelA.snapshot == nil)
    #expect(modelA.canStart == true)
    let immediateAlert = try #require(modelA.interruptedAlert)
    #expect(immediateAlert.sessionID == "locked-live")
    #expect(immediateAlert.title == "锁未释放会议")
    #expect(immediateAlert.disposition == .checking)
    #expect(modelA.panelExpanded == true)
    #expect(modelA.pendingRecoveries.isEmpty)

    // Release writer.lock and poll again -> alert smoothly updates to `.hasCommittedAudio` and recovery enqueues
    liveStore = nil
    await modelA.poll()
    #expect(modelA.interruptedAlert?.disposition == .hasCommittedAudio)
    #expect(modelA.interruptedAlert?.hasCommittedAudio == true)
    #expect(modelA.pendingRecoveries.count == 1)
    await harnessA.releaseRecover()
    await modelA.waitForRecoveriesToSettle()
    #expect(modelA.records.contains { $0.snapshot.sessionID == "locked-live" && $0.title == "锁未释放会议" })

    // Part B: While inspect is in flight, user starts a new recording -> old alert must NEVER reappear or expand panel
    let (recDirB, failedSnapB) = try makeRecoveryDirectory(in: outDir, sessionID: "stale-alert-session", frames: 4_800)
    var activeSnapB = failedSnapB
    activeSnapB.state = .recording
    activeSnapB.failureReason = nil

    let inspectGate = AsyncTestGate()
    let harnessB = GatedCommandHarness(status: failedSnapB, gateRecover: false)
    let modelB = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsB"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryB")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        inspectRecovery: { path, _ in
            await inspectGate.wait()
            return Result { try RecordingRecovery.inspect(directory: path) }
        },
        runRecordingCommand: harnessB.run
    )
    modelB.snapshot = activeSnapB
    modelB.activeTitle = "旧会议"

    let pollTask = Task { await modelB.poll() }
    await inspectGate.waitUntilEntered()
    // Alert was created synchronously before inspect finished
    #expect(modelB.interruptedAlert?.sessionID == "stale-alert-session")
    #expect(modelB.panelExpanded == true)

    // Simulate user starting a new recording (or dismissing alert) before async inspect returns
    var replacementSnap = SessionSnapshot(sessionID: "new-recording-s2", recoveryPath: outDir.appendingPathComponent(".meetingtape-s2.recovery").path)
    replacementSnap.state = .recording
    modelB.dismissInterruptedAlert()
    modelB.panelExpanded = false
    modelB.snapshot = replacementSnap

    await inspectGate.release()
    await pollTask.value
    await modelB.waitForRecoveriesToSettle()

    // Old alert MUST NOT be resurrected, panel MUST stay collapsed, yet old audio was still recovered!
    #expect(modelB.interruptedAlert == nil)
    #expect(modelB.panelExpanded == false)
    #expect(modelB.snapshot?.sessionID == "new-recording-s2")
    #expect(modelB.records.contains { $0.snapshot.sessionID == "stale-alert-session" })
    #expect(!FileManager.default.fileExists(atPath: recDirB.path))
}

// MARK: - 12. Empty Cleanup Refusal Preserves Title, Accurate Retained Copy & Observable/Retryable Cache Clear

@Test @MainActor
func emptyCleanupRefusalPreservesTitleReportsRetainedAndCacheClearRetries() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-empty-feedback-\(UUID().uuidString)")
    let roOutDir = root.appendingPathComponent("ro-recordings")
    let writableOutDir = root.appendingPathComponent("rw-recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: roOutDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: writableOutDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer {
        _ = chmod(roOutDir.path, 0o700)
        _ = chmod(stateDir.path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(roOutDir.path, forKey: "outputDirectory")

    // Part A: Read-only parent prevents cleanup -> title preserved, materials intact, copy NEVER claims "已自动清理"
    let (roRecDir, roFailedSnap) = try makeRecoveryDirectory(in: roOutDir, sessionID: "ro-empty-live", frames: 0, failureReason: "Device dropped")
    var roActiveSnap = roFailedSnap
    roActiveSnap.state = .recording
    roActiveSnap.failureReason = nil

    #expect(chmod(roOutDir.path, 0o500) == 0)

    let harnessA = GatedCommandHarness(status: roFailedSnap, gateRecover: false)
    let modelA = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsA"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryA")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harnessA.run
    )
    modelA.snapshot = roActiveSnap
    modelA.activeTitle = "客户复盘"

    await modelA.poll()

    let alert = try #require(modelA.interruptedAlert)
    #expect(alert.disposition == .emptyRetained)
    #expect(alert.hasCommittedAudio == false)
    #expect(!alert.panelEmptyMessage.contains("已自动清理"))
    #expect(alert.panelEmptyMessage.contains("仍保留"))
    let banner = alert.bannerDetail(pending: nil, recovered: false)
    #expect(!banner.contains("已自动清理"))
    #expect(banner.contains("仍保留"))

    // Title must NOT be cleared when cleanup failed/refused, and all files must remain intact
    let savedTitles = defaults.dictionary(forKey: "pendingSessionTitles") as? [String: String]
    #expect(savedTitles?["ro-empty-live"] == "客户复盘")
    #expect(FileManager.default.fileExists(atPath: roRecDir.appendingPathComponent("audio.caf").path))
    #expect(FileManager.default.fileExists(atPath: roRecDir.appendingPathComponent("manifest.json").path))
    #expect(chmod(roOutDir.path, 0o700) == 0)

    // Part B: Cache-clear error is observable and retries cleanly on next poll once stateDir is writable
    let (rwRecDir, rwFailedSnap) = try makeRecoveryDirectory(in: writableOutDir, sessionID: "cache-retry-empty", frames: 0)
    let paths = try HostPaths(environment: ["MEETINGTAPE_STATE_DIR": stateDir.path])
    try SessionCache.store(rwFailedSnap, paths: paths)
    #expect(chmod(stateDir.path, 0o500) == 0)

    defaults.set(writableOutDir.path, forKey: "outputDirectory")
    let harnessB = GatedCommandHarness(status: rwFailedSnap, gateRecover: false)
    let modelB = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsB"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryB")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harnessB.run
    )

    await modelB.poll()
    #expect(!FileManager.default.fileExists(atPath: rwRecDir.path))
    #expect(modelB.errorMessage?.contains("无法清除上次失败会话缓存") == true)
    #expect(FileManager.default.fileExists(atPath: stateDir.appendingPathComponent("last-session.json").path))

    // Restore stateDir permissions and poll again -> cache clear retry succeeds and clears errorMessage
    #expect(chmod(stateDir.path, 0o700) == 0)
    await modelB.poll()
    #expect(!FileManager.default.fileExists(atPath: stateDir.appendingPathComponent("last-session.json").path))
    #expect(modelB.errorMessage == nil)
}

// MARK: - 13. Background Recovery Waits for LiveCaptionModel Tail Finish Before Deleting Recovery Dir

private actor TailFinishingCaptionSession: LiveCaptionRunning {
    let sessionID: String
    let audioFilePath: String
    let finishGate = AsyncTestGate()
    private let stopGate = AsyncTestGate()
    private(set) var started = false
    private(set) var finishCalled = false
    private(set) var sawAudioAtTailEnd = false

    init(sessionID: String, audioFilePath: String) {
        self.sessionID = sessionID
        self.audioFilePath = audioFilePath
    }

    func finish(_ value: SessionSnapshot) async {
        finishCalled = true
        await stopGate.release()
    }

    func cancel() async {
        await stopGate.release()
        await finishGate.release()
    }

    func run(update: @escaping @Sendable (LiveCaptionArchive) async -> Void) async -> LiveCaptionArchive {
        started = true
        await stopGate.wait()
        await finishGate.wait()
        sawAudioAtTailEnd = FileManager.default.fileExists(atPath: audioFilePath)
        var archive = LiveCaptionArchive(sessionID: sessionID)
        archive.complete = true
        await update(archive)
        return archive
    }
}

@Test @MainActor
func backgroundRecoveryWaitsForLiveCaptionTailFinishBeforeEncoding() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-caption-tail-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let (recDir, failedSnap) = try makeRecoveryDirectory(in: outDir, sessionID: "tail-caption-session", frames: 4_800)
    var activeSnap = failedSnap
    activeSnap.state = .recording
    activeSnap.failureReason = nil

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    let captionSession = TailFinishingCaptionSession(
        sessionID: "tail-caption-session",
        audioFilePath: recDir.appendingPathComponent("audio.caf").path
    )
    let captions = LiveCaptionModel(
        enabled: true,
        store: LiveCaptionStore(directory: root.appendingPathComponent("captions")),
        makeSession: { _, _, _, _ in captionSession }
    )
    let harness = GatedCommandHarness(status: failedSnap, gateRecover: false)
    let model = AppModel(
        liveCaptions: captions,
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harness.run
    )

    model.snapshot = activeSnap
    captions.observe(activeSnap, fromStart: true)
    let clock = ContinuousClock()
    let startDeadline = clock.now + .seconds(2)
    while !(await captionSession.started), clock.now < startDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await captionSession.started == true)

    // Poll sees active -> .failed; caption session enters finish() while holding finishGate
    await model.poll()
    let finishDeadline = clock.now + .seconds(2)
    while !(await captionSession.finishCalled), clock.now < finishDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.pendingRecoveries.count == 1)
    #expect(model.pendingRecoveries.first?.status == .queued)

    // Background recovery MUST wait while liveCaptions still has an active finishing job for this session!
    try await Task.sleep(for: .milliseconds(80))
    #expect(await harness.recoverCalls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: recDir.appendingPathComponent("audio.caf").path))

    // Release caption tail finish -> caption reads audio.caf intact, then recovery automatically runs & completes!
    await captionSession.finishGate.release()
    await model.waitForRecoveriesToSettle()

    #expect(await captionSession.sawAudioAtTailEnd == true)
    #expect(await harness.recoverCalls.count == 1)
    #expect(model.pendingRecoveries.isEmpty)
    #expect(model.records.contains { $0.snapshot.sessionID == "tail-caption-session" })
}

// MARK: - 14. Normal Exit flush() Waits for In-Flight Recovery Before minutes.prepareForExit

@Test @MainActor
func normalExitFlushRegistersAutomaticMinutesBeforePrepareForExit() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-flush-minutes-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    let (_, failedSnap) = try makeRecoveryDirectory(in: outDir, sessionID: sessionID, frames: 4_800)

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    let harness = GatedCommandHarness(status: failedSnap, gateRecover: true)
    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harness.run
    )

    var recordedEvents: [(sessionID: String, acceptingAutomatic: Bool)] = []
    model.minutes.onRecordingCompleted = { id, accepting in
        recordedEvents.append((id, accepting))
    }

    await model.poll()
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while await harness.recoverCalls.isEmpty, clock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.isRecoveringInBackground == true)

    // Trigger normal exit flush() while recovery is mid-flight
    let flushTask = Task { await model.flush(preserveTranslations: false) }
    try await Task.sleep(for: .milliseconds(50))
    // minutes must STILL be accepting automatic registrations until in-flight recovery settles!
    #expect(model.minutes.acceptingAutomatic == true)

    await harness.releaseRecover()
    let saved = await flushTask.value
    #expect(saved == true)
    #expect(recordedEvents.count == 1)
    #expect(recordedEvents.first?.sessionID == sessionID)
    #expect(recordedEvents.first?.acceptingAutomatic == true)
    // After flush completes, minutes.prepareForExit / finish has closed automatic acceptance
    #expect(model.minutes.acceptingAutomatic == false)
    #expect(model.records.contains { $0.snapshot.sessionID == sessionID })
}


// MARK: - 15. Leaf Symlink in Failed Snapshot Never Cleans or Recovers Target

@Test @MainActor
func failedSnapshotWithLeafSymlinkNeverCleansOrRecoversTarget() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-desktop-symlink-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let outsideDir = root.appendingPathComponent("outside")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let (outsideEmpty, _) = try makeRecoveryDirectory(in: outsideDir, sessionID: "outside-empty-target", frames: 0)
    let (outsideAudio, _) = try makeRecoveryDirectory(in: outsideDir, sessionID: "outside-audio-target", frames: 4_800)

    let symEmpty = outDir.appendingPathComponent(".meetingtape-sym-empty.recovery")
    let symAudio = outDir.appendingPathComponent(".meetingtape-sym-audio.recovery")
    try FileManager.default.createSymbolicLink(at: symEmpty, withDestinationURL: outsideEmpty)
    try FileManager.default.createSymbolicLink(at: symAudio, withDestinationURL: outsideAudio)

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    // Case A: Failed snapshot points to leaf symlink of an EMPTY outside recovery directory
    var symEmptySnap = SessionSnapshot(sessionID: "sym-empty-session", recoveryPath: symEmpty.path)
    symEmptySnap.state = .failed
    symEmptySnap.failureReason = "Simulated failure with symlink"

    let harnessA = GatedCommandHarness(status: symEmptySnap, gateRecover: false)
    let modelA = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsA"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryA")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harnessA.run
    )

    await modelA.poll()
    await modelA.waitForRecoveriesToSettle()

    // Outside empty directory must remain completely intact (NOT cleaned!)
    #expect(FileManager.default.fileExists(atPath: outsideEmpty.appendingPathComponent("audio.caf").path))
    #expect(FileManager.default.fileExists(atPath: outsideEmpty.appendingPathComponent("manifest.json").path))
    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: symEmpty.path)) != nil)
    // Pending entry must retain the leaf symlink path (not resolved target) and fail without auto-recovery
    let pendingEmpty = try #require(modelA.pendingRecoveries.first)
    #expect(pendingEmpty.recoveryPath.hasSuffix("/.meetingtape-sym-empty.recovery"))
    if case .failed = pendingEmpty.status {
        // expected
    } else {
        Issue.record("Expected symlink empty recovery to stay failed, got \(pendingEmpty.status)")
    }
    let rememberedDirs = defaults.stringArray(forKey: "recordingDirectories") ?? []
    #expect(!rememberedDirs.contains(where: { $0.contains("/outside") }))

    // Case B: Failed snapshot points to leaf symlink of a NON-EMPTY outside recovery directory
    var symAudioSnap = SessionSnapshot(sessionID: "sym-audio-session", recoveryPath: symAudio.path)
    symAudioSnap.state = .failed
    symAudioSnap.committedSeconds = 0.1
    symAudioSnap.failureReason = "Simulated audio failure with symlink"

    let harnessB = GatedCommandHarness(status: symAudioSnap, gateRecover: false)
    let modelB = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsB"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryB")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harnessB.run
    )

    await modelB.poll()
    let pendingAudio = try #require(modelB.pendingRecoveries.first)
    #expect(pendingAudio.recoveryPath.hasSuffix("/.meetingtape-sym-audio.recovery"))
    if case .failed = pendingAudio.status {
        // expected
    } else {
        Issue.record("Expected symlink audio recovery to fail inspect, got \(pendingAudio.status)")
    }
    #expect(await harnessB.recoverCalls.isEmpty)

    // Even an explicit manual retry must be rejected by RecoveryStore.init(recovering:)
    modelB.retryRecovery(pendingAudio.id)
    await modelB.waitForRecoveriesToSettle()

    #expect(await harnessB.recoverCalls.count == 1)
    #expect(modelB.records.isEmpty)
    if case .failed = modelB.pendingRecoveries.first?.status {
        // expected
    } else {
        Issue.record("Expected retry on leaf symlink to fail, got \(String(describing: modelB.pendingRecoveries.first?.status))")
    }
    #expect(FileManager.default.fileExists(atPath: outsideAudio.appendingPathComponent("audio.caf").path))
    #expect(FileManager.default.fileExists(atPath: outsideAudio.appendingPathComponent("manifest.json").path))
    let outFiles = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
    #expect(!outFiles.contains(where: { $0.hasSuffix(".m4a") }))
}

// MARK: - 16. interruptedAlert Never Gets Stuck in .checking When Scan Enqueues or Poll Sees Completion

@Test @MainActor
func interruptedAlertAdvancesOutOfCheckingWhenScanEnqueuesOrPollSeesCompletion() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-alert-checking-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    // Part A: Active session fails while locked -> alert is .checking -> lock releases -> scanPendingRecoveries beats poll()
    let scanDir = outDir.appendingPathComponent(".meetingtape-scan-beats-poll.recovery", isDirectory: true)
    try FileManager.default.createDirectory(at: scanDir, withIntermediateDirectories: true)
    var activeSnapA = SessionSnapshot(sessionID: "scan-beats-poll", recoveryPath: scanDir.path)
    activeSnapA.state = .recording
    var liveStoreA: RecoveryStore? = try RecoveryStore(directory: scanDir, keepRaw: false, snapshot: activeSnapA)
    try liveStoreA?.append(stereo: Array(repeating: 0.15, count: 9_600), rawMicrophone: nil, at: 0)
    activeSnapA.elapsedSeconds = 0.1
    try liveStoreA?.checkpoint(activeSnapA)

    var failedSnapA = activeSnapA
    failedSnapA.state = .failed
    failedSnapA.failureReason = "Host exited unexpectedly"

    let harnessA = GatedCommandHarness(status: failedSnapA, gateRecover: true)
    let modelA = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsA"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryA")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harnessA.run
    )
    modelA.snapshot = activeSnapA
    modelA.activeTitle = "扫描抢先会议"

    await modelA.poll()
    #expect(modelA.interruptedAlert?.disposition == .checking)
    #expect(modelA.pendingRecoveries.isEmpty)

    // Release writer.lock and let scanPendingRecoveries() enqueue BEFORE poll() runs again
    liveStoreA = nil
    await modelA.scanPendingRecoveries()

    #expect(modelA.pendingRecoveries.count == 1)
    let alertWhileRecovering = try #require(modelA.interruptedAlert)
    #expect(alertWhileRecovering.disposition == .hasCommittedAudio)
    #expect(alertWhileRecovering.hasCommittedAudio == true)
    let midBanner = alertWhileRecovering.bannerDetail(pending: modelA.pendingRecoveries.first, recovered: false)
    #expect(!midBanner.contains("正在检查"))
    #expect(midBanner.contains("后台自动恢复"))

    await harnessA.releaseRecover()
    await modelA.waitForRecoveriesToSettle()

    #expect(modelA.records.contains { $0.snapshot.sessionID == "scan-beats-poll" })
    let alertAfterRecover = try #require(modelA.interruptedAlert)
    #expect(alertAfterRecover.disposition == .hasCommittedAudio)
    let doneBanner = alertAfterRecover.bannerDetail(pending: nil, recovered: true)
    #expect(doneBanner.contains("已自动恢复到资料库"))

    // Part B: Active session fails while locked -> alert is .checking -> external CLI recovers -> poll() sees .completed
    let extDir = outDir.appendingPathComponent(".meetingtape-ext-complete.recovery", isDirectory: true)
    try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
    var activeSnapB = SessionSnapshot(sessionID: "ext-complete", recoveryPath: extDir.path)
    activeSnapB.state = .recording
    var liveStoreB: RecoveryStore? = try RecoveryStore(directory: extDir, keepRaw: false, snapshot: activeSnapB)
    try liveStoreB?.append(stereo: Array(repeating: 0.15, count: 9_600), rawMicrophone: nil, at: 0)
    activeSnapB.elapsedSeconds = 0.1
    try liveStoreB?.checkpoint(activeSnapB)

    var failedSnapB = activeSnapB
    failedSnapB.state = .failed
    failedSnapB.failureReason = "Host restarted"

    let harnessB = GatedCommandHarness(status: failedSnapB, gateRecover: false)
    let modelB = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsB"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryB")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harnessB.run
    )
    modelB.snapshot = activeSnapB
    modelB.activeTitle = "外部恢复会议"

    await modelB.poll()
    #expect(modelB.interruptedAlert?.disposition == .checking)

    // External CLI finishes recovery and updates status to .completed
    liveStoreB = nil
    let completedSnap = try RecordingRecovery.recover(directory: extDir.path, outputDirectory: outDir.path)
    await harnessB.setStatus(completedSnap)

    await modelB.poll()
    #expect(modelB.records.contains { $0.snapshot.sessionID == "ext-complete" })
    #expect(modelB.interruptedAlert?.disposition == .hasCommittedAudio)
    #expect(modelB.interruptedAlert?.bannerDetail(pending: nil, recovered: true).contains("已自动恢复到资料库") == true)
}

// MARK: - 17. acceptRecovered Still Triggers Minutes & Transcription When refreshLibrary Prepopulates Record

@Test @MainActor
func acceptRecoveredTriggersMinutesAndTranscriptionEvenWhenRefreshLibraryPrepopulatesRecord() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-refresh-race-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDir = root.appendingPathComponent("state")
    let transcriptionDir = root.appendingPathComponent("transcription")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: transcriptionDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID().uuidString.lowercased()
    let (_, failedSnap) = try makeRecoveryDirectory(in: outDir, sessionID: sessionID, frames: 4_800)

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    let postEncodeGate = AsyncTestGate()
    let harness = GatedCommandHarness(status: failedSnap, gateRecover: false)
    await harness.setRecoverHandler { arguments in
        let rest = Array(arguments.dropFirst()).filter { $0 != "--json" }
        // Run real recovery so .m4a + .json are published on disk BEFORE returning to AppModel
        let recovered = try RecordingRecovery.recover(directory: rest[0], outputDirectory: rest[2])
        await postEncodeGate.wait()
        return recovered
    }

    let transcription = TranscriptionModel(storeRoot: transcriptionDir, pollInterval: .seconds(60)) { false }
    let model = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captions"))),
        files: LibraryFiles(directory: root.appendingPathComponent("library")),
        defaults: defaults,
        transcription: transcription,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDir.path],
        runRecordingCommand: harness.run
    )
    defer { model.stopMonitoring() }

    transcription.launch()
    let clock = ContinuousClock()
    let readyDeadline = clock.now + .seconds(2)
    while !transcription.stateLoaded && clock.now < readyDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }

    var minutesEvents: [String] = []
    model.minutes.onRecordingCompleted = { id, _ in
        minutesEvents.append(id)
    }

    // Start recovery via poll(); wait until .m4a + .json are on disk and recover is paused right before returning
    await model.poll()
    await postEncodeGate.waitUntilEntered()

    // Concurrent refreshLibrary() discovers and prepopulates the recovered outputPath into model.records FIRST!
    await model.refreshLibrary()
    #expect(model.records.contains { $0.snapshot.sessionID == sessionID })
    #expect(minutesEvents.isEmpty)

    let refreshesBefore = await transcription.worker.refreshCount

    // Now let recover return to acceptRecovered()
    await postEncodeGate.release()
    await model.waitForRecoveriesToSettle()

    // minutes.recordingCompleted MUST fire exactly once even though records already contained outputPath
    #expect(minutesEvents == [sessionID])
    #expect(model.records.filter { $0.snapshot.sessionID == sessionID }.count == 1)

    // transcription.notifyExternalChange() MUST trigger a debounced refresh
    let refreshDeadline = clock.now + .seconds(2)
    while (await transcription.worker.refreshCount) <= refreshesBefore && clock.now < refreshDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(await transcription.worker.refreshCount > refreshesBefore)

    // Subsequent poll seeing the same session completed must NOT duplicate minutes.recordingCompleted
    if let completedRecord = model.records.first(where: { $0.snapshot.sessionID == sessionID }) {
        await harness.setStatus(completedRecord.snapshot)
        await model.poll()
    }
    #expect(minutesEvents == [sessionID])
}


// MARK: - 18. Checking Alert Reconciles Across Real status == nil (External Recovery, External Delete, Unlocked Dir, Session Switch)

@Test @MainActor
func checkingAlertReconcilesWhenRealStatusReturnsNilOrSwitchesSession() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mt-status-nil-\(UUID().uuidString)")
    let outDir = root.appendingPathComponent("recordings")
    let stateDirA = root.appendingPathComponent("stateA")
    let stateDirB = root.appendingPathComponent("stateB")
    let stateDirC = root.appendingPathComponent("stateC")
    let stateDirD = root.appendingPathComponent("stateD")
    let transcriptionDir = root.appendingPathComponent("transcription")
    for dir in [outDir, stateDirA, stateDirB, stateDirC, stateDirD, transcriptionDir] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    defer { try? FileManager.default.removeItem(at: root) }

    // Seed an existing recording to verify selection / filter / query are never hijacked
    let existingAudio = outDir.appendingPathComponent("meetingtape-existing.m4a")
    try makeDummyAudioFile(at: existingAudio)
    var existingSnap = SessionSnapshot(sessionID: "existing-session", recoveryPath: "")
    existingSnap.state = .completed
    existingSnap.outputPath = existingAudio.path
    existingSnap.startedAt = "2026-01-01T08:00:00Z"
    existingSnap.elapsedSeconds = 1.0
    let existingMeta = outDir.appendingPathComponent("meetingtape-existing.json")
    try JSONEncoder().encode(existingSnap).write(to: existingMeta)

    let suite = root.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(outDir.path, forKey: "outputDirectory")

    // Part A: Real HostTransport.querySnapshot(.status) folds external CLI's .completed cache to nil
    let hostPathsA = try HostPaths(environment: ["MEETINGTAPE_STATE_DIR": stateDirA.path])
    let extSessionID = UUID().uuidString.lowercased()
    let extDir = outDir.appendingPathComponent(".meetingtape-\(extSessionID).recovery", isDirectory: true)
    try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var activeSnapA = SessionSnapshot(sessionID: extSessionID, recoveryPath: extDir.path)
    activeSnapA.state = .recording
    var liveStoreA: RecoveryStore? = try RecoveryStore(directory: extDir, keepRaw: false, snapshot: activeSnapA)
    try liveStoreA?.append(stereo: Array(repeating: 0.15, count: 9_600), rawMicrophone: nil, at: 0)
    activeSnapA.elapsedSeconds = 0.1
    activeSnapA.committedSeconds = 0.1
    try liveStoreA?.checkpoint(activeSnapA)

    var failedSnapA = activeSnapA
    failedSnapA.state = .failed
    failedSnapA.failureReason = "Host exited before lock release"
    try SessionCache.store(failedSnapA, paths: hostPathsA)

    let transcriptionA = TranscriptionModel(storeRoot: transcriptionDir, pollInterval: .seconds(60)) { false }
    let modelA = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsA"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryA")),
        defaults: defaults,
        transcription: transcriptionA,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDirA.path],
        runRecordingCommand: { arguments in
            if arguments.first == "status" {
                return try HostTransport.querySnapshot(.status, paths: hostPathsA)
            }
            return nil
        }
    )
    defer { modelA.stopMonitoring() }

    transcriptionA.launch()
    let clock = ContinuousClock()
    let readyDeadline = clock.now + .seconds(2)
    while !transcriptionA.stateLoaded && clock.now < readyDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }

    await modelA.refreshLibrary()
    modelA.select(existingAudio.path)
    modelA.rename(existingAudio.path, to: "keep-me")
    modelA.toggleStar(existingAudio.path)
    modelA.filter = "starred"
    modelA.query = "keep-me"
    modelA.snapshot = activeSnapA
    modelA.activeTitle = "外部CLI恢复会议"

    var minutesEvents: [String] = []
    modelA.minutes.onRecordingCompleted = { id, _ in
        minutesEvents.append(id)
    }

    // Poll while writer.lock is still held -> alert enters .checking
    await modelA.poll()
    #expect(modelA.snapshot == nil)
    #expect(modelA.interruptedAlert?.disposition == .checking)
    #expect(modelA.pendingRecoveries.isEmpty)

    // Release writer.lock and run real external CLI recovery (writes .m4a + .json, removes .recovery, updates cache to .completed)
    liveStoreA = nil
    let recoveredA = try HostTransport.recover(directory: extDir.path, outputDirectory: outDir.path, paths: hostPathsA)
    #expect(recoveredA.state == .completed)
    #expect(!FileManager.default.fileExists(atPath: extDir.path))
    // Confirm the REAL HostTransport.querySnapshot(.status) folds .completed to nil!
    #expect(try HostTransport.querySnapshot(.status, paths: hostPathsA) == nil)

    let refreshesBefore = await transcriptionA.worker.refreshCount

    // Idle poll receives nil -> must refresh library, discover the record, notify minutes/transcription, and exit .checking
    await modelA.poll()

    let discoveredA = try #require(modelA.records.first { $0.snapshot.sessionID == extSessionID })
    #expect(discoveredA.title == "外部CLI恢复会议")
    let alertA = try #require(modelA.interruptedAlert)
    #expect(alertA.disposition == .hasCommittedAudio)
    #expect(alertA.hasCommittedAudio == true)
    let bannerA = alertA.bannerDetail(pending: nil, recovered: true)
    #expect(!bannerA.contains("正在检查"))
    #expect(bannerA.contains("已自动恢复到资料库"))
    // Non-hijacking invariants
    #expect(modelA.snapshot == nil)
    #expect(modelA.selectedID == existingAudio.path)
    #expect(modelA.filter == "starred")
    #expect(modelA.query == "keep-me")
    #expect(minutesEvents == [extSessionID])

    let refreshDeadline = clock.now + .seconds(2)
    while (await transcriptionA.worker.refreshCount) <= refreshesBefore && clock.now < refreshDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(await transcriptionA.worker.refreshCount > refreshesBefore)

    // Subsequent poll returning nil must not duplicate records or minutes notifications
    await modelA.poll()
    #expect(modelA.records.filter { $0.snapshot.sessionID == extSessionID }.count == 1)
    #expect(minutesEvents == [extSessionID])

    // Part B: Recovery directory externally deleted with NO output while status returns nil -> never stuck in .checking
    let hostPathsB = try HostPaths(environment: ["MEETINGTAPE_STATE_DIR": stateDirB.path])
    let deletedSessionID = UUID().uuidString.lowercased()
    let deletedDir = outDir.appendingPathComponent(".meetingtape-\(deletedSessionID).recovery", isDirectory: true)
    try FileManager.default.createDirectory(at: deletedDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var activeSnapB = SessionSnapshot(sessionID: deletedSessionID, recoveryPath: deletedDir.path)
    activeSnapB.state = .recording
    var liveStoreB: RecoveryStore? = try RecoveryStore(directory: deletedDir, keepRaw: false, snapshot: activeSnapB)
    try liveStoreB?.append(stereo: Array(repeating: 0.15, count: 9_600), rawMicrophone: nil, at: 0)
    activeSnapB.elapsedSeconds = 0.1
    activeSnapB.committedSeconds = 0.1
    try liveStoreB?.checkpoint(activeSnapB)

    var failedSnapB = activeSnapB
    failedSnapB.state = .failed
    failedSnapB.failureReason = "Host terminated"
    try SessionCache.store(failedSnapB, paths: hostPathsB)

    let modelB = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsB"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryB")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDirB.path],
        runRecordingCommand: { arguments in
            if arguments.first == "status" {
                return try HostTransport.querySnapshot(.status, paths: hostPathsB)
            }
            return nil
        }
    )
    modelB.snapshot = activeSnapB
    modelB.activeTitle = "被外部删除目录的会议"

    await modelB.poll()
    #expect(modelB.interruptedAlert?.disposition == .checking)

    // Release lock, delete recovery directory externally with no .m4a/.json produced, clear cache so status == nil
    liveStoreB = nil
    try FileManager.default.removeItem(at: deletedDir)
    try HostTransport.clearFailedCache(sessionID: deletedSessionID, paths: hostPathsB)
    #expect(try HostTransport.querySnapshot(.status, paths: hostPathsB) == nil)

    await modelB.poll()
    #expect(!modelB.records.contains { $0.snapshot.sessionID == deletedSessionID })
    #expect(modelB.pendingRecoveries.isEmpty)
    let alertB = try #require(modelB.interruptedAlert)
    #expect(alertB.disposition == .materialsMissing)
    #expect(alertB.disposition != .checking)
    #expect(!alertB.panelEmptyMessage.contains("正在检查"))
    #expect(!alertB.bannerDetail(pending: nil, recovered: false).contains("正在检查"))
    #expect(!alertB.bannerDetail(pending: nil, recovered: false).contains("仍保留在本地"))

    // Part C: status returns nil while unlocked .recovery STILL exists on disk -> re-inspects, enqueues, and recovers
    let hostPathsC = try HostPaths(environment: ["MEETINGTAPE_STATE_DIR": stateDirC.path])
    let remainingSessionID = UUID().uuidString.lowercased()
    let remainingDir = outDir.appendingPathComponent(".meetingtape-\(remainingSessionID).recovery", isDirectory: true)
    try FileManager.default.createDirectory(at: remainingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var activeSnapC = SessionSnapshot(sessionID: remainingSessionID, recoveryPath: remainingDir.path)
    activeSnapC.state = .recording
    var liveStoreC: RecoveryStore? = try RecoveryStore(directory: remainingDir, keepRaw: false, snapshot: activeSnapC)
    try liveStoreC?.append(stereo: Array(repeating: 0.15, count: 9_600), rawMicrophone: nil, at: 0)
    activeSnapC.elapsedSeconds = 0.1
    activeSnapC.committedSeconds = 0.1
    try liveStoreC?.checkpoint(activeSnapC)

    var failedSnapC = activeSnapC
    failedSnapC.state = .failed
    failedSnapC.failureReason = "Cache cleared externally"
    try SessionCache.store(failedSnapC, paths: hostPathsC)

    let modelC = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsC"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryC")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDirC.path],
        runRecordingCommand: { arguments in
            switch arguments.first {
            case "status":
                return try HostTransport.querySnapshot(.status, paths: hostPathsC)
            case "recover":
                let rest = Array(arguments.dropFirst()).filter { $0 != "--json" }
                return try RecordingRecovery.recover(directory: rest[0], outputDirectory: rest[2])
            default:
                return nil
            }
        }
    )
    modelC.snapshot = activeSnapC
    modelC.activeTitle = "缓存清空但目录仍在会议"

    await modelC.poll()
    #expect(modelC.interruptedAlert?.disposition == .checking)

    // Release lock and clear cache so status == nil, while recovery directory stays on disk
    liveStoreC = nil
    try HostTransport.clearFailedCache(sessionID: remainingSessionID, paths: hostPathsC)
    #expect(try HostTransport.querySnapshot(.status, paths: hostPathsC) == nil)

    await modelC.poll()
    #expect(modelC.interruptedAlert?.disposition == .hasCommittedAudio)
    await modelC.waitForRecoveriesToSettle()
    #expect(modelC.records.contains { $0.snapshot.sessionID == remainingSessionID && $0.title == "缓存清空但目录仍在会议" })
    #expect(!FileManager.default.fileExists(atPath: remainingDir.path))

    // Part D: Switching to a new live session while previous alert is .checking discovers external recovery without hijacking the new live session
    let hostPathsD = try HostPaths(environment: ["MEETINGTAPE_STATE_DIR": stateDirD.path])
    let switchedOldID = UUID().uuidString.lowercased()
    let switchedOldDir = outDir.appendingPathComponent(".meetingtape-\(switchedOldID).recovery", isDirectory: true)
    try FileManager.default.createDirectory(at: switchedOldDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var activeSnapD = SessionSnapshot(sessionID: switchedOldID, recoveryPath: switchedOldDir.path)
    activeSnapD.state = .recording
    var liveStoreD: RecoveryStore? = try RecoveryStore(directory: switchedOldDir, keepRaw: false, snapshot: activeSnapD)
    try liveStoreD?.append(stereo: Array(repeating: 0.15, count: 9_600), rawMicrophone: nil, at: 0)
    activeSnapD.elapsedSeconds = 0.1
    activeSnapD.committedSeconds = 0.1
    try liveStoreD?.checkpoint(activeSnapD)

    var failedSnapD = activeSnapD
    failedSnapD.state = .failed
    failedSnapD.failureReason = "Host restarted into new session"
    try SessionCache.store(failedSnapD, paths: hostPathsD)

    var liveNewSnap = SessionSnapshot(
        sessionID: "new-live-session-\(UUID().uuidString.lowercased())",
        recoveryPath: outDir.appendingPathComponent(".meetingtape-new-live.recovery").path
    )
    liveNewSnap.state = .recording
    liveNewSnap.startedAt = "2026-01-01T12:00:00Z"

    let harnessD = GatedCommandHarness(status: failedSnapD, gateRecover: false)
    let modelD = AppModel(
        liveCaptions: LiveCaptionModel(enabled: false, store: LiveCaptionStore(directory: root.appendingPathComponent("captionsD"))),
        files: LibraryFiles(directory: root.appendingPathComponent("libraryD")),
        defaults: defaults,
        hostWatchEnvironment: ["MEETINGTAPE_STATE_DIR": stateDirD.path],
        runRecordingCommand: harnessD.run
    )
    await modelD.refreshLibrary()
    modelD.select(existingAudio.path)
    modelD.rename(existingAudio.path, to: "keep-me")
    modelD.toggleStar(existingAudio.path)
    modelD.filter = "starred"
    modelD.query = "keep-me"
    modelD.snapshot = activeSnapD
    modelD.activeTitle = "切换前旧会议"

    await modelD.poll()
    #expect(modelD.interruptedAlert?.disposition == .checking)

    // External CLI recovers old session and starts a brand-new live session
    liveStoreD = nil
    _ = try HostTransport.recover(directory: switchedOldDir.path, outputDirectory: outDir.path, paths: hostPathsD)
    await harnessD.setStatus(liveNewSnap)

    await modelD.poll()
    #expect(modelD.snapshot?.sessionID == liveNewSnap.sessionID)
    #expect(modelD.active == true)
    #expect(modelD.interruptedAlert == nil)
    #expect(modelD.selectedID == existingAudio.path)
    #expect(modelD.filter == "starred")
    #expect(modelD.query == "keep-me")
    #expect(modelD.records.contains { $0.snapshot.sessionID == switchedOldID && $0.title == "切换前旧会议" })
}
