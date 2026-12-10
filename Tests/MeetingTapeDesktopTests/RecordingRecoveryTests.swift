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
    model.records = [RecordingItem(snapshot: existingSnap, title: "已有录音")]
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
